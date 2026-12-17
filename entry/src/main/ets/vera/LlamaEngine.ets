/**
 * ArkTS interface for the llama.cpp NAPI module (entry/src/main/cpp/, loaded as libllama.so): the embedding model that
 * searches the phone's functions (VeraEmbeddings.ets) and the on-device chat model (LocalModel.ets). Also the request and
 * result of one code-writing model call, which the cloud engine (DeepSeekEngine.ets) and the chat share.
 */

import { resourceManager } from '@kit.LocalizationKit'
import { util } from '@kit.ArkTS'
import nativeLlama, { NativeChatResult } from 'libllama.so'

export class GenerateRequest {
  systemPrompt: string = ''
  /** Base code language, not appended widget or refinement rules. */
  baseLanguage: string = ''
  userPrompt: string = ''
  maxTokens: number = 2048
  temperature: number = 0.2
  previousSource: string = ''
  /** previousSource failed to compile and the reply is SEARCH/REPLACE edits to it (VeraRepair), returned raw. */
  repairByEdit: boolean = false
  /** The model may not call tools (search, SDK lookup) for this request; they stay defined so the cached prompt prefix still matches. */
  toolsOff: boolean = false
  /** std/ui components the system prompt describes; empty means all of them. */
  uiSelected: string[] = []
  /** Offer find_ui_component to the model. */
  uiTool: boolean = true
}

export type TokenCallback = (token: string) => void

export class GenerateResult {
  text: string = ''
  inputTokens: number = 0
  outputTokens: number = 0
  cacheHitTokens: number = 0
  finishReason: string = ''
  prefillMs: number = 0
  thinkMs: number = 0
  toolRounds: number = 0
}

/**
 * Passthroughs to the embedding half of the same native module, for
 * VeraEmbeddings.ets -- not a second `import ... from 'libllama.so'` (that
 * fails at runtime: "Load native module failed, ModuleName:
 * @normalized:Y&&&libllama.so&", confirmed on-device this session), and not
 * a forwarded reference to the module object either (confirmed separately:
 * the import only resolves to a real object at a call site inside *this*
 * file -- handing the reference itself to another file comes back
 * undefined). One import, one place; everything else calls through here.
 */
/** Loads the embedding model on a worker thread; the promise says whether it loaded. */
export function nativeEmbedInit(configJson: string): Promise<boolean> {
  return nativeLlama.llamaEmbedInit(configJson)
}

/** Embeds the texts on a worker thread, never on the UI thread (napi_llama.cpp's LlamaEmbedBatch). */
export function nativeEmbedBatch(texts: string[]): Promise<number[][]> {
  return nativeLlama.llamaEmbedBatch(texts)
}

/** "stub" for a build without llama.cpp, "llama.cpp <commit>" otherwise, "unknown" if the module predates the call. */
export function nativeBuildInfo(): string {
  try {
    return nativeLlama.llamaBuildInfo()
  } catch (_e) {
    return 'unknown'
  }
}

export function nativeEmbedFree(): void {
  nativeLlama.llamaEmbedFree()
}

/** Dot product of `query` against each of `count` `dimension`-wide rows of
 * `corpus`, in native C++ -- see napi_llama.cpp's LlamaScanCorpus for why
 * this moved out of ArkTS, and why `count` is passed explicitly rather
 * than left for the native side to infer from the typed array alone.
 * Returns one score per row, in corpus order. */
export function nativeScanCorpus(query: number[], corpus: Float32Array, dimension: number, count: number): Float32Array {
  return nativeLlama.llamaScanCorpus(query, corpus, dimension, count)
}

/** What one request to the on-device chat model came back with (napi_llama.cpp's LlamaChatRun). */
export class NativeChatReply {
  text: string = ''
  /** "stop", "length", "cancelled" or "error" */
  finish: string = ''
  error: string = ''
  inputTokens: number = 0
  cachedTokens: number = 0
  outputTokens: number = 0
  prefillMs: number = 0
  decodeMs: number = 0
}

/** Loads the on-device chat model (LocalModel.ets) on a worker thread; again only when the config differs. */
export function nativeChatInit(configJson: string): Promise<boolean> {
  return nativeLlama.llamaChatInit(configJson)
}

/** One reply, written on a worker thread; `onPiece` shows it as it comes, the result holds all of it. */
export async function nativeChatRun(paramsJson: string, onPiece: (piece: string) => void): Promise<NativeChatReply> {
  let native: NativeChatResult = await nativeLlama.llamaChatRun(paramsJson, onPiece)
  let out = new NativeChatReply()
  out.text = native.text
  out.finish = native.finish
  out.error = native.error
  out.inputTokens = native.inputTokens
  out.cachedTokens = native.cachedTokens
  out.outputTokens = native.outputTokens
  out.prefillMs = native.prefillMs
  out.decodeMs = native.decodeMs
  return out
}

export function nativeChatStop(): void {
  try { nativeLlama.llamaChatStop() } catch (_e) {}
}

export function nativeChatFree(): void {
  try { nativeLlama.llamaChatFree() } catch (_e) {}
}

export async function loadRawfileText(mgr: resourceManager.ResourceManager, name: string): Promise<string> {
  try {
    let data = await mgr.getRawFileContent(name)
    return util.TextDecoder.create('utf-8').decodeToString(data)
  } catch (e) {
    throw e as Error
  }
}
