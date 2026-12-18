/**
 * The on-device model in place of the cloud: a model vera-tuning fine-tuned on the app's own requests
 * (github.com/egavrin/vera-tuning), run by llama.cpp on the phone's CPU. Which one, where its files are and what it was
 * trained in is rawfile/local-model.json's to say (LocalModelConfig.ets, LOCAL_MODEL), not this file's.
 *
 * It answers the very chat-completions requests the cloud would have got, so nothing above the transport changes:
 * DeepSeekEngine, VeraChat, VeraAsk and VeraLive build their payload as before and, when `--ps localModel 1` is set
 * (SettingsStore.useLocalModel), hand it here instead of POSTing it. The payload's messages and tools are rendered in
 * the model's own chat template (QwenTemplate.ets, checked against the training renderer), the reply is written by
 * llamaChatRun (napi_llama.cpp, llama_chat.h) and comes back in the shape the caller already reads: SSE lines for a
 * streaming caller, the response body for the others. Tool calls are read out of the reply's <tool_call> blocks.
 *
 * One model, one context: requests queue and run one at a time, and a request that begins like the one before (the
 * same system prompt, the same program) decodes only what follows the shared part (for Qwen3.5, whose layers are mostly
 * recurrent, up to the last checkpoint inside it: llama_chat.h). Cancelling the request being
 * written stops it between tokens; a cancelled request still waiting never starts.
 *
 * A release may have LoRA adapters over its model ('refine', 'repair': LocalModelRelease.adapters). Which one a request is
 * answered with is read off the request, as vera-tuning reads an example into its set (adapterFor): one changes what
 * exists, one mends what failed, and the model alone answers the rest. llama_chat.h keeps no prompt across a change of
 * adapter, so the first repair after a section reads its whole prompt again.
 *
 * The model file is not in the HAP, nor are its adapters. downloadLocalModel fetches them once from where
 * local-model.json says into {filesDir}/models and checks the size and SHA-256 it gives for each before any is used.
 */

import { common } from '@kit.AbilityKit'
import { request } from '@kit.BasicServicesKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { nativeChatFree, nativeChatInit, nativeChatRun, nativeChatStop, NativeChatReply } from './LlamaEngine'
import { describeRequest } from './LocalPrompt'
import { localRequest } from './LocalRequest'
import { renderQwenPrompt, parseQwenReply, renderQwen35Prompt, parseQwen35Reply, qwen35Answer, answerStart, shownSoFar, QwenReply } from './QwenTemplate'
import { LOCAL_MODEL, LocalModelAdapter, localModelConfigError } from './LocalModelConfig'
import { settings } from './SettingsStore'
import { OperationCancellation, OperationController, isCancelled, cancellationError, throwIfCancelled } from './OperationCancellation'

/** The model's download size in MB, the base and its adapters together, from the sizes local-model.json gives. */
export function localModelSize(): string {
  let bytes = LOCAL_MODEL.bytes
  for (let a of LOCAL_MODEL.adapters) { bytes += a.bytes }
  return Math.round(bytes / 1e6).toString() + ' MB'
}

function renderPrompt(messages: Record<string, Object>[], tools: Object[] | null): string {
  return LOCAL_MODEL.template === 'qwen3.5' ? renderQwen35Prompt(messages, tools) : renderQwenPrompt(messages, tools)
}

function parseReply(text: string, tools: Object[] | null): QwenReply {
  return LOCAL_MODEL.template === 'qwen3.5' ? parseQwen35Reply(text, tools) : parseQwenReply(text)
}
/** Six of the phone's fourteen cores: as many as there are fast ones, leaving the slow four and the UI alone. */
const N_THREADS: number = 6
const DEFAULT_MAX_TOKENS: number = 4096

let filesDirectory: string = ''
let loading: Promise<boolean> | null = null
let queueTail: Promise<void> = Promise.resolve()
let runningId: number = 0
let nextId: number = 0
let lastStatus: string = ''

/** Called once from EntryAbility, before any request. */
export function initLocalModel(filesDir: string): void { filesDirectory = filesDir }

export function localModelPath(): string { return filesDirectory + '/models/' + LOCAL_MODEL.file }

function adapterPath(a: LocalModelAdapter): string { return filesDirectory + '/models/' + a.file }

function wholeFile(path: string, bytes: number): boolean {
  try { return fs.statSync(path).size === bytes } catch (_e) { return false }
}

/** The files are there and whole (downloadLocalModel checked their hashes before they were given these names). */
export function localModelPresent(): boolean {
  if (LOCAL_MODEL.name.length === 0 || filesDirectory.length === 0 || !wholeFile(localModelPath(), LOCAL_MODEL.bytes)) { return false }
  for (let a of LOCAL_MODEL.adapters) {
    if (!wholeFile(adapterPath(a), a.bytes)) { return false }
  }
  return true
}

/**
 * The adapter a request is answered with, '' for the model alone: 'refine' when it asks for a change of what exists, 'repair'
 * when it quotes a failure (describeRequest, which vera-tuning's export sorts its examples by too), and only when the model
 * has that one.
 */
export function adapterFor(messages: Record<string, Object>[], known: LocalModelAdapter[] = LOCAL_MODEL.adapters): string {
  let user = ''
  for (let m of messages) {
    if (m['role'] === 'user' && typeof m['content'] === 'string') { user = m['content'] as string }
  }
  let system = messages.length > 0 && messages[0]['role'] === 'system' && typeof messages[0]['content'] === 'string' ? messages[0]['content'] as string : ''
  let turn = describeRequest(system, user).turn
  for (let a of known) {
    if (a.name === turn) { return a.name }
  }
  return ''
}

/** A line for the status bar: what the on-device model is doing, '' before it was asked for anything. */
export function localModelStatus(): string { return lastStatus }

/** What one request came back with, besides the text. */
export class LocalCompletion {
  content: string = ''
  reply: QwenReply = new QwenReply()
  /** 'stop', 'length' or 'tool_calls', as chat-completions says it. */
  finishReason: string = ''
  inputTokens: number = 0
  cachedTokens: number = 0
  outputTokens: number = 0
  prefillMs: number = 0
  decodeMs: number = 0
}

function ensureLoaded(): Promise<boolean> {
  if (loading !== null) { return loading }
  if (LOCAL_MODEL.name.length === 0) { return Promise.reject(new Error('No on-device model: ' + localModelConfigError())) }
  if (!localModelPresent()) {
    return Promise.reject(new Error('The on-device model is not on this phone yet (' + LOCAL_MODEL.file +
      '); it downloads on the first start with --ps localModel 1'))
  }
  let config: Record<string, Object> = {}
  config['model_path'] = localModelPath()
  config['n_ctx'] = LOCAL_MODEL.nCtx
  config['n_threads'] = N_THREADS
  for (let a of LOCAL_MODEL.adapters) { config[a.name + '_path'] = adapterPath(a) }
  lastStatus = 'Loading the on-device model'
  let started = Date.now()
  let p = nativeChatInit(JSON.stringify(config)).then((ok: boolean): boolean => {
    lastStatus = ok ? 'On-device model loaded in ' + (Date.now() - started).toString() + ' ms' : 'The on-device model did not load'
    console.info('VERA-LOCAL ' + lastStatus)
    if (!ok) { loading = null }
    return ok
  })
  loading = p
  return p
}

function numberOr(payload: Record<string, Object>, key: string, fallback: number): number {
  let v = payload[key]
  return typeof v === 'number' ? v as number : fallback
}

/** Runs `job` after every request queued before it; the queue goes on whether it succeeds or not. */
function enqueue<T>(job: () => Promise<T>): Promise<T> {
  let result = queueTail.then(job)
  queueTail = result.then((): void => {}, (): void => {})
  return result
}

/**
 * One chat-completions request, answered on the phone. `onShown` gets the reply's text as it is written, never a tool
 * call; the result holds all of it. Throws when the model is missing or fails, and cancellationError() when cancelled.
 */
export function localChat(payload: Record<string, Object>, onShown: (piece: string) => void,
    cancellation?: OperationCancellation): Promise<LocalCompletion> {
  return executeLocalChat(payload, onShown, cancellation, null)
}

/** Codewriter pipelines supply the final logical messages and explicit adapter selection. */
export function localChatPrepared(payload: Record<string, Object>, adapter: string, onShown: (piece: string) => void,
    cancellation?: OperationCancellation): Promise<LocalCompletion> {
  return executeLocalChat(payload, onShown, cancellation, adapter)
}

function executeLocalChat(payload: Record<string, Object>, onShown: (piece: string) => void,
    cancellation: OperationCancellation | undefined, preparedAdapter: string | null): Promise<LocalCompletion> {
  let id = ++nextId
  return enqueue<LocalCompletion>(async (): Promise<LocalCompletion> => {
    throwIfCancelled(cancellation)
    let ok = await ensureLoaded()
    if (!ok) { throw new Error('The on-device model did not load') }
    throwIfCancelled(cancellation)
    // As this release was trained to be asked (LocalRequest.ets).
    let inputMessages = payload['messages'] as Record<string, Object>[]
    let messages = preparedAdapter === null ? localRequest(inputMessages, LOCAL_MODEL.requestsV2, LOCAL_MODEL.formOnly) : inputMessages
    let tools = Array.isArray(payload['tools']) ? payload['tools'] as Object[] : null
    let toolsCallable = tools !== null && payload['tool_choice'] !== 'none'
    let params: Record<string, Object> = {}
    params['prompt'] = renderPrompt(messages, tools)
    params['adapter'] = preparedAdapter === null ? adapterFor(messages) : preparedAdapter
    params['max_tokens'] = Math.max(1, Math.round(numberOr(payload, 'max_tokens', DEFAULT_MAX_TOKENS)))
    params['temperature'] = numberOr(payload, 'temperature', 0.2)
    params['top_p'] = numberOr(payload, 'top_p', 0.95)
    // A new seed each request: a caller that asks again (a second attempt) expects another answer, as the cloud gives.
    params['seed'] = typeof payload['seed'] === 'number' ? payload['seed'] as number : Math.floor(Math.random() * 2147483647)
    let written = ''
    let start = -1  // where the answer begins in `written`: past a leading <think> block
    let shown = 0
    let settled = false
    let unregister = cancellation !== undefined
      ? cancellation.onCancel((): void => { if (runningId === id) { nativeChatStop() } }) : (): void => {}
    runningId = id
    lastStatus = 'On-device model writing'
    let native: NativeChatReply
    try {
      native = await nativeChatRun(JSON.stringify(params), (piece: string): void => {
        if (settled) { return }
        written += piece
        if (start < 0) {
          start = LOCAL_MODEL.template === 'qwen3.5' ? answerStart(written) : 0
          if (start < 0) { return }
          shown = start
        }
        let upTo = shownSoFar(written)
        if (upTo > shown) {
          onShown(written.substring(shown, upTo))
          shown = upTo
        }
      })
    } finally {
      settled = true
      runningId = 0
      unregister()
    }
    if (native.finish === 'cancelled' || isCancelled(cancellation)) { throw cancellationError() }
    if (native.finish === 'error') {
      lastStatus = 'On-device model: ' + native.error
      throw new Error('On-device model: ' + native.error)
    }
    let out = new LocalCompletion()
    out.reply = parseReply(native.text, tools)
    // The text outside the calls and past a leading <think> block; without either, the reply as written.
    out.content = out.reply.content
    if (!toolsCallable && out.reply.toolCalls.length > 0) {
      // Tools were shown but not offered this round: a call the model wrote anyway is not made, and its text stays the answer.
      out.reply.toolCalls = []
      out.content = LOCAL_MODEL.template === 'qwen3.5' ? qwen35Answer(native.text) : native.text
      out.reply.content = out.content
    }
    // The text not yet shown: the tail, or nothing when what was shown is not how the text begins.
    let before = start < 0 ? '' : written.substring(start, shown)
    if (out.content.length > before.length && out.content.startsWith(before)) { onShown(out.content.substring(before.length)) }
    // An unfinished call is no call (QwenTemplate's readCall35), so a reply the limit cut inside one stays 'length'.
    out.finishReason = out.reply.toolCalls.length > 0 ? 'tool_calls' : (native.finish === 'length' ? 'length' : 'stop')
    out.inputTokens = native.inputTokens
    out.cachedTokens = native.cachedTokens
    out.outputTokens = native.outputTokens
    out.prefillMs = native.prefillMs
    out.decodeMs = native.decodeMs
    lastStatus = 'On-device model: ' + native.inputTokens.toString() + ' tokens in (' + native.cachedTokens.toString() +
      ' kept), ' + native.outputTokens.toString() + ' out, ' + Math.round(native.prefillMs + native.decodeMs).toString() + ' ms'
    let adapter = params['adapter'] as string
    console.info('VERA-LOCAL ' + lastStatus + ' adapter=' + (adapter.length > 0 ? adapter : 'none') + ' finish=' + out.finishReason)
    return out
  })
}

function usageOf(c: LocalCompletion): Record<string, Object> {
  let usage: Record<string, Object> = {}
  usage['prompt_tokens'] = c.inputTokens
  usage['completion_tokens'] = c.outputTokens
  usage['total_tokens'] = c.inputTokens + c.outputTokens
  usage['prompt_cache_hit_tokens'] = c.cachedTokens
  return usage
}

function toolCallsOf(c: LocalCompletion, streamed: boolean): Object[] {
  let calls: Object[] = []
  for (let i = 0; i < c.reply.toolCalls.length; i++) {
    let fn: Record<string, Object> = {}
    fn['name'] = c.reply.toolCalls[i].name
    fn['arguments'] = c.reply.toolCalls[i].arguments
    let call: Record<string, Object> = {}
    if (streamed) { call['index'] = i }
    call['id'] = 'call_local_' + i.toString()
    call['type'] = 'function'
    call['function'] = fn
    calls.push(call)
  }
  return calls
}

function sseLine(delta: Record<string, Object> | null, finish: string, usage: Record<string, Object> | null): string {
  let chunk: Record<string, Object> = {}
  let choices: Object[] = []
  if (delta !== null || finish.length > 0) {
    let choice: Record<string, Object> = {}
    choice['index'] = 0
    let empty: Record<string, Object> = {}
    choice['delta'] = delta !== null ? delta : empty
    if (finish.length > 0) { choice['finish_reason'] = finish }
    choices.push(choice)
  }
  chunk['choices'] = choices
  if (usage !== null) { chunk['usage'] = usage }
  return 'data: ' + JSON.stringify(chunk)
}

/**
 * A streaming request, its answer handed to `onLine` as the SSE lines the cloud would have sent (without the newline):
 * content as it is written, then the tool calls, the finish reason and the usage, then `data: [DONE]`.
 */
export async function localChatStream(payload: Record<string, Object>, onLine: (line: string) => void,
    cancellation?: OperationCancellation): Promise<LocalCompletion> {
  let c = await localChat(payload, (piece: string): void => {
    let delta: Record<string, Object> = {}
    delta['content'] = piece
    onLine(sseLine(delta, '', null))
  }, cancellation)
  if (c.reply.toolCalls.length > 0) {
    let delta: Record<string, Object> = {}
    delta['tool_calls'] = toolCallsOf(c, true)
    onLine(sseLine(delta, '', null))
  }
  onLine(sseLine(null, c.finishReason, null))
  onLine(sseLine(null, '', usageOf(c)))
  onLine('data: [DONE]')
  return c
}

/** A request answered all at once: the response body the cloud would have sent. */
export async function localChatBody(payload: Record<string, Object>, cancellation?: OperationCancellation): Promise<string> {
  let c = await localChat(payload, (_piece: string): void => {}, cancellation)
  let message: Record<string, Object> = {}
  message['role'] = 'assistant'
  message['content'] = c.content
  if (c.reply.toolCalls.length > 0) { message['tool_calls'] = toolCallsOf(c, false) }
  let choice: Record<string, Object> = {}
  choice['index'] = 0
  choice['message'] = message
  choice['finish_reason'] = c.finishReason
  let body: Record<string, Object> = {}
  body['model'] = LOCAL_MODEL.name
  body['choices'] = [choice]
  body['usage'] = usageOf(c)
  return JSON.stringify(body)
}

/**
 * localChatBody for a caller with a person waiting on it (Vera.Ask, Vera.Live), given up after `ms`, the wait behind other
 * requests included: one still waiting never starts, one being written stops.
 */
export async function localChatBodyWithin(payload: Record<string, Object>, ms: number): Promise<string> {
  let controller = new OperationController()
  let timer = -1
  let late = new Promise<string>((_resolve, reject) => {
    timer = setTimeout((): void => {
      reject(new Error('The on-device model did not answer in ' + Math.round(ms / 1000).toString() + ' s'))
      controller.cancel()
    }, ms)
  })
  try {
    return await Promise.race([localChatBody(payload, controller), late])
  } finally {
    clearTimeout(timer)
  }
}

/**
 * Lets go of the model's memory (the mapping, the context, the checkpoints) once it is switched off: after the requests
 * already queued, and not at all when it was switched on again meanwhile. The next request loads it anew.
 */
export function releaseLocalModel(): Promise<void> {
  return enqueue<void>(async (): Promise<void> => {
    if (settings.useLocalModel() || loading === null) { return }
    try { await loading } catch (_e) {}
    if (settings.useLocalModel()) { return }
    nativeChatFree()
    loading = null
    lastStatus = ''
  })
}

async function sha256Of(path: string): Promise<string> {
  try {
    let md = cryptoFramework.createMd('SHA256')
    let file = fs.openSync(path, fs.OpenMode.READ_ONLY)
    let failed = false
    try {
      let buffer = new ArrayBuffer(4 * 1024 * 1024)
      let offset = 0
      while (true) {
        let n = fs.readSync(file.fd, buffer, { offset: offset })
        if (n <= 0) { break }
        await md.update({ data: new Uint8Array(buffer.slice(0, n)) })
        offset += n
      }
    } catch (e) {
      failed = true
      throw e as Error
    } finally {
      try { fs.closeSync(file) } catch (e) {
        if (!failed) { throw e as Error }
      }
    }
    let digest = await md.digest()
    let hex: string[] = []
    for (let i = 0; i < digest.data.length; i++) {
      let b = digest.data[i]
      hex.push((b < 16 ? '0' : '') + b.toString(16))
    }
    return hex.join('')
  } catch (e) {
    throw new Error('SHA-256 validation failed: ' + (e as Error).message)
  }
}

let downloading: Promise<boolean> | null = null
/** A download that brings nothing for this long is given up, so it can be asked for again. */
export const DOWNLOAD_STALL_MS: number = 60000
let stallMs: number = DOWNLOAD_STALL_MS

/** For the host checks. */
export function setDownloadStallMs(ms: number): void { stallMs = ms }

/**
 * Fetches the model file and its adapters once, checks them and puts them in place; true when they are there afterwards. A second call while
 * one is running waits for it. `onStatus` hears the progress.
 */
export function downloadLocalModel(context: common.Context, onStatus: (status: string) => void): Promise<boolean> {
  if (localModelPresent()) { return Promise.resolve(true) }
  if (downloading !== null) { return downloading }
  let say = (s: string): void => { lastStatus = s; onStatus(s); console.info('VERA-LOCAL ' + s) }
  if (LOCAL_MODEL.name.length === 0) {
    say('No on-device model: ' + localModelConfigError())
    return Promise.resolve(false)
  }
  let fetchFile = async (url: string, path: string, bytes: number, sha256: string): Promise<void> => {
    let part = path + '.part'
    try { fs.unlinkSync(part) } catch (_e) {}
    try {
      // Half a gigabyte is not taken over a metered network without being asked: there it waits and is given up as stalled.
      let task = await request.downloadFile(context, { url: url, filePath: part, enableMetered: false })
      let timer = -1
      try {
        await new Promise<void>((resolve, reject) => {
          let paused = false
          let watch = (): void => {
            clearTimeout(timer)
            timer = setTimeout((): void => {
              reject(new Error((paused ? 'the download is paused' : 'nothing came') + ' for ' + Math.round(stallMs / 1000).toString() +
                ' s; it needs a network that is not metered (Wi-Fi). Switch the model off and on to try again'))
            }, stallMs)
          }
          let last = -1
          task.on('progress', (received: number, total: number): void => {
            if (received !== last) { last = received; paused = false; watch() }
            if (total > 0) { lastStatus = 'Downloading the on-device model ' + Math.floor(received * 100 / total).toString() + '%' }
          })
          task.on('complete', (): void => { resolve() })
          task.on('fail', (err: number): void => { reject(new Error('download failed, code ' + err.toString())) })
          // The system may go on by itself from a pause; only the time without a byte says it did not.
          task.on('pause', (): void => { paused = true; lastStatus = 'The on-device model\'s download is paused' })
          task.on('remove', (): void => { reject(new Error('the download was removed')) })
          watch()
        })
      } catch (e) {
        try { await task.delete() } catch (_e) {}
        throw e as Error
      } finally {
        clearTimeout(timer)
      }
      let size = fs.statSync(part).size
      if (size !== bytes) { throw new Error('the file is ' + size.toString() + ' bytes, not ' + bytes.toString()) }
      say('Checking the on-device model')
      let hash = await sha256Of(part)
      if (hash !== sha256) { throw new Error('its SHA-256 is ' + hash + ', not local-model.json\'s') }
      fs.renameSync(part, path)
    } catch (e) {
      try { fs.unlinkSync(part) } catch (_e) {}
      throw e as Error
    }
  }
  let run = async (): Promise<boolean> => {
    let dir = filesDirectory + '/models'
    try { fs.mkdirSync(dir, true) } catch (_e) {}
    say('Downloading the on-device model (' + localModelSize() + ')')
    try {
      if (!wholeFile(localModelPath(), LOCAL_MODEL.bytes)) {
        await fetchFile(LOCAL_MODEL.url, localModelPath(), LOCAL_MODEL.bytes, LOCAL_MODEL.sha256)
      }
      for (let a of LOCAL_MODEL.adapters) {
        if (!wholeFile(adapterPath(a), a.bytes)) { await fetchFile(a.url, adapterPath(a), a.bytes, a.sha256) }
      }
      say('On-device model downloaded')
      return true
    } catch (e) {
      say('The on-device model did not download: ' + (e as Error).message)
      return false
    } finally {
      downloading = null
    }
  }
  downloading = run()
  return downloading
}
