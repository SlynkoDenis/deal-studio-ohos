/**
 * The vectors of VeraCeliaIntentIndex's corpus (tools/build-celia-intent-index.py's ~680 entries), for
 * find_intent_function's celia tier. Celia's tool catalogue is the same on every device, so, like the SDK surface
 * (VeraSdkEmbeddingCache.ets, whose header format this shares), it is embedded whole and offline by
 * tools/build-celia-intent-embeddings.py and bundled as celia-intent-embeddings.bin, the only source. Which of its
 * entries this device has is decided after scoring (VeraIntentIndex.celiaEntryIfInstalled).
 */

import { hilog } from '@kit.PerformanceAnalysisKit'
import { resourceManager } from '@kit.LocalizationKit'
import { CeliaIntentEntry, celiaIntentIndexEntries } from './VeraCeliaIntentIndex'
import { MODEL_FILE } from './VeraEmbeddings'
import { nativeScanCorpus } from './LlamaEngine'

const DOMAIN = 0x0000
/** 'VCI1' as an int32 -- just a tag to reject a file that isn't this cache. */
const MAGIC = 0x56434931
const FORMAT_VERSION = 1
const HEADER_INTS = 6 // magic, version, count, dimension, source hash, model hash
const BUNDLED_RAWFILE = 'celia-intent-embeddings.bin'

function celiaKey(e: CeliaIntentEntry): string { return e.bundle + '/' + e.intentName }

function fnv1a(s: string, seed: number): number {
  let h = seed
  for (let i = 0; i < s.length; i++) {
    h = h ^ s.charCodeAt(i)
    h = Math.imul(h, 0x01000193)
  }
  return h >>> 0
}

function sourceHash(entries: CeliaIntentEntry[]): number {
  let h = 0x811c9dc5
  for (let e of entries) { h = fnv1a(celiaKey(e), h) }
  return h >>> 0
}

function modelHash(): number {
  return fnv1a(MODEL_FILE, 0x811c9dc5)
}

let vectors: Float32Array | null = null
let dimension = 0

/** Reads the bundled vectors once the celia index is loaded; see VeraSdkEmbeddingCache.loadSdkEmbeddings for the header. */
export async function loadCeliaIntentEmbeddings(mgr: resourceManager.ResourceManager): Promise<void> {
  let entries = celiaIntentIndexEntries()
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
    throw new Error(BUNDLED_RAWFILE + ' does not match celia-intent-index.json or the embedding model: rebuild it with ' +
      'tools/build-celia-intent-embeddings.py')
  }
  vectors = new Float32Array(data.slice(HEADER_INTS * 4, HEADER_INTS * 4 + count * dim * 4).buffer)
  dimension = dim
  hilog.info(DOMAIN, 'VERA', 'VERA-CELIA-EMBED ' + count.toString() + ' vectors, dim=' + dim.toString())
}

/** One celia entry and its raw cosine score against an already-embedded query. */
export class CeliaScored {
  entry: CeliaIntentEntry = new CeliaIntentEntry()
  score: number = 0
}

/** The whole celia corpus scored against a query vector VeraIntentEmbeddingCache.ets already computed, in corpus order. */
export function scoreCeliaCorpus(q: number[]): CeliaScored[] {
  let entries = celiaIntentIndexEntries()
  let scores: Float32Array = nativeScanCorpus(q, vectors!, dimension, entries.length)
  let out: CeliaScored[] = []
  for (let i = 0; i < entries.length; i++) {
    let s = new CeliaScored()
    s.entry = entries[i]
    s.score = scores[i]
    out.push(s)
  }
  return out
}
