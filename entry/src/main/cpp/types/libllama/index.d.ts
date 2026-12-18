export const llamaEmbedInit: (configJson: string) => Promise<boolean>
export const llamaEmbedBatch: (texts: string[]) => Promise<number[][]>
export const llamaEmbedFree: () => void
export const llamaScanCorpus: (query: number[], corpus: Float32Array, dimension: number, count: number) => Float32Array
export const llamaBuildInfo: () => string

export interface NativeChatResult {
  text: string
  /** "stop", "length", "cancelled" or "error" */
  finish: string
  error: string
  inputTokens: number
  cachedTokens: number
  outputTokens: number
  prefillMs: number
  decodeMs: number
}

export const llamaChatInit: (configJson: string) => Promise<boolean>
export const llamaChatRun: (paramsJson: string, onPiece: (piece: string) => void) => Promise<NativeChatResult>
export const llamaChatStop: () => void
export const llamaChatFree: () => void
