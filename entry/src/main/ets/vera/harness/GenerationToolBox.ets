import { InferenceToolCall } from '../codewriter/inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../OperationCancellation'
import { noteTool } from '../ToolLog'
import { SearchStatusListener } from '../VeraCapabilities'
import { describeComponents, optionalComponents } from '../VeraUiCatalog'
import { findUiComponentsByEmbedding } from '../VeraUiIndex'
import { searchToolSchema, webSearch, SEARCH_TOOL_NAME, SEARCH_CHARS } from '../VeraWebSearch'
import { discoveryToolResult, traceTool, INTENT_TOOL_NAME, SDK_TOOL_NAME, SEARCH_MIN_SCORE } from './GenerationTools'

const UI_TOOL_NAME = 'find_ui_component'
const UI_SEARCH_LIMIT = 3

function needTool(name: string, description: string, needDescription: string): Record<string, Object> {
  let need: Record<string, Object> = { 'type': 'string', 'description': needDescription }
  let properties: Record<string, Object> = { 'need': need }
  let parameters: Record<string, Object> = { 'type': 'object', 'properties': properties, 'required': ['need'] }
  let fn: Record<string, Object> = { 'name': name, 'description': description, 'parameters': parameters }
  return { 'type': 'function', 'function': fn }
}

/** Shared tool declarations and execution; callers own the transcript and call budgets. */
export class GenerationToolBox {
  private readonly useLocal: boolean
  private readonly uiSelected: string[]

  constructor(useLocal: boolean, uiSelected: string[] = []) {
    this.useLocal = useLocal
    this.uiSelected = uiSelected.slice()
  }

  declarations(discovery: boolean, search: boolean): Record<string, Object>[] {
    let tools: Record<string, Object>[] = []
    if (discovery) {
      tools.push(needTool(SDK_TOOL_NAME,
        "Find SDK functions by the required capability. Returns targets, parameter signatures, return types, and descriptions. Use only discovered targets and parameter names. Supply user data where the signature allows it. Use documented enum values. Match behavior, not only names. Every result has a runtime adapter on this device; if none fits, the capability is not available, so say so instead of guessing. An empty list means nothing on this device is near what was asked: ask once more in other words, then say so. Show the actual result text, errors included.",
        'Plain-language description of the platform capability needed, e.g. "read the free internal storage space".'))
      tools.push(needTool(INTENT_TOOL_NAME,
        "Find actions in other apps as sdk.call candidates. Catalog results have specification or device evidence. Raw results come from an unverified device registry. Prefer a suitable catalog result. Copy discovered targets, parameter names, modes, and enum values exactly. Adapt data values to the request where the signature permits. Acceptance does not prove the device completed the action. Show returned results and refusals. Returns intents only; the phone's own platform functions are found by find_sdk_function. If no result here does the action itself (one that only opens an app is not it), or the list is empty (nothing on this device is near what was asked), call find_sdk_function before settling for a different action.",
        'Plain-language description of what another app needs to do, e.g. "start navigation to a place" or "send a text message".'))
    }
    if (this.uiSelected.length > 0) {
      tools.push(needTool(UI_TOOL_NAME,
        'Find a std/ui component by what the UI must show or do. Returns its signature and use. Search before using a constructor absent from the supplied catalogue. Use only constructors and arguments described by the catalogue or this tool.',
        'Plain-language description of the screen element needed, e.g. "a vertical timeline of events" or "a stopwatch that ticks".'))
    }
    return search ? tools.concat(searchToolSchema()) : tools
  }

  async execute(call: InferenceToolCall, round: number, cancellation?: OperationCancellation,
      onTool?: (needOrQuery: string) => void, onWait?: SearchStatusListener, traceSource: string = 'gen',
      unavailable?: string): Promise<string> {
    throwIfCancelled(cancellation)
    let need = ''
    let query = ''
    try {
      let args = JSON.parse(call.arguments) as Record<string, Object>
      let n = args['need']
      if (typeof n === 'string') { need = n as string }
      let q = args['query']
      if (typeof q === 'string') { query = q as string }
    } catch (_e) {
      // Malformed arguments still get a tool result, using an empty need or query.
    }
    let chatSearch = traceSource === 'chat' && call.name === SEARCH_TOOL_NAME
    if (chatSearch) { query = query.trim() }
    if (onTool !== undefined) { onTool(chatSearch ? query : need) }
    throwIfCancelled(cancellation)
    let callStartedAt = Date.now()
    let result: string
    if (call.name === INTENT_TOOL_NAME || call.name === SDK_TOOL_NAME) {
      result = await discoveryToolResult(call.name, need, round, cancellation, onWait, unavailable,
        SEARCH_MIN_SCORE, this.useLocal)
    } else if (call.name === SEARCH_TOOL_NAME) {
      if (!chatSearch) {
        console.info('VERA-SEARCH-TOOL round=' + round.toString() + ' query="' + query + '"')
      }
      result = await webSearch(query, SEARCH_CHARS, cancellation)
    } else if (call.name === UI_TOOL_NAME) {
      result = await this.uiResult(need, round, callStartedAt, cancellation)
    } else {
      return 'Unknown discovery tool.'
    }
    throwIfCancelled(cancellation)
    traceTool(traceSource, round, call.name, call.name === SEARCH_TOOL_NAME ? query : need, callStartedAt, result)
    return result
  }

  private async uiResult(need: string, round: number, startedAt: number, cancellation?: OperationCancellation): Promise<string> {
    let names: string[] = []
    let note = 'No further component matched. Use what the list already offers.'
    if (this.uiSelected.length === 0) {
      note = 'Every component is already described in the system prompt.'
    } else {
      let shown = new Set<string>(this.uiSelected)
      let found = await findUiComponentsByEmbedding(need, UI_SEARCH_LIMIT, shown)
      throwIfCancelled(cancellation)
      if (found !== null) {
        names = found
      } else {
        // If the index is not ready, show every remaining component.
        for (let c of optionalComponents()) { if (!shown.has(c.name)) { names.push(c.name) } }
      }
    }
    console.info('VERA-UI-TOOL round=' + round.toString() + ' need="' + need + '" found=[' + names.join(', ') + ']')
    let body: Record<string, Object> = {}
    if (names.length === 0) {
      body['results'] = []
      body['note'] = note
    } else {
      body['results'] = describeComponents(names)
    }
    let result = JSON.stringify(body)
    noteTool(UI_TOOL_NAME, need, Date.now() - startedAt, true,
      'found ' + names.length.toString() + (names.length > 0 ? ': ' + names.join(', ') : ''))
    return result
  }
}
