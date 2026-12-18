import { searchToolSchema } from '../../VeraWebSearch'
const SDK_TOOL_NAME = 'find_sdk_function'
const INTENT_TOOL_NAME = 'find_intent_function'
const UI_TOOL_NAME = 'find_ui_component'

function needParameter(description: string): Record<string, Object> {
  let need: Record<string, Object> = {}
  need['type'] = 'string'
  need['description'] = description
  let properties: Record<string, Object> = {}
  properties['need'] = need
  let parameters: Record<string, Object> = {}
  parameters['type'] = 'object'
  parameters['properties'] = properties
  parameters['required'] = ['need']
  return parameters
}

/** The tools DeepSeek is offered (web search only when a key is set), each describing itself well enough to be found without a system-prompt mention. */
export function toolSchemas(withUiTool: boolean, withSearchTool: boolean = false): Record<string, Object>[] {
  let sdkFn: Record<string, Object> = {}
  sdkFn['name'] = SDK_TOOL_NAME
  sdkFn['description'] = "Find SDK functions by the required capability. Returns targets, parameter signatures, return types, and descriptions. Use only discovered targets and parameter names. Supply user data where the signature allows it. Use documented enum values. Match behavior, not only names. Every result has a runtime adapter on this device; if none fits, the capability is not available, so say so instead of guessing. An empty list means nothing on this device is near what was asked: ask once more in other words, then say so. Show the actual result text, errors included."
  sdkFn['parameters'] = needParameter('Plain-language description of the platform capability needed, e.g. "read the free internal storage space".')
  let sdkTool: Record<string, Object> = {}
  sdkTool['type'] = 'function'
  sdkTool['function'] = sdkFn

  let intentFn: Record<string, Object> = {}
  intentFn['name'] = INTENT_TOOL_NAME
  intentFn['description'] = "Find actions in other apps as sdk.call candidates. Catalog results have specification or device evidence. Raw results come from an unverified device registry. Prefer a suitable catalog result. Copy discovered targets, parameter names, modes, and enum values exactly. Adapt data values to the request where the signature permits. Acceptance does not prove the device completed the action. Show returned results and refusals. Returns intents only; the phone's own platform functions are found by find_sdk_function. If no result here does the action itself (one that only opens an app is not it), or the list is empty (nothing on this device is near what was asked), call find_sdk_function before settling for a different action."
  intentFn['parameters'] = needParameter('Plain-language description of what another app needs to do, e.g. "start navigation to a place" or "send a text message".')
  let intentTool: Record<string, Object> = {}
  intentTool['type'] = 'function'
  intentTool['function'] = intentFn

  let uiFn: Record<string, Object> = {}
  uiFn['name'] = UI_TOOL_NAME
  uiFn['description'] = "Find a std/ui component by what the UI must show or do. Returns its signature and use. Search before using a constructor absent from the supplied catalogue. Use only constructors and arguments described by the catalogue or this tool."
  uiFn['parameters'] = needParameter('Plain-language description of the screen element needed, e.g. "a vertical timeline of events" or "a stopwatch that ticks".')
  let uiTool: Record<string, Object> = {}
  uiTool['type'] = 'function'
  uiTool['function'] = uiFn

  let tools: Record<string, Object>[] = withUiTool ? [sdkTool, intentTool, uiTool] : [sdkTool, intentTool]
  // The system prompt tells the model to call web_search first (SEARCH_NOTE_GEN) whenever a key is set, so the tool has to be
  // offered then; it was imported and handled in runToolCall but never put in this list.
  return withSearchTool ? tools.concat(searchToolSchema()) : tools
}
