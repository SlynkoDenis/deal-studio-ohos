import { OperationCancellation, throwIfCancelled } from '../OperationCancellation'
import { noteService, SERVICE_SEARCH } from '../ServiceHealth'
import { settings } from '../SettingsStore'
import { sdkCallExample } from '../SdkCallShape'
import { noteTool } from '../ToolLog'
import { searchReady, SearchStatusListener, SEARCH_INTENTS, SEARCH_SDK, TOOL_WAIT_MS } from '../VeraCapabilities'
import { findIntentFunctionByEmbedding } from '../VeraIntentEmbeddingCache'
import { IntentEntry } from '../VeraIntentIndex'
import { registryFailure } from '../VeraIntentRegistry'
import { isSdkTargetImplemented } from '../VeraSdkBackend'
import { sdkContract } from '../VeraSdkContracts'
import { findSdkFunctionByEmbedding } from '../VeraSdkEmbeddingCache'
import { SdkEntry } from '../VeraSdkIndex'
import { trace } from '../VeraTiming'

export const SDK_TOOL_NAME = 'find_sdk_function'
// 16, not 8: on the gold set the right function sat at rank 9-16 often enough that
// recall went from 0.62 at 8 to 0.76 at 16, for a few hundred more tokens a call.
// Only targets with a runtime adapter are returned (isSdkTargetImplemented), out
// of the whole index: a stub compiles and runs, then fails on every call.
const SDK_SEARCH_LIMIT = 16
export const INTENT_TOOL_NAME = 'find_intent_function'
// 16, as the agent's lookups gave before (8 by embedding, then up to 8 more by keyword): the embeddings alone, as deep.
const INTENT_SEARCH_LIMIT = 16
// 8 of each for the on-device model: its context is small, and a chat that looks up two or three times would not fit
// 16 + 16 answers. The least similarity is the same, so its list is the cloud's, cut shorter.
const LOCAL_SEARCH_LIMIT = 8
/**
 * The similarity (cosine, embeddinggemma) a candidate needs to be shown at all, intents and SDK alike: below it nothing
 * the phone has is near the need, and the answer is empty. Without it every need got its 16 nearest, a quiz as much as a
 * torch. Measured on the host (host-lookup.js) over 300 needs of data/v2 sections whose answers called nothing and 149
 * whose right function is known (intent-coverage.md's prompts, the functions data/v2's answers called): needs given
 * anything 300 -> 173, candidates shown per such need 32 -> 3.8; known functions still shown 141 -> 124, most of those
 * lost extras the teacher added (a vibration in a quiz), two real (a notification at 0.632, a tone player at 0.630).
 * Of the 86 distinct calls data/v2's new sections made, 65 are still found (80 at 0.60, but needs with nothing to call
 * would then get 20 candidates each, not 3.8): the scores of the right and the unrelated overlap, and no one cut parts them.
 * Measure it again with tools/vera-harness/search-threshold-run.js when the embedding model, the catalogue or the registry changes.
 */
export const SEARCH_MIN_SCORE: number = 0.64
/**
 * The floor for a second look, when the first found nothing for a need the plan says the phone does, or for a change to a
 * section or a program (AgentAppHost.ets, AgentSectionEdit.ets, AgentSurfaceEdit.ets).
 * The same measurement is what sets it: at 0.60 the two working capabilities the cutoff dropped come back (a notification
 * at 0.632, a tone player at 0.630) and 80 of the 86 calls are found, at the price of ~20 candidates for a need with
 * nothing to call -- a price only a need with nothing found pays here, and the writer calls nothing it was not shown.
 * The section writer, unlike a chat, sees one lookup per need and never asks again, so a miss here is the whole answer.
 */
export const SEARCH_MIN_SCORE_AGAIN: number = 0.60

/** One find_sdk_function result as the model sees it, with an adapter's own contract where it has one. */
function sdkResultItem(e: SdkEntry): Record<string, Object> {
  let item: Record<string, Object> = {}
  let target = e.kit + '.' + e.module + '.' + e.name
  item['target'] = target
  item['params'] = e.params
  item['returnType'] = e.returnType
  item['description'] = e.summary.length > 0 ? e.summary : e.description
  let contract = sdkContract(target)
  if (contract !== undefined) {
    item['params'] = contract.params
    item['returnType'] = contract.returnType
    item['description'] = contract.description
    item['implemented'] = true
  }
  item['call'] = contract !== undefined && contract.call.length > 0 ? contract.call :
    sdkCallExample(target, item['params'] as string)
  return item
}

/** find_sdk_function's answer, in the shape handed back as the tool result. */
function sdkResultsJson(entries: SdkEntry[]): string {
  let body: Record<string, Object> = {}
  let items: Record<string, Object>[] = []
  for (let e of entries) { items.push(sdkResultItem(e)) }
  body['results'] = items
  return JSON.stringify(body)
}

/** find_intent_function's answer, in the shape handed back as the tool result: intents only. */
function intentResultsJson(entries: IntentEntry[]): string {
  let body: Record<string, Object> = {}
  let items: Record<string, Object>[] = []
  for (let e of entries) {
    let item: Record<string, Object> = {}
    item['kind'] = e.kind
    item['description'] = e.description
    item['call'] = e.callHint
    items.push(item)
  }
  body['results'] = items
  return JSON.stringify(body)
}

/** The trace event for one tool call: what was asked and exactly what went back to the model. */
export function traceTool(src: string, round: number, name: string, need: string, startedAt: number, result: string): void {
  let f: Record<string, Object> = {}
  f['src'] = src
  f['round'] = round
  f['name'] = name
  f['need'] = need
  f['ms'] = Date.now() - startedAt
  f['result'] = result
  trace('tool', f)
}

/**
 * One search of the phone's functions, as the tool result the model reads: find_intent_function answers intents, and
 * find_sdk_function SDK functions with a runtime adapter, each by embeddings alone. Waits until the search is ready (the
 * first start downloads its model); `onWait` hears what it waits for. Throws only cancellationError(): a search that
 * cannot answer says why in its result (searchUnavailable, or `unavailable` when the caller words it itself), and the
 * Metrics tab shows it as failed, with the reason.
 */
export async function discoveryToolResult(name: string, need: string, round: number = 0,
    cancellation?: OperationCancellation, onWait?: SearchStatusListener, unavailable?: string,
    minScore: number = SEARCH_MIN_SCORE, useLocal: boolean = settings.useLocalModel()): Promise<string> {
  throwIfCancelled(cancellation)
  if (name !== INTENT_TOOL_NAME && name !== SDK_TOOL_NAME) {
    noteTool(name, need, 0, false, 'unknown tool')
    return 'Unknown discovery tool.'
  }
  let waitStartedAt = Date.now()
  try {
    await searchReady(onWait, cancellation, name === INTENT_TOOL_NAME ? SEARCH_INTENTS : SEARCH_SDK, TOOL_WAIT_MS)
  } catch (e) {
    throwIfCancelled(cancellation)
    return searchUnavailable(name, need, Date.now() - waitStartedAt, round, (e as Error).message, unavailable)
  }
  if (name === INTENT_TOOL_NAME && registryFailure().length > 0) {
    // The SDK is searched without the registry; intents are not, and could not be called either.
    return searchUnavailable(name, need, Date.now() - waitStartedAt, round,
      'the phone\'s intents could not be read: ' + registryFailure(), unavailable)
  }
  let waitMs = Date.now() - waitStartedAt
  let startedAt = Date.now()
  let top = ''
  let found = 0
  let text = ''
  try {
    if (name === INTENT_TOOL_NAME) {
      let results = await findIntentFunctionByEmbedding(need, useLocal ? LOCAL_SEARCH_LIMIT : INTENT_SEARCH_LIMIT,
        minScore)
      found = results.length
      top = results.length > 0 ? results[0].kind + ':' + results[0].name : ''
      text = intentResultsJson(results)
    } else {
      let results = await findSdkFunctionByEmbedding(need, useLocal ? LOCAL_SEARCH_LIMIT : SDK_SEARCH_LIMIT,
        isSdkTargetImplemented, minScore)
      found = results.length
      top = results.length > 0 ? results[0].kit + '.' + results[0].module + '.' + results[0].name : ''
      text = sdkResultsJson(results)
    }
  } catch (e) {
    throwIfCancelled(cancellation)  // a search that fails after the caller gave up is the caller's cancellation
    return searchUnavailable(name, need, Date.now() - waitStartedAt, round, (e as Error).message, unavailable)
  }
  throwIfCancelled(cancellation)
  noteService(SERVICE_SEARCH, true)
  let ms = Date.now() - startedAt
  console.info('VERA-DISCOVERY tool=' + name + ' round=' + round.toString() + ' need="' + need + '" found=' +
    found.toString() + ' top=' + top + ' min=' + minScore.toString() + ' ms=' + ms.toString() + ' waitMs=' + waitMs.toString())
  noteTool(name, need, ms, true, 'found ' + found.toString() + (waitMs > 1000 ? ' (waited ' + waitMs.toString() + ' ms for the search to be ready)' : ''))
  return text
}

/**
 * The result of a search that cannot answer (the model did not download or load, an index was not read, the query
 * could not be embedded): the model is told why and goes on, and the Metrics tab shows the call and the service as
 * failed, with the reason.
 */
function searchUnavailable(name: string, need: string, ms: number, round: number, reason: string,
    unavailable?: string): string {
  console.warn('VERA-DISCOVERY tool=' + name + ' round=' + round.toString() + ' need="' + need + '" unavailable: ' + reason)
  noteTool(name, need, ms, false, 'unavailable: ' + reason)
  noteService(SERVICE_SEARCH, false, reason)
  if (unavailable !== undefined) { return unavailable }
  let body: Record<string, Object> = {}
  body['error'] = 'The phone\'s functions cannot be searched right now (' + reason + '). Nothing was found, which does ' +
    'not mean the phone cannot do it. Do not invent a target.'
  return JSON.stringify(body)
}
