import { http } from '@kit.NetworkKit'
import { systemDateTime } from '@kit.BasicServicesKit'
import { url, util } from '@kit.ArkTS'
import { InferenceServer, InferencePrompt, InferenceOptions, InferenceSuffix, InferenceToolCall,
  InferenceExecutionError, InferenceUnsupportedError, CompletionUsage } from './codewriter/inference/InferenceServer'
import { appendCompletionToolCall, completionUsage, decodeBufferedCompletion,
  firstCompletionChoice, requirePlainChatCompletion } from './codewriter/inference/implementations/ChatCompletionsProtocol'
import { OperationCancellation, OperationController, isCancelled, throwIfCancelled, cancellationError } from './OperationCancellation'
import { noteService, httpFailure, SERVICE_DEEPSEEK } from './ServiceHealth'
import { TurnTiming, logTurn, traceTurn } from './VeraTiming'

/** Request-local state; overlapping completions never share a buffer or client. */
class StreamTurn {
  readonly suffix: InferenceSuffix = new InferenceSuffix()
  readonly timing: TurnTiming = new TurnTiming()
  readonly pending: Map<number, InferenceToolCall> = new Map<number, InferenceToolCall>()
  buffer: string = ''
  rawBody: string = ''

  constructor() { this.suffix.text = '' }
}

function httpErrorMessage(code: number, body: string): string {
  let detail = ''
  try {
    let obj = JSON.parse(body) as Record<string, Object>
    let err = obj['error'] as Record<string, Object>
    if (err !== null && err !== undefined) {
      let msg = err['message']
      if (typeof msg === 'string') { detail = msg as string }
    }
  } catch (_e) {
    detail = body.substring(0, 200)
  }
  let prefix = ''
  if (code === 401) {
    prefix = 'API key rejected (401). Re-send it with: aa start -a EntryAbility -b com.vera.probe.dyn --ps deepseekKey <key> (or --ps cloudKey <key>)'
  } else if (code === 402) {
    prefix = 'Provider account out of balance (402)'
  } else if (code === 429) {
    prefix = 'Rate limited (429), retry in a moment'
  } else if (code === 400) {
    prefix = 'Request rejected (400)'
  } else if (code >= 500) {
    prefix = 'Provider server error (' + code + ')'
  } else {
    prefix = 'HTTP ' + code
  }
  return detail.length > 0 ? prefix + ' -- ' + detail : prefix
}

// TODO(dslynko): reconsider the taxonomy
export type CloudThinkingDialect = 'deepseek' | 'compatible' | 'default'

/** One operation's endpoint, credentials, and transport settings. */
export class CloudCompletionSettings {
  readonly base: string
  readonly key: string
  readonly model: string
  readonly provider: string
  readonly reasoningEffort: string
  readonly thinkingDialect: CloudThinkingDialect
  readonly connectTimeout: number
  readonly readTimeout: number

  constructor(base: string, key: string, model: string, provider: string, reasoningEffort: string,
      thinkingDialect: CloudThinkingDialect, connectTimeout: number, readTimeout: number) {
    this.base = base.replace(/\/+$/, '')
    this.key = key
    this.model = model
    this.provider = provider
    this.reasoningEffort = reasoningEffort
    this.thinkingDialect = thinkingDialect
    this.connectTimeout = connectTimeout
    this.readTimeout = readTimeout
  }
}

export class CloudHttpError extends InferenceExecutionError {
  readonly status: number
  readonly detail: string
  readonly usage: CompletionUsage

  constructor(status: number, body: string) {
    super(httpErrorMessage(status, body))
    this.status = status
    this.detail = body
    let usage = new CompletionUsage()
    try {
      let root = JSON.parse(body) as Record<string, Object>
      if (root !== null && typeof root === 'object') { usage = completionUsage(root['usage']) }
    } catch (_e) {}
    this.usage = usage
  }
}

interface BufferedCompletionOptions {
  topLogprobs?: number
  retryWithoutLogprobs?: (error: CloudHttpError) => boolean
  onAttempt?: () => void
  onResponse?: (status: number, usage: CompletionUsage | undefined) => void
}

const BUFFERED_RATE_LIMIT_RETRIES: number = 2

function retryAfterMs(headers: Object | undefined): number | undefined {
  if (headers === undefined || headers === null) { return undefined }
  let fields = headers as Record<string, Object>
  for (let name of Object.keys(fields)) {
    if (name.toLowerCase() !== 'retry-after') { continue }
    let raw = fields[name]
    if (typeof raw !== 'string') { return undefined }
    let value = (raw as string).trim()
    if (/^[0-9]+$/.test(value)) { return Number(value) * 1000 }
    if (!/^[a-zA-Z]/.test(value)) { return undefined }
    let time = Date.parse(value)
    return Number.isFinite(time) ? Math.max(0, time - Date.now()) : undefined
  }
  return undefined
}

function nonRetryableQuotaCode(value: Object | undefined, isZai: boolean): boolean {
  if (typeof value !== 'string' && typeof value !== 'number') { return false }
  let code = String(value).toLowerCase()
  // Z.AI uses distinct 429 codes for account/usage limits and temporary throttles (1302/1305).
  return code === 'insufficient_quota' || code === 'insufficient_balance' || code === 'billing_hard_limit_reached' ||
    code === 'billing_not_active' || code === 'allocationquota.freetieronly' ||
    (isZai && /^(1113|130[89]|131[013-9]|132[01])$/.test(code))
}

function isQuotaFailure(body: string, base: string): boolean {
  try {
    let root = JSON.parse(body) as Record<string, Object>
    let error = root['error'] as Record<string, Object> | undefined
    let isZai = false
    try {
      let host = url.URL.parseURL(base).hostname.replace(/\.$/, '').toLowerCase()
      isZai = host === 'z.ai' || host.endsWith('.z.ai') || host === 'bigmodel.cn' || host.endsWith('.bigmodel.cn')
    } catch (_e) {}
    return nonRetryableQuotaCode(root['code'], isZai) || nonRetryableQuotaCode(error?.['type'], isZai) ||
      nonRetryableQuotaCode(error?.['code'], isZai)
  } catch (_e) { return false }
}

function monotonicNow(): number { return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) }

function waitForRetry(ms: number, cancellation: OperationCancellation): Promise<void> {
  throwIfCancelled(cancellation)
  return new Promise<void>((resolve, reject): void => {
    let off = (): void => {}
    let timer = setTimeout((): void => { off(); resolve() }, ms)
    off = cancellation.onCancel((): void => { clearTimeout(timer); off(); reject(cancellationError()) })
  })
}

/** Streamed requests are single-attempt; buffered requests can recover from temporary rate limits. */
export class CloudChatCompletions implements InferenceServer {
  private readonly onToken?: (token: string) => void
  private readonly onThinking?: () => void
  private readonly onActivity?: () => void
  private readonly cloud: CloudCompletionSettings

  constructor(cloud: CloudCompletionSettings, onToken?: (token: string) => void,
      onThinking?: () => void, onActivity?: () => void) {
    this.onToken = onToken
    this.onThinking = onThinking
    this.onActivity = onActivity
    this.cloud = cloud
  }

  async complete(prompt: InferencePrompt, options: InferenceOptions,
      cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    throwIfCancelled(cancellation)
    let startedAt = Date.now()
    this.validate(prompt, options)
    try {
      // Give a caller that cancels immediately the chance to prevent opening a client.
      await Promise.resolve()
      throwIfCancelled(cancellation)
      this.requireKey()
      let src = options.observation.label
      let round = options.observation.index
      let toolsOffered = options.tools.length > 0 && options.toolChoice === 'auto'
      let turn = new StreamTurn()
      let body = this.buildBody(prompt, options)
      let timing = turn.timing
      timing.bodyChars = body.length
      timing.sentAt = Date.now()
      await this.sendHttp(body, turn, cancellation)
      throwIfCancelled(cancellation)
      noteService(SERVICE_DEEPSEEK, true)

      let suffix = turn.suffix
      let calls: Object[] = []
      turn.pending.forEach((tc: InferenceToolCall): void => {
        suffix.toolCalls.push(tc)
        let call: Record<string, Object> = { 'name': tc.name, 'arguments': tc.arguments }
        calls.push(call)
      })
      let content = suffix.text ?? ''
      timing.endAt = Date.now()
      timing.finishReason = suffix.finishReason
      timing.toolCalls = suffix.toolCalls.length
      logTurn(src, round, timing)
      traceTurn(src, round, timing, suffix.reasoning, content, calls, toolsOffered)
      suffix.inputTokens = timing.inputTokens
      suffix.outputTokens = timing.outputTokens
      suffix.cacheHitTokens = timing.cachedTokens
      suffix.prefillMs = timing.firstByteAt > 0 ? timing.firstByteAt - startedAt : 0
      if (timing.firstContentAt > 0 && timing.firstByteAt > 0) {
        suffix.thinkMs = timing.firstContentAt - timing.firstByteAt
      }
      return suffix
    } catch (e) {
      throwIfCancelled(cancellation)
      if ((e as Error).name === 'OperationCancelledError' || e instanceof InferenceExecutionError || e instanceof InferenceUnsupportedError) {
        throw e as Error
      }
      throw new InferenceExecutionError((e as Error).message)
    }
  }

  async completeBuffered(prompt: InferencePrompt, options: InferenceOptions, cancellation?: OperationCancellation,
      buffered?: BufferedCompletionOptions): Promise<InferenceSuffix> {
    throwIfCancelled(cancellation)
    this.validate(prompt, options)
    let topLogprobs = buffered?.topLogprobs ?? 0
    if (!Number.isInteger(topLogprobs) || topLogprobs < 0) { throw new Error('Invalid top logprob count') }
    this.requireKey()
    let body = this.buildBody(prompt, options, false, topLogprobs)
    let withoutLogprobs = topLogprobs > 0 && buffered?.retryWithoutLogprobs !== undefined ?
      this.buildBody(prompt, options, false) : undefined
    let owner = new OperationController()
    let budget = this.cloud.connectTimeout + this.cloud.readTimeout
    let deadline = monotonicNow() + budget
    let expired = false
    let off = cancellation?.onCancel((): void => { owner.cancel() })
    let timer = setTimeout((): void => { expired = true; owner.cancel() }, budget)
    let checkDeadline = (): void => {
      throwIfCancelled(cancellation)
      // A settled HTTP promise can run before an overdue deadline timer.
      if (expired || monotonicNow() >= deadline) { throw new InferenceExecutionError('Cloud completion deadline exceeded') }
    }
    let send = (payload: string): Promise<http.HttpResponse> => {
      checkDeadline()
      return this.request<http.HttpResponse>(payload, owner, (client, controls): Promise<http.HttpResponse> => {
        checkDeadline()
        buffered?.onAttempt?.()
        return client.request(this.url(), controls)
      })
    }
    try {
      let response = await send(body)
      for (let retries = 0; ; ) {
        checkDeadline()
        let text = String(response.result)
        let status = response.responseCode as number
        if (status === 200) {
          let answer: InferenceSuffix
          try { answer = decodeBufferedCompletion(text) }
          catch (_e) { throw new InferenceExecutionError('Invalid chat-completions response') }
          buffered?.onResponse?.(status, answer.reportedUsage)
          return answer
        }
        let error = new CloudHttpError(status, text)
        buffered?.onResponse?.(status, error.usage)
        if (status === 400 && withoutLogprobs !== undefined && buffered?.retryWithoutLogprobs?.(error)) {
          body = withoutLogprobs
          withoutLogprobs = undefined
        } else {
          if (status !== 429 || retries >= BUFFERED_RATE_LIMIT_RETRIES || isQuotaFailure(text, this.cloud.base)) { throw error }
          let wait = retryAfterMs(response.header) ?? (500 * Math.pow(2, retries) + Math.floor(Math.random() * 251))
          if (wait >= deadline - monotonicNow()) { throw error }
          retries++
          withoutLogprobs = undefined  // Jev may downgrade the first probe only.
          await waitForRetry(wait, owner)
        }
        response = await send(body)
      }
    } catch (e) {
      checkDeadline()
      throw e as Error
    } finally {
      clearTimeout(timer)
      if (off !== undefined) { off() }
    }
  }

  private validate(prompt: InferencePrompt, options: InferenceOptions): void {
    requirePlainChatCompletion(prompt, options)
    if (!Number.isInteger(options.maxOutputTokens) || options.maxOutputTokens < 1) {
      throw new Error('Invalid inference output allowance')
    }
    if (options.toolChoice !== 'auto' && options.toolChoice !== 'none') {
      throw new InferenceUnsupportedError('Configured chat endpoint supports auto or none tools')
    }
    if (options.thinking && this.cloud.thinkingDialect === 'default') {
      throw new InferenceUnsupportedError('This endpoint uses its default thinking behavior')
    }
  }

  private requireKey(): void {
    if (this.cloud.key.length === 0) {
      throw new InferenceExecutionError('No cloud API key. Send one with: aa start -a EntryAbility ' +
        '-b com.vera.probe.dyn --ps deepseekKey <key> (or --ps cloudKey <key>)')
    }
  }

  private url(): string { return this.cloud.base + '/chat/completions' }

  private buildBody(prompt: InferencePrompt, options: InferenceOptions, stream: boolean = true, topLogprobs: number = 0): string {
    let payload: Record<string, Object> = {}
    payload['model'] = this.cloud.model
    payload['messages'] = prompt.messages
    payload['stream'] = stream
    if (stream) {
      let streamOptions: Record<string, Object> = { 'include_usage': true }
      payload['stream_options'] = streamOptions
    }
    if (topLogprobs > 0) {
      payload['logprobs'] = true
      payload['top_logprobs'] = topLogprobs
    }
    if (this.cloud.thinkingDialect === 'deepseek') {
      let thinking: Record<string, Object> = { 'type': options.thinking ? 'enabled' : 'disabled' }
      payload['thinking'] = thinking
      if (options.thinking) { payload['reasoning_effort'] = this.cloud.reasoningEffort }
    } else if (options.thinking) {
      payload['reasoning_effort'] = this.cloud.reasoningEffort
    } else if (this.cloud.thinkingDialect === 'compatible') {
      // DashScope / GLM would otherwise reason by default even for fast side calls.
      payload['enable_thinking'] = false
    }
    payload['temperature'] = options.temperature
    payload['max_tokens'] = options.maxOutputTokens
    if (options.tools.length > 0) {
      payload['tools'] = options.tools
      // Keep declarations on the forced final round so the prefix is unchanged.
      if (options.toolChoice === 'none') { payload['tool_choice'] = 'none' }
    }
    return JSON.stringify(payload)
  }

  private async sendHttp(body: string, turn: StreamTurn, cancellation?: OperationCancellation): Promise<void> {
    let decoder = util.TextDecoder.create('utf-8')
    let code = await this.request<number>(body, cancellation,
      (client, controls): Promise<number> => client.requestInStream(this.url(), controls), (chunk: ArrayBuffer): void => {
        let piece: string
        try {
          piece = decoder.decodeToString(new Uint8Array(chunk), { stream: true })
        } catch (e) {
          console.error('Stream decode failed: ' + (e as Error).message)
          return
        }
        turn.rawBody += piece
        this.feed(piece, turn, cancellation)
      })
    if (code !== 200) {
      noteService(SERVICE_DEEPSEEK, false, httpFailure(code, turn.rawBody))
      throw new CloudHttpError(code, turn.rawBody)
    }
    if (turn.buffer.length > 0) { this.handleLine(turn.buffer.trim(), turn, cancellation) }
  }

  private async request<T>(body: string, cancellation: OperationCancellation | undefined,
      send: (client: http.HttpRequest, controls: http.HttpRequestOptions) => Promise<T>,
      onData?: (chunk: ArrayBuffer) => void): Promise<T> {
    throwIfCancelled(cancellation)
    let client = http.createHttp()
    let closed = false
    let close = (): void => {
      if (closed) { return }
      closed = true
      if (onData !== undefined) { try { client.off('dataReceive') } catch (_e) {} }
      try { client.destroy() } catch (_e) {}
    }
    let off = (): void => {}
    try {
      let header: Record<string, string> = {
        'Content-Type': 'application/json', 'Authorization': 'Bearer ' + this.cloud.key
      }
      if (onData !== undefined) {
        let receive = onData
        header['Accept'] = 'text/event-stream'
        client.on('dataReceive', (chunk: ArrayBuffer): void => {
          if (!closed && !isCancelled(cancellation)) { receive(chunk) }
        })
      }
      let controls: http.HttpRequestOptions = {
        method: http.RequestMethod.POST, header: header, extraData: body,
        connectTimeout: this.cloud.connectTimeout, readTimeout: this.cloud.readTimeout
      }
      if (onData === undefined) { controls.expectDataType = http.HttpDataType.STRING }
      let response: T
      if (cancellation === undefined) {
        response = await send(client, controls)
      } else {
        let owner = cancellation
        // Destroying the request need not settle its pending promise.
        let interrupted = new Promise<T>((_resolve, reject): void => {
          off = owner.onCancel((): void => { close(); reject(cancellationError()) })
        })
        response = await Promise.race([Promise.resolve().then((): Promise<T> => {
          throwIfCancelled(owner)
          return send(client, controls)
        }), interrupted])
      }
      throwIfCancelled(cancellation)
      return response
    } catch (e) {
      throwIfCancelled(cancellation)
      let message = (e as Error).message
      if (onData !== undefined) { noteService(SERVICE_DEEPSEEK, false, message) }
      throw new InferenceExecutionError(this.cloud.provider + ' request failed: ' + message)
    } finally {
      close()
      off()
    }
  }

  private feed(piece: string, turn: StreamTurn, cancellation?: OperationCancellation): void {
    turn.buffer += piece
    let nl = turn.buffer.indexOf('\n')
    while (nl >= 0) {
      if (isCancelled(cancellation)) { return }
      let line = turn.buffer.substring(0, nl)
      turn.buffer = turn.buffer.substring(nl + 1)
      this.handleLine(line.trim(), turn, cancellation)
      nl = turn.buffer.indexOf('\n')
    }
  }

  private saw(turn: StreamTurn, kind: string): void {
    let first = turn.timing.firstByteAt === 0
    turn.timing.saw(kind)
    if (first) {
      let onActivity = this.onActivity
      if (onActivity !== undefined) { onActivity() }
    }
  }

  private handleLine(line: string, turn: StreamTurn, cancellation?: OperationCancellation): void {
    if (!line.startsWith('data:')) { return }
    let payload = line.substring(5).trim()
    if (payload.length === 0 || payload === '[DONE]') { return }
    let obj: Record<string, Object>
    try {
      obj = JSON.parse(payload) as Record<string, Object>
    } catch (_e) {
      // A non-SSE body is kept in rawBody for the HTTP error message.
      return
    }
    if (obj === null || typeof obj !== 'object') { return }

    let suffix = turn.suffix
    let choice = firstCompletionChoice(obj)
    if (choice !== undefined) {
      let delta = choice['delta'] as Record<string, Object>
      if (delta !== null && delta !== undefined) {
        let reasoning = delta['reasoning_content']
        if (typeof reasoning === 'string' && (reasoning as string).length > 0) {
          let firstReasoning = turn.timing.firstReasoningAt === 0
          this.saw(turn, 'reasoning')
          if (isCancelled(cancellation)) { return }
          suffix.reasoning += reasoning as string
          let onThinking = this.onThinking
          if (firstReasoning && onThinking !== undefined) { onThinking() }
          if (isCancelled(cancellation)) { return }
        }
        let content = delta['content']
        if (typeof content === 'string' && (content as string).length > 0) {
          this.saw(turn, 'content')
          if (isCancelled(cancellation)) { return }
          let token = content as string
          suffix.text = (suffix.text ?? '') + token
          let onToken = this.onToken
          if (onToken !== undefined) { onToken(token) }
          if (isCancelled(cancellation)) { return }
        }
        // Tool calls stream in fragments keyed by index, with arguments appended in order.
        let toolCalls = delta['tool_calls'] as Object[]
        if (Array.isArray(toolCalls) && toolCalls.length > 0) {
          this.saw(turn, 'tool')
          if (isCancelled(cancellation)) { return }
          for (let raw of toolCalls) {
            let tc = raw as Record<string, Object>
            let index = tc['index'] as number
            let acc = turn.pending.get(index)
            if (acc === undefined) {
              acc = new InferenceToolCall()
              turn.pending.set(index, acc)
            }
            appendCompletionToolCall(acc, tc)
          }
        }
      }
      let reason = choice['finish_reason']
      if (typeof reason === 'string') { suffix.finishReason = reason as string }
    }
    let usage = completionUsage(obj['usage'])
    if (usage.inputTokens >= 0) { turn.timing.inputTokens = usage.inputTokens }
    if (usage.outputTokens >= 0) { turn.timing.outputTokens = usage.outputTokens }
    if (usage.cachedTokens >= 0) { turn.timing.cachedTokens = usage.cachedTokens }
    if (usage.reasoningTokens >= 0) { turn.timing.reasoningTokens = usage.reasoningTokens }
  }
}
