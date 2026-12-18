export const llamaEmbedInit: (configJson: string) => Promise<boolean>
export const llamaEmbedBatch: (texts: string[]) => Promise<number[][]>
export const llamaEmbedFree: () => void
export const llamaScanCorpus: (query: number[], corpus: Float32Array, dimension: number, count: number) => Float32Array
export const llamaBuildInfo: () => string
