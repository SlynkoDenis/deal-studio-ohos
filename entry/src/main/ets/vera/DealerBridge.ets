/**
 * Dealer owns model protocol, tool execution order and session storage. Vera supplies the OHOS HTTP transport, the
 * on-device model as a provider served by LocalModel, and the tool implementations. JevProxy is separate because the
 * C API does not expose logprobs.
 */

import { http } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import {
  dealerInit, dealerHead, dealerChunk, dealerFinish, dealerAddProvider, dealerAddModel, dealerAddTools,
  dealerToolFinish, dealerCancel, dealerAsk, dealerDecide, dealerSessionCreate, dealerSessionOpen, dealerSessionFree,
  dealerSessionSetSystem, dealerSessionSetModel, dealerSessionSetReasoning, dealerSessionSetOptions,
  dealerSessionSetTools, dealerSessionAppend,
  dealerSessionHistory, dealerSessionDelete, dealerSessionStep, DealerNativeHistoryMessage, DealerNativeRequest,
  DealerNativeResponse, DealerNativeChat, DealerNativeProvider, DealerNativeModel, DealerNativeTool
} from 'libdealer.so'
import { settings } from './SettingsStore'
import { OperationCancellation, OperationController, throwIfCancelled } from './OperationCancellation'
import { localChat, LocalCompletion } from './LocalModel'
import { TurnTiming, logStep, logTurn, traceTurn } from './VeraTiming'

const TAG: string = 'VERA-DEALER'
const EVENT_STREAM: string = 'text/event-stream'
const CONNECT_TIMEOUT: number = 15000
const READ_TIMEOUT: number = 300000
/** Dealer's DEALER_API_MODEL_RESPONSE: the answer came, and was not what the API allows. */
const BAD_RESPONSE: string = '5'
const INCOMPLETE_RESPONSE: string = 'Incomplete model response; tools not executed'
const LOCAL_BASE_URL: string = 'http://local/'
const REASONING_NONE: number = 1
const REASONING_MINIMAL: number = 2
const REASONING_LOW: number = 4
const REASONING_MEDIUM: number = 8
const REASONING_HIGH: number = 16
const REASONING_XHIGH: number = 32
const REASONING_MAX: number = 64
const CLOUD_REASONING_LEVELS: number = 127

export type DealerHistoryMessage = DealerNativeHistoryMessage
export type DealerStepPolicy = (round: number) => DealerStep
export type DealerStepObserver = (reply: DealerReply) => void

export function dealerUsesLocal(purpose: string): boolean {
  return settings.useLocalModel() && purpose !== 'sketch' && purpose !== 'uineeds'
}

/** One response: its text, why it ended ("stop", "tool_calls", "length", ...) and what it cost. */
export class DealerReply {
  text: string = ''
  reasoning: string = ''
  finishReason: string = ''
  inputTokens: number = 0
  outputTokens: number = 0
  /** Prompt tokens read from the provider's cache. */
  cachedTokens: number = 0
  /** How many tools it called. */
  calls: number = 0
  /** Whether the turn ended with it; its tools have run otherwise. */
  complete: boolean = false
  /** From the request to the first text; 0 when there was none. */
  firstTextMs: number = 0
  timing: TurnTiming = new TurnTiming()
}

/** How one request asks. */
export class DealerStep {
  maxTokens: number = 4096
  thinking: boolean = false
  temperature: number = 0
  /** The tools offered, by name; a session's only. */
  tools: string[] = []
  /** "none": the tools are shown but cannot be called. */
  toolChoice: string = ''
}

/** What a response says as it goes. */
export class DealerWatch {
  onText: (piece: string) => void = (_piece: string): void => {}
  onReasoning: (piece: string) => void = (_piece: string): void => {}
  onToolStarted: (name: string) => void = (_name: string): void => {}
}

/** A tool's definition, in the request's own form: {type: 'function', function: {name, description, parameters}}. */
export type DealerToolSchema = Record<string, Object>
/** Runs one of Dealer's requested tools and returns its result text. */
export type DealerToolHandler = (name: string, args: Record<string, Object>) => Promise<string>

/** A call dealer refused or could not make. */
export class DealerError extends Error {
  /** Dealer's status (dealer_api.h), as text. */
  status: string = ''
  /** The HTTP status the service refused with, and its body; 0 when it was not an HTTP answer. */
  httpCode: number = 0
  httpBody: string = ''
}

/** A call that waits for a service, while it does. */
class Call {
  timing: TurnTiming
  /** What the service refused it with; 0 when it did not. */
  httpCode: number = 0
  httpBody: string = ''
  cancellation: OperationController = new OperationController()
  chat: boolean
  local: boolean
  deepSeek: boolean
  thinking: boolean
  /** Ends its transport request. */
  hangUp: (why: string) => void = (_why: string): void => {}
  constructor(timing: TurnTiming, at: Endpoint | undefined, step: DealerStep | undefined) {
    this.timing = timing
    this.chat = step !== undefined
    this.local = at?.local ?? false
    this.deepSeek = at?.deepSeek ?? false
    this.thinking = step?.thinking ?? false
  }
}

class Endpoint {
  provider: string = ''
  model: string = ''
  deepSeek: boolean = false
  local: boolean = false
}

/** One HTTP exchange for Dealer: streams SSE as it arrives and reports the final status at EOF. */
class HttpExchange {
  private exchange: number
  private asked: Call
  private client: http.HttpRequest = http.createHttp()
  private contentType: string = ''
  private streamed: boolean = false
  private ended: boolean = false
  private kept: ArrayBuffer[] = []
  private bufferedBytes: number = 0

  constructor(exchange: number, asked: Call, request: DealerNativeRequest, body: string) {
    this.exchange = exchange
    this.asked = asked
    asked.timing.bodyChars = body.length
    asked.hangUp = (why: string): void => this.close(0, why)
    this.client.on('headersReceive', (headers: Object): void => { this.contentType = contentTypeOf(headers) })
    this.client.on('dataReceive', (chunk: ArrayBuffer): void => this.onData(chunk))
    let options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: request.header,
      extraData: body,
      connectTimeout: CONNECT_TIMEOUT,
      readTimeout: READ_TIMEOUT
    }
    this.client.requestInStream(request.url, options).then((code: number): void => { this.onStatus(code) },
      (e: Error): void => this.close(0, 'request failed: ' + e.message))
  }

  private onData(chunk: ArrayBuffer): void {
    if (this.ended) { return }
    if (!this.streamed && this.asked.chat && this.contentType.indexOf(EVENT_STREAM) >= 0) {
      this.streamed = true
      dealerHead(this.exchange, 0, this.contentType)
      for (let one of this.kept) { dealerChunk(this.exchange, one) }
      this.kept = []
      this.bufferedBytes = 0
    }
    if (this.streamed) {
      dealerChunk(this.exchange, chunk)
      return
    }
    this.bufferedBytes += chunk.byteLength
    if (this.bufferedBytes > 16 * 1024 * 1024) {
      this.close(0, 'Response exceeds the transport buffer limit')
      return
    }
    this.kept.push(chunk)
  }

  private onStatus(code: number): void {
    if (this.ended) { return }
    if (code !== 200) {
      this.asked.httpCode = code
      if (!this.streamed) {
        let text = util.TextDecoder.create('utf-8')
        for (let chunk of this.kept) {
          this.asked.httpBody += text.decodeToString(new Uint8Array(chunk), { stream: true })
        }
      }
    }
    if (this.streamed) {
      this.close(code, '')
      return
    }
    dealerHead(this.exchange, code,
      this.contentType.length > 0 ? this.contentType : (this.asked.chat ? EVENT_STREAM : 'application/json'))
    for (let chunk of this.kept) { dealerChunk(this.exchange, chunk) }
    this.close(code, '')
  }

  private close(status: number, failure: string): void {
    if (this.ended) { return }
    this.ended = true
    dealerFinish(this.exchange, status, failure)
    try { this.client.off('dataReceive') } catch (_e) {}
    try { this.client.off('headersReceive') } catch (_e) {}
    try { this.client.destroy() } catch (_e) {}
  }
}

/** Times one response and gathers what its trace needs. */
class Watched {
  timing: TurnTiming = new TurnTiming()
  firstTextMs: number = 0
  toolsAt: number = 0
  text: string = ''
  reasoning: string = ''
  private watch: DealerWatch

  constructor(watch: DealerWatch) {
    this.watch = watch
    this.timing.sentAt = Date.now()
  }

  saw(kind: string, text: string): void {
    if (kind === 'text') {
      if (this.firstTextMs === 0) { this.firstTextMs = Math.max(1, Date.now() - this.timing.sentAt) }
      this.timing.saw('content')
      this.text += text
      this.watch.onText(text)
    } else if (kind === 'reasoning') {
      this.timing.saw('reasoning')
      this.reasoning += text
      this.watch.onReasoning(text)
    } else if (kind === 'tool_started') {
      // The response ends at its first tool call.
      if (this.toolsAt === 0) {
        this.timing.saw('tool')
        this.timing.endAt = Date.now()
        this.toolsAt = this.timing.endAt
      }
      this.watch.onToolStarted(text)
    }
  }

  reply(response: DealerNativeResponse): DealerReply {
    let timing = this.timing
    if (timing.endAt === 0) { timing.endAt = Date.now() }
    timing.finishReason = response.finishReason
    timing.toolCalls = response.calls.length
    timing.inputTokens = Math.max(0, response.usage.input)
    timing.outputTokens = Math.max(0, response.usage.output)
    timing.cachedTokens = Math.max(0, response.usage.cacheRead)
    let reply = new DealerReply()
    reply.text = response.text
    reply.reasoning = response.reasoning
    reply.finishReason = response.finishReason
    reply.inputTokens = timing.inputTokens
    reply.outputTokens = timing.outputTokens
    reply.cachedTokens = timing.cachedTokens
    reply.calls = response.calls.length
    reply.complete = response.complete
    reply.firstTextMs = this.firstTextMs
    reply.timing = timing
    return reply
  }

  incomplete(): DealerReply {
    let timing = this.timing
    if (timing.endAt === 0) { timing.endAt = Date.now() }
    timing.finishReason = 'length'
    timing.toolCalls = 0
    let reply = new DealerReply()
    reply.text = this.text
    reply.reasoning = this.reasoning
    reply.finishReason = 'length'
    reply.complete = true
    reply.firstTextMs = this.firstTextMs
    reply.timing = timing
    return reply
  }
}

/** A scoped handle; Dealer owns its context and history. */
export class DealerSession {
  private bridge: Bridge
  private purpose: string
  private id: string
  private handle: number
  private at: Endpoint
  private temporary: boolean
  private watch: DealerWatch
  private watched: Watched

  constructor(bridge: Bridge, purpose: string, id: string, watch: DealerWatch, at: Endpoint, temporary: boolean) {
    this.bridge = bridge
    this.purpose = purpose
    this.id = id
    this.watch = watch
    this.at = at
    this.temporary = temporary
    this.watched = new Watched(watch)
    let event = (kind: string, text: string): void => this.watched.saw(kind, text)
    let handle = temporary ? 0 : dealerSessionOpen(id, event)
    if (handle === 0) {
      this.handle = dealerSessionCreate(id, at.provider, at.model, event)
    } else {
      try {
        dealerSessionSetModel(handle, at.provider, at.model)
      } catch (e) {
        dealerSessionFree(handle)
        throw e as Error
      }
      this.handle = handle
    }
  }

  system(text: string): void { dealerSessionSetSystem(this.handle, text) }
  user(text: string): void { dealerSessionAppend(this.handle, text) }

  /** A retry addresses the already-persisted user message without duplicating it. */
  appendTurn(text: string): void {
    let history = dealerSessionHistory(this.handle)
    for (let i = history.length - 1; i >= 0; i--) {
      let message = history[i]
      if (message.role === 'user') {
        if (message.text === text) { return }
        break
      }
    }
    this.user(text)
  }

  /** The ABI drives one step at a time; the feature supplies only its tool budget. */
  async run(policy: DealerStepPolicy, tools: DealerToolHandler, observe: DealerStepObserver,
      cancellation?: OperationCancellation): Promise<DealerReply> {
    let round = 0
    while (true) {
      throwIfCancelled(cancellation)
      let step = policy(++round)
      let reply = await this.step(step, tools, cancellation, round)
      observe(reply)
      if (reply.complete || step.tools.length === 0 || step.toolChoice === 'none') { return reply }
    }
  }

  /** One response and the tools Dealer executes as part of that step. */
  async step(step: DealerStep, tools: DealerToolHandler, cancellation?: OperationCancellation,
      round: number = 1): Promise<DealerReply> {
    dealerSessionSetReasoning(this.handle, reasoningLevel(this.at, step))
    dealerSessionSetTools(this.handle, step.tools)
    dealerSessionSetOptions(this.handle, JSON.stringify(requestOptions(this.at, step, true)))
    let watched = new Watched(this.watch)
    this.watched = watched
    this.bridge.handlers.set(this.id, tools)
    try {
      let send = (): Promise<DealerNativeResponse> => this.bridge.call<DealerNativeResponse>(
        (call: number): Promise<DealerNativeResponse> => dealerSessionStep(call, this.handle), watched.timing,
        cancellation, 0, this.at, step)
      let response: DealerNativeResponse
      try {
        response = await send()
      } catch (e) {
        let failure = e as DealerError
        if (failure.status === BAD_RESPONSE && failure.message === INCOMPLETE_RESPONSE) {
          let reply = watched.incomplete()
          logTurn(this.purpose, round, watched.timing)
          traceTurn(this.purpose, round, watched.timing, reply.reasoning, reply.text, [],
            step.tools.length > 0 && step.toolChoice !== 'none')
          return reply
        }
        // Retry only before any text or tool was delivered.
        if (failure.status !== BAD_RESPONSE || watched.firstTextMs > 0 || watched.toolsAt > 0) { throw failure }
        response = await send()
      }
      let reply = watched.reply(response)
      let calls: Object[] = []
      for (let call of response.calls) {
        let traced: Record<string, Object> = {}
        traced['name'] = call.name
        traced['arguments'] = call.arguments
        calls.push(traced)
      }
      logTurn(this.purpose, round, watched.timing)
      traceTurn(this.purpose, round, watched.timing, reply.reasoning, reply.text, calls,
        step.tools.length > 0 && step.toolChoice !== 'none')
      if (watched.toolsAt > 0) {
        logStep('tools', watched.toolsAt, 'src=' + this.purpose + ' round=' + round.toString() + ' calls=' +
          response.calls.map((call): string => call.name).join(','))
      }
      return reply
    } finally {
      this.bridge.handlers.delete(this.id)
    }
  }

  close(): void {
    dealerSessionFree(this.handle)
    if (this.temporary) {
      try { this.bridge.removeSession(this.id) } catch (e) {
        console.warn(TAG + ' temporary session cleanup failed: ' + (e as Error).message)
      }
    }
  }
}

class Bridge {
  private opened: boolean = false
  private directory: string = ''
  private numbers: number = 0
  private calls: Map<number, Call> = new Map<number, Call>()
  /** Provider ids by kind, base URL and key, and the models registered with each. */
  private providers: Map<string, string> = new Map<string, string>()
  private models: Set<string> = new Set<string>()
  private schemas: Map<string, DealerToolSchema> = new Map<string, DealerToolSchema>()
  private registeredTools: Set<string> = new Set<string>()
  /** The tool handler of each session with a step going, by the session's id. */
  handlers: Map<string, DealerToolHandler> = new Map<string, DealerToolHandler>()

  /** The tools any session may offer; give them before the first session. */
  defineTools(schemas: DealerToolSchema[]): void {
    for (let schema of schemas) {
      let name = toolName(schema)
      if (!this.schemas.has(name)) { this.schemas.set(name, schema) }
    }
    if (this.opened) { this.registerTools() }
  }

  init(filesDir: string): void { this.directory = filesDir + '/vera/dealer-sessions' }

  /** Registers tools not registered yet with the one running instance. */
  private registerTools(): void {
    let fresh: DealerNativeTool[] = []
    let names: string[] = []
    this.schemas.forEach((schema: DealerToolSchema, name: string): void => {
      if (this.registeredTools.has(name)) { return }
      let fn = schema['function'] as Record<string, Object>
      fresh.push({ name: name, description: fn['description'] as string, inputSchema: JSON.stringify(fn['parameters']) })
      names.push(name)
    })
    if (fresh.length === 0) { return }
    dealerAddTools(fresh, (run: number, session: string, called: string, args: string): void =>
      this.execute(run, session, called, args))
    for (let name of names) { this.registeredTools.add(name) }
  }

  /** Opens Dealer and registers the tools, once. */
  private open(): void {
    if (!this.opened) {
      let path = this.directory.length > 0 ? this.directory : settings.dir() + '/dealer-sessions'
      dealerInit(path, (exchange: number, call: number, request: DealerNativeRequest): void => this.send(exchange, call, request))
      this.opened = true
    }
    this.registerTools()
  }

  /**
   * The provider and model at this address and key. Dealer keeps both for good under their ids, so a changed address or
   * key is another provider.
   */
  private endpoint(kind: string, base: string, key: string, model: string, decision: boolean,
      local: boolean = false, deepSeek: boolean = false): Endpoint {
    this.open()
    let at = new Endpoint()
    at.model = model
    at.local = local
    at.deepSeek = deepSeek
    let place = kind + '\n' + base + '\n' + key
    let known = this.providers.get(place)
    if (known === undefined) {
      known = kind + '-' + (this.providers.size + 1).toString()
      let baseUrl = local ? LOCAL_BASE_URL : (base.length === 0 || base.endsWith('/') ? base : base + '/')
      let provider: DealerNativeProvider = {
        id: known, baseUrl: baseUrl, chatPath: decision ? '' : 'chat/completions',
        decisionPath: decision ? 'systemone' : ''
      }
      dealerAddProvider(provider)
      this.providers.set(place, known)
    }
    at.provider = known
    if (!this.models.has(known + '\n' + model)) {
      let levels = decision || local ? 0 : CLOUD_REASONING_LEVELS
      let added: DealerNativeModel = { provider: known, id: model, key: key, decision: decision, reasoningLevels: levels }
      dealerAddModel(added)
      this.models.add(known + '\n' + model)
      console.info(TAG + ' model ' + model + ' at ' + known)
    }
    return at
  }

  private chatModel(purpose: string): Endpoint {
    if (dealerUsesLocal(purpose)) {
      return this.endpoint('local', '', '', settings.getModel(), false, true)
    }
    let key = settings.getApiKey()
    if (key.length === 0) { throw new Error('No cloud API key for ' + purpose) }
    return this.endpoint('cloud', settings.getBaseUrl(), key, settings.getCloudModel(), false, false, settings.cloudIsDeepSeek())
  }

  session(purpose: string, watch: DealerWatch, id?: string): DealerSession {
    let at = this.chatModel(purpose)
    if (id === undefined) {
      return new DealerSession(this, purpose, 'temp-' + util.generateRandomUUID(), watch, at, true)
    }
    return new DealerSession(this, purpose, id, watch, at, false)
  }

  history(id: string): DealerHistoryMessage[] {
    this.open()
    let handle = dealerSessionOpen(id, (_kind: string, _text: string): void => {})
    if (handle === 0) { return [] }
    try { return dealerSessionHistory(handle) } finally { dealerSessionFree(handle) }
  }

  removeSession(id: string): void {
    // TODO(dslynko): avoid sessions removal
    this.open()
    dealerSessionDelete(id)
  }

  /**
   * One prompt without tools or history, answered by the configured model. Only the final answer is available.
   */
  async ask(purpose: string, system: string, prompt: string, step: DealerStep, watch: DealerWatch,
      cancellation?: OperationCancellation, timeoutMs: number = 0): Promise<DealerReply> {
    let at = this.chatModel(purpose)
    let request: DealerNativeChat = {
      system: system, prompt: prompt, reasoning: reasoningLevel(at, step),
      options: JSON.stringify(requestOptions(at, step, false))
    }
    let watched = new Watched(watch)
    let response = await this.call<DealerNativeResponse>((call: number): Promise<DealerNativeResponse> =>
      dealerAsk(call, at.provider, at.model, request), watched.timing, cancellation, timeoutMs, at, step)
    throwIfCancelled(cancellation)
    if (response.reasoning.length > 0) { watched.saw('reasoning', response.reasoning) }
    if (response.text.length > 0) { watched.saw('text', response.text) }
    let reply = watched.reply(response)
    logTurn(purpose, 1, watched.timing)
    traceTurn(purpose, 1, watched.timing, reply.reasoning, reply.text, [], false)
    return reply
  }

  /**
   * TypeSafe's systemone service at `base`: the request body in, the normalized answer body out.
   * Stopped by `cancellation`, and after `timeoutMs`, when it throws.
   */
  async decide(base: string, key: string, body: string, cancellation?: OperationCancellation,
      timeoutMs: number = 0): Promise<string> {
    let request = JSON.parse(body) as Record<string, Object>
    let at = this.endpoint('decision', base, key, request['model'] as string, true)
    let questions = request['questions'] as Record<string, Object>
    let timing = new TurnTiming()
    let decision = await this.call<Object>((call: number): Promise<Object> =>
      dealerDecide(call, at.provider, at.model, JSON.stringify(request['state']), questions), timing, cancellation, timeoutMs)
    return JSON.stringify(decision)
  }

  /** Makes a call that waits for a service: its number is dealer's for it, its failure a DealerError. */
  async call<T>(start: (call: number) => Promise<T>, timing: TurnTiming, cancellation: OperationCancellation | undefined,
      timeoutMs: number, at?: Endpoint, step?: DealerStep): Promise<T> {
    throwIfCancelled(cancellation)
    let number = ++this.numbers
    let call = new Call(timing, at, step)
    this.calls.set(number, call)
    // The request stops at once, without waiting for its next piece or its own read timeout.
    let cancel = (): void => {
      call.cancellation.cancel()
      dealerCancel(number)
      call.hangUp('cancelled')
    }
    let timedOut = false
    let timer = timeoutMs > 0 ? setTimeout((): void => {
      timedOut = true
      cancel()
    }, timeoutMs) : -1
    let stop = cancellation !== undefined ? cancellation.onCancel(cancel) : (): void => {}
    try {
      throwIfCancelled(cancellation)
      return await start(number)
    } catch (e) {
      throwIfCancelled(cancellation)
      let failure = new DealerError(timedOut ? 'no answer within ' + timeoutMs.toString() + ' ms' : (e as Error).message)
      failure.status = String((e as BusinessError).code)
      failure.httpCode = call.httpCode
      failure.httpBody = call.httpBody
      console.warn(TAG + ' call failed: ' + failure.message + ' ' + call.httpBody.substring(0, 300))
      throw failure
    } finally {
      if (timer !== -1) { clearTimeout(timer) }
      stop()
      this.calls.delete(number)
      // What dealer no longer reads, say the rest of a stream it could not.
      call.cancellation.cancel()
      call.hangUp('no longer wanted')
    }
  }

  private execute(run: number, session: string, name: string, args: string): void {
    let handler = this.handlers.get(session)
    if (handler === undefined) {
      dealerToolFinish(run, true, 'This tool is not available here.')
      return
    }
    let running: Promise<string>
    try {
      running = handler(name, JSON.parse(args) as Record<string, Object>)
    } catch (e) {
      // Thrown before the handler had a promise to give: unanswered, the call would hold its step for good.
      dealerToolFinish(run, true, name + ' failed: ' + (e as Error).message)
      return
    }
    running.then((text: string): void => dealerToolFinish(run, false, text),
      (e: Error): void => dealerToolFinish(run, true, name + ' failed: ' + e.message))
  }

  /** Routes Dealer's transport requests to the local model or to NetworkKit. */
  private send(exchange: number, number: number, request: DealerNativeRequest): void {
    let call = this.calls.get(number)
    if (call === undefined || call.cancellation.isCancelled()) {
      dealerFinish(exchange, 0, 'cancelled')
      return
    }
    let asked: Call = call
    if (asked.local) {
      this.sendLocal(exchange, number, asked, request.body)
      return
    }
    new HttpExchange(exchange, asked, request, request.body)
  }

  /** The on-device model is a provider too: its reply becomes the SSE stream Dealer's chat API parses. */
  private sendLocal(exchange: number, number: number, call: Call, body: string): void {
    let payload: Record<string, Object>
    try {
      payload = JSON.parse(body) as Record<string, Object>
    } catch (e) {
      dealerFinish(exchange, 0, (e as Error).message)
      return
    }
    call.timing.bodyChars = body.length
    let ended = false
    let encoder = new util.TextEncoder()
    let close = (status: number, failure: string): void => {
      if (ended) { return }
      ended = true
      dealerFinish(exchange, status, failure)
    }
    call.hangUp = (why: string): void => close(0, why)
    let sendChunk = (bytes: Uint8Array): void => {
      dealerChunk(exchange, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength))
    }
    let sendSse = (value: Record<string, Object>): void => {
      if (ended) { return }
      sendChunk(encoder.encodeInto('data: ' + JSON.stringify(value) + '\n\n'))
    }
    let deltaLine = (delta: Record<string, Object>): void => {
      let choice: Record<string, Object> = {}
      choice['index'] = 0
      choice['delta'] = delta
      let chunk: Record<string, Object> = {}
      chunk['choices'] = [choice]
      sendSse(chunk)
    }
    dealerHead(exchange, 200, EVENT_STREAM)
    localChat(payload, (piece: string): void => {
      if (piece.length === 0) { return }
      let delta: Record<string, Object> = {}
      delta['content'] = piece
      deltaLine(delta)
    }, call.cancellation).then((completion: LocalCompletion): void => {
      if (ended) { return }
      let prefix = 'call_local_' + number.toString() + '_'
      for (let i = 0; i < completion.reply.toolCalls.length; i++) {
        let found = completion.reply.toolCalls[i]
        let fn: Record<string, Object> = {}
        fn['name'] = found.name
        fn['arguments'] = found.arguments.length > 0 ? found.arguments : '{}'
        let item: Record<string, Object> = {}
        item['index'] = i
        item['id'] = prefix + i.toString()
        item['type'] = 'function'
        item['function'] = fn
        let delta: Record<string, Object> = {}
        delta['tool_calls'] = [item]
        deltaLine(delta)
      }
      let finishDelta: Record<string, Object> = {}
      let finishChoice: Record<string, Object> = {}
      finishChoice['index'] = 0
      finishChoice['delta'] = finishDelta
      finishChoice['finish_reason'] = completion.finishReason
      let finishChunk: Record<string, Object> = {}
      finishChunk['choices'] = [finishChoice]
      sendSse(finishChunk)
      let hit = Math.max(0, Math.min(completion.cachedTokens, completion.inputTokens))
      let usage: Record<string, Object> = {}
      usage['prompt_tokens'] = completion.inputTokens
      usage['completion_tokens'] = completion.outputTokens
      usage['total_tokens'] = completion.inputTokens + completion.outputTokens
      usage['prompt_cache_hit_tokens'] = hit
      usage['prompt_cache_miss_tokens'] = Math.max(0, completion.inputTokens - hit)
      let usageChunk: Record<string, Object> = {}
      usageChunk['choices'] = []
      usageChunk['usage'] = usage
      sendSse(usageChunk)
      if (!ended) { sendChunk(encoder.encodeInto('data: [DONE]\n\n')) }
      close(200, '')
    }, (error: Error): void => {
      close(0, error.message)
    })
  }
}

/** Maps a request's thinking setting to Dealer's reasoning-level bit. */
function reasoningLevel(at: Endpoint, step: DealerStep): number {
  if (at.local) { return 0 }
  if (!step.thinking) { return at.deepSeek ? REASONING_NONE : 0 }
  let effort = settings.getReasoningEffort().trim().toLowerCase()
  if (effort === 'minimal') { return REASONING_MINIMAL }
  if (effort === 'low') { return REASONING_LOW }
  if (effort === 'medium') { return REASONING_MEDIUM }
  if (effort === 'high') { return REASONING_HIGH }
  if (effort === 'xhigh') { return REASONING_XHIGH }
  if (effort === 'max' || effort === 'ultra') { return REASONING_MAX }
  if (effort === 'none') { return REASONING_NONE }
  return REASONING_LOW
}

function requestOptions(at: Endpoint, step: DealerStep, session: boolean): Record<string, Object | null> {
  let options: Record<string, Object | null> = {}
  options['temperature'] = step.temperature
  options['max_tokens'] = step.maxTokens
  if (step.toolChoice.length > 0 || session) { options['tool_choice'] = step.toolChoice.length > 0 ? step.toolChoice : null }
  // Dealer encodes this option; null clears it when a resumed session changes model or reasoning mode.
  if (!at.local && !at.deepSeek && !step.thinking) { options['enable_thinking'] = false }
  else if (session) { options['enable_thinking'] = null }
  return options
}

function toolName(schema: DealerToolSchema): string {
  return (schema['function'] as Record<string, Object>)['name'] as string
}

function contentTypeOf(headers: Object): string {
  let all = headers as Record<string, Object>
  let found = ''
  Object.keys(all).forEach((name: string): void => {
    if (name.toLowerCase() === 'content-type') { found = String(all[name]) }
  })
  return found
}

export const dealer: Bridge = new Bridge()
