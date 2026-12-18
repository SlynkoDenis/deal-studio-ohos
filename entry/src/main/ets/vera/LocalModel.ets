/**
 * The on-device model in place of the cloud: a model vera-tuning fine-tuned on the app's own requests
 * (github.com/egavrin/vera-tuning), run by llama.cpp on the phone's CPU. Which one, where its files are and what it was
 * trained in is rawfile/local-model.json's to say (LocalModelConfig.ets, LOCAL_MODEL), not this file's.
 *
 * Prompt rendering and reply parsing live in libdealer.so (local_chat.cpp); this file keeps the download,
 * presence, configuration and the thin compatibility runner used by the codewriter / legacy local path.
 */

import { common } from '@kit.AbilityKit'
import { request } from '@kit.BasicServicesKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { dealerLocalConfigure, dealerLocalFree, dealerLocalRun, dealerLocalStop, DealerNativeLocalAdapter, DealerNativeLocalModel, DealerNativeLocalResult } from 'libdealer.so'
import { localRequest } from './LocalRequest'
import { LOCAL_MODEL, LocalModelAdapter, localModelConfigError } from './LocalModelConfig'
import { settings } from './SettingsStore'
import { OperationCancellation, isCancelled, cancellationError } from './OperationCancellation'

/** The model's download size in MB, the base and its adapters together, from the sizes local-model.json gives. */
export function localModelSize(): string {
  let bytes = LOCAL_MODEL.bytes
  for (let a of LOCAL_MODEL.adapters) { bytes += a.bytes }
  return Math.round(bytes / 1e6).toString() + ' MB'
}

let filesDirectory: string = ''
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

/** The runtime configuration passed to the native local model runtime. */
export function localModelNativeConfig(): DealerNativeLocalModel {
  let adapters: DealerNativeLocalAdapter[] = []
  for (let a of LOCAL_MODEL.adapters) {
    let one: DealerNativeLocalAdapter = { name: a.name, path: adapterPath(a) }
    adapters.push(one)
  }
  let config: DealerNativeLocalModel = {
    modelPath: localModelPath(), nCtx: LOCAL_MODEL.nCtx, nThreads: 6,
    template: LOCAL_MODEL.template, adapters: adapters
  }
  return config
}

/** A line for the status bar: what the on-device model is doing, '' before it was asked for anything. */
export function localModelStatus(): string { return lastStatus }

export class LocalToolCall {
  name: string = ''
  arguments: string = '{}'
}

export class LocalReply {
  content: string = ''
  toolCalls: LocalToolCall[] = []
}

/** What one request came back with, besides the text. */
export class LocalCompletion {
  content: string = ''
  reply: LocalReply = new LocalReply()
  /** 'stop', 'length' or 'tool_calls', as chat-completions says it. */
  finishReason: string = ''
  inputTokens: number = 0
  cachedTokens: number = 0
  outputTokens: number = 0
  prefillMs: number = 0
  decodeMs: number = 0
}

function numberOr(payload: Record<string, Object>, key: string, fallback: number): number {
  let v = payload[key]
  return typeof v === 'number' ? v as number : fallback
}

/**
 * One chat-completions request, answered on the phone. `onShown` gets the reply's text as it is written, never a tool
 * call; the result holds all of it.
 */
export function localChat(payload: Record<string, Object>, onShown: (piece: string) => void,
    cancellation?: OperationCancellation): Promise<LocalCompletion> {
  let messages = localRequest(payload['messages'] as Record<string, Object>[], LOCAL_MODEL.requestsV2)
  let prepared: Record<string, Object> = {}
  Object.keys(payload).forEach((key: string): void => { prepared[key] = payload[key] })
  prepared['messages'] = messages
  return executeLocalChat(prepared, onShown, cancellation)
}

/** Codewriter pipelines supply the final logical messages and explicit adapter selection. */
export function localChatPrepared(payload: Record<string, Object>, adapter: string, onShown: (piece: string) => void,
    cancellation?: OperationCancellation): Promise<LocalCompletion> {
  let prepared: Record<string, Object> = {}
  Object.keys(payload).forEach((key: string): void => { prepared[key] = payload[key] })
  prepared['adapter'] = adapter
  return executeLocalChat(prepared, onShown, cancellation)
}

function executeLocalChat(payload: Record<string, Object>, onShown: (piece: string) => void,
    cancellation?: OperationCancellation): Promise<LocalCompletion> {
  if (LOCAL_MODEL.name.length === 0) {
    return Promise.reject(new Error('No on-device model: ' + localModelConfigError()))
  }
  if (!localModelPresent()) {
    return Promise.reject(new Error('The on-device model is not on this phone yet (' + LOCAL_MODEL.file +
      '); it downloads on the first start with --ps localModel 1'))
  }
  if (isCancelled(cancellation)) { return Promise.reject(cancellationError()) }
  try {
    dealerLocalConfigure(localModelNativeConfig())
  } catch (e) {
    return Promise.reject(e as Error)
  }
  let unregister = cancellation !== undefined
    ? cancellation.onCancel((): void => { dealerLocalStop() }) : (): void => {}
  return dealerLocalRun(JSON.stringify(payload), onShown).then((native: DealerNativeLocalResult): LocalCompletion => {
    if (native.finish === 'cancelled' || isCancelled(cancellation)) { throw cancellationError() }
    if (native.finish === 'error') {
      lastStatus = 'On-device model: ' + native.error
      throw new Error('On-device model: ' + native.error)
    }
    let out = new LocalCompletion()
    out.reply.content = native.content
    for (let call of native.toolCalls) {
      let one = new LocalToolCall()
      one.name = call.name
      one.arguments = call.arguments
      out.reply.toolCalls.push(one)
    }
    out.content = native.content
    out.finishReason = out.reply.toolCalls.length > 0 ? 'tool_calls' : (native.finish === 'length' ? 'length' : 'stop')
    out.inputTokens = native.inputTokens
    out.cachedTokens = native.cachedTokens
    out.outputTokens = native.outputTokens
    out.prefillMs = native.prefillMs
    out.decodeMs = native.decodeMs
    lastStatus = 'On-device model: ' + native.inputTokens.toString() + ' tokens in (' + native.cachedTokens.toString() +
      ' kept), ' + native.outputTokens.toString() + ' out, ' + Math.round(native.prefillMs + native.decodeMs).toString() + ' ms'
    console.info('VERA-LOCAL ' + lastStatus + ' adapter=' + String(payload['adapter'] || 'none') + ' finish=' + out.finishReason)
    return out
  }).finally((): void => { unregister() })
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

/**
 * Lets go of the model's memory (the mapping, the context, the checkpoints) once it is switched off: after the requests
 * already queued, and not at all when it was switched on again meanwhile. The next request loads it anew.
 */
export function releaseLocalModel(): Promise<void> {
  if (settings.useLocalModel()) { return Promise.resolve() }
  return dealerLocalFree().then((): void => {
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
