/**
 * ArkTS interface for the llama.cpp embeddings NAPI module (`libllama.so`), plus the shared generation
 * request/result types and rawfile loader used by Vera's callers.
 */

import { resourceManager } from '@kit.LocalizationKit'
import { util } from '@kit.ArkTS'
import nativeLlama from 'libllama.so'

export class GenerateRequest {
  systemPrompt: string = ''
  /** Base code language, not appended widget or refinement rules. */
  baseLanguage: string = ''
  userPrompt: string = ''
  grammar: string = ''
  maxTokens: number = 2048
  temperature: number = 0.2
  topP: number = 0.95
  seed: number = 42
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

/** Loads the embedding model on a worker thread; the promise says whether it loaded. */
export function nativeEmbedInit(configJson: string): Promise<boolean> {
  return nativeLlama.llamaEmbedInit(configJson)
}

/** Embeds the texts on a worker thread, never on the UI thread. */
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

/** Dot product of `query` against each of `count` `dimension`-wide rows of `corpus`, in native C++. */
export function nativeScanCorpus(query: number[], corpus: Float32Array, dimension: number, count: number): Float32Array {
  return nativeLlama.llamaScanCorpus(query, corpus, dimension, count)
}

export async function loadRawfileText(mgr: resourceManager.ResourceManager, name: string): Promise<string> {
  try {
    let data = await mgr.getRawFileContent(name)
    return util.TextDecoder.create('utf-8').decodeToString(data)
  } catch (e) {
    throw e as Error
  }
}

/** Legacy prefix completion adapter retained for the codewriter's native template tests and host compatibility.
 *  Product generation uses Dealer's local stream provider (libdealer.so); this class no longer drives libllama.so. */
export class LlamaEngine {
  private initialized: boolean = false
  isReady(): boolean { return this.initialized }
  init(_configJson: string): boolean { return false }
  buildPrompt(request: GenerateRequest): string {
    let parts: string[] = []
    parts.push('<|im_start|>system\n')
    parts.push(request.systemPrompt)
    parts.push('\n<|im_end|>\n')
    if (request.previousSource.length > 0) {
      parts.push('<|im_start|>assistant\n')
      parts.push(request.previousSource)
      parts.push('\n<|im_end|>\n')
      parts.push('<|im_start|>user\n')
      parts.push('Refine the program above: ' + request.userPrompt)
      parts.push('\n<|im_end|>\n')
    } else {
      parts.push('<|im_start|>user\n')
      parts.push(request.userPrompt)
      parts.push('\n<|im_end|>\n')
    }
    parts.push('<|im_start|>assistant\n')
    return parts.join('')
  }
  completePrefix(_prefix: string, _grammar: string, _maxTokens: number, _temperature: number,
      _topP: number, _seed: number, _onToken: TokenCallback): GenerateResult {
    return new GenerateResult()
  }
  stop(): void {}
}

export const engine: LlamaEngine = new LlamaEngine()
