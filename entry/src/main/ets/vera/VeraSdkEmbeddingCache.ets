/**
 * The vectors of VeraSdkIndex's corpus, for find_sdk_function's embedding search. EmbeddingGemma runs only through the
 * native llama.cpp binding, so they are computed host-side by tools/build-sdk-embeddings.py, against the same
 * sdk-index.json and the same GGUF, and bundled as the rawfile sdk-embeddings.bin. The corpus is static, so the bundled
 * file is the only source: one that does not match the index or the model is a build error, reported, never patched over.
 *
 * The header carries sourceHash over the corpus's entry identities (sdk-index.json was rebuilt) and modelHash over
 * VeraEmbeddings.MODEL_FILE (the embedding model changed); neither covers the embedded text, so FORMAT_VERSION is bumped
 * when embedding_text changes in tools/build-sdk-embeddings.py.
 */

import { hilog } from '@kit.PerformanceAnalysisKit'
import { resourceManager } from '@kit.LocalizationKit'
import { SdkEntry, sdkIndexEntries, SdkTargetFilter } from './VeraSdkIndex'
import { embedOne, MODEL_FILE } from './VeraEmbeddings'
import { nativeScanCorpus } from './LlamaEngine'

const DOMAIN = 0x0000
/** 'VSD1' as an int32 -- just a tag to reject a file that isn't this cache. */
const MAGIC = 0x56534431
const FORMAT_VERSION = 4
const HEADER_INTS = 6 // magic, version, count, dimension, source hash, model hash
const BUNDLED_RAWFILE = 'sdk-embeddings.bin'

function sdkKey(e: SdkEntry): string { return e.kit + '.' + e.module + '.' + e.name }

function fnv1a(s: string, seed: number): number {
  let h = seed
  for (let i = 0; i < s.length; i++) {
    h = h ^ s.charCodeAt(i)
    h = Math.imul(h, 0x01000193)
  }
  return h >>> 0
}

/** Over entry identity only (kit.module.name), as tools/build-sdk-embeddings.py computes it. */
function sourceHash(entries: SdkEntry[]): number {
  let h = 0x811c9dc5
  for (let e of entries) { h = fnv1a(sdkKey(e), h) }
  return h >>> 0
}

/** Over VeraEmbeddings.MODEL_FILE, as tools/build-sdk-embeddings.py computes it. */
function modelHash(): number {
  return fnv1a(MODEL_FILE, 0x811c9dc5)
}

/** One L2-normalized vector per entry, in sdkIndexEntries() order, flattened. */
let vectors: Float32Array | null = null
let dimension = 0

/**
 * Reads the bundled vectors once the index is loaded. Every header field is read through `>>> 0`: Int32Array reads a
 * 32-bit pattern as signed, while the hashes are unsigned (modelHash is above 0x80000000).
 */
export async function loadSdkEmbeddings(mgr: resourceManager.ResourceManager): Promise<void> {
  let entries = sdkIndexEntries()
  // getRawFileContent's Uint8Array may not start at byte 0 of its buffer: slice() gives views a buffer of their own.
  let data: Uint8Array
  try {
    data = await mgr.getRawFileContent(BUNDLED_RAWFILE)
  } catch (e) {
    throw new Error('Could not read ' + BUNDLED_RAWFILE + ': ' + (e as Error).message)
  }
  let header = new Int32Array(data.slice(0, HEADER_INTS * 4).buffer)
  let count = header[2] >>> 0
  let dim = header[3] >>> 0
  if ((header[0] >>> 0) !== MAGIC || (header[1] >>> 0) !== FORMAT_VERSION || count !== entries.length ||
      (header[4] >>> 0) !== sourceHash(entries) || (header[5] >>> 0) !== modelHash() ||
      data.byteLength < HEADER_INTS * 4 + count * dim * 4) {
    throw new Error(BUNDLED_RAWFILE + ' does not match sdk-index.json or the embedding model: rebuild it with tools/build-sdk-embeddings.py')
  }
  vectors = new Float32Array(data.slice(HEADER_INTS * 4, HEADER_INTS * 4 + count * dim * 4).buffer)
  dimension = dim
  hilog.info(DOMAIN, 'VERA', 'VERA-SDK-EMBED ' + count.toString() + ' vectors, dim=' + dim.toString())
}

/** An SDK function and its cosine similarity to the query. */
export class ScoredSdk {
  entry: SdkEntry
  score: number

  constructor(entry: SdkEntry, score: number) {
    this.entry = entry
    this.score = score
  }
}

/**
 * Every sdk candidate for `need` that `only` accepts, with its cosine similarity, over the whole corpus, best first.
 * Called once the search is ready (VeraCapabilities.searchReady).
 */
export async function scoreSdk(need: string, only: SdkTargetFilter | null = null): Promise<ScoredSdk[]> {
  let queryStartedAt = Date.now()
  let q = await embedOne(need)
  if (q === null) { throw new Error('the search model could not embed the query') }
  let queryEmbedMs = Date.now() - queryStartedAt

  let scanStartedAt = Date.now()
  let entries = sdkIndexEntries()
  // One native pass of dot products over every cached vector (napi_llama.cpp's LlamaScanCorpus).
  let scores: Float32Array = nativeScanCorpus(q, vectors!, dimension, entries.length)
  let out: ScoredSdk[] = []
  for (let i = 0; i < entries.length; i++) {
    let e = entries[i]
    if (only === null || only!(sdkKey(e))) { out.push(new ScoredSdk(e, scores[i])) }
  }
  out.sort((a: ScoredSdk, b: ScoredSdk) => b.score - a.score)
  hilog.info(DOMAIN, 'VERA', 'VERA-SDK-EMBED-TIMING queryEmbedMs=' + queryEmbedMs.toString() +
    ' scanMs=' + (Date.now() - scanStartedAt).toString())
  return out
}

/**
 * The top `limit` sdk candidates for `need` that `only` accepts and whose similarity is at least `minScore`, best
 * first: none when no function is near the need.
 */
export async function findSdkFunctionByEmbedding(need: string, limit: number,
    only: SdkTargetFilter | null = null, minScore: number = Number.NEGATIVE_INFINITY): Promise<SdkEntry[]> {
  return nearestSdk(await scoreSdk(need, only), limit, minScore)
}

/** Of `scored`, best first, the first `limit` whose similarity is at least `minScore`. Pure. */
export function nearestSdk(scored: ScoredSdk[], limit: number, minScore: number): SdkEntry[] {
  let out: SdkEntry[] = []
  for (let s of scored) {
    if (out.length >= limit || s.score < minScore) { break }
    out.push(s.entry)
  }
  return out
}
