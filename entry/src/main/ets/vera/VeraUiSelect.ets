/**
 * Which std/ui components the system prompt describes for a request: the whole
 * request is one query against VeraUiIndex and the K best are kept, then what
 * the previous program already uses and the closure
 * VeraUiCatalog.selectUiComponents applies. Anything that goes wrong -- no
 * embedding model, no index -- answers null: the whole catalogue.
 */

import { findUiComponentsByEmbedding } from './VeraUiIndex'
import { selectUiComponents, componentsUsedIn } from './VeraUiCatalog'

const PROMPT_TOP_K = 5

export async function selectUiForPrompt(userPrompt: string, previousSource: string): Promise<Set<string> | null> {
  let found = await findUiComponentsByEmbedding(userPrompt, PROMPT_TOP_K)
  if (found === null) { return null }
  let picked: string[] = found.slice()
  for (let name of componentsUsedIn(previousSource)) { picked.push(name) }
  return selectUiComponents(picked)
}
