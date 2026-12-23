import { describeCatalogForPrompt } from '../../VeraUiCatalog'

/**
 * The generation prompt with its catalogue cut to `kinds` and its advice on composing screens of sections replaced by
 * `guide`: for a program, or a part of one, that may use only those components.
 */
export function languageWith(language: string, kinds: string[], guide: string): string {
  let catalogue = describeCatalogForPrompt(new Set<string>(kinds))
  let start = language.indexOf('{{UI_CATALOG}}')
  if (start < 0) { start = language.indexOf('UI constructors (all return ui.View):') }
  let end = language.indexOf('Clock -- time.')
  if (start < 0 || end <= start) { return language + '\n\n' + catalogue + '\n\n' + guide }
  return language.substring(0, start) + catalogue + '\n\n' + guide + '\n\n' + language.substring(end)
}
