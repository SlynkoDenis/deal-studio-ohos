/**
 * Which std/ui components the system prompt describes for a request: the whole
 * request is one query against VeraUiIndex and the K best are kept, then what
 * the previous program already uses and the closure
 * VeraUiCatalog.selectUiComponents applies. Anything that goes wrong -- no
 * embedding model, no index -- answers null: the whole catalogue.
 */

import { findUiComponentsByEmbedding } from './VeraUiIndex'
import { selectUiComponents, componentsUsedIn } from './VeraUiCatalog'

/**
 * Said in the skill only when the prompt describes part of the catalogue: with
 * everything described there is nothing to look up, and the tool only costs a
 * round trip that resends the whole prompt.
 */
export const UI_TOOL_NOTE: string = 'The list above is what this app is likely to need. Before writing a ui.*\nconstructor that is not in it, call find_ui_component with what it must show or\ndo; never write one you were not shown.\n'

const PROMPT_TOP_K = 5

export async function selectUiForPrompt(userPrompt: string, previousSource: string): Promise<Set<string> | null> {
  let found = await findUiComponentsByEmbedding(userPrompt, PROMPT_TOP_K)
  if (found === null) { return null }
  let picked: string[] = found.slice()
  for (let name of componentsUsedIn(previousSource)) { picked.push(name) }
  return selectUiComponents(picked)
}
