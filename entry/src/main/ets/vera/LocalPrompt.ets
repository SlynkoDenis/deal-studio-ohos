/**
 * The system prompt the on-device model was trained with, from the one the app sends the cloud. vera-tuning's
 * tools/export.js cut the language (the skill with the UI catalogue, what the agent host is given as `language`) out of
 * the hole writers' system prompts before training, and says the phone must send the local model exactly that:
 *   - a section, a section's edits, the whole screen: what follows the language (the section contract and its rules);
 *   - a program edit or repair asked with the language alone: 'You change a VERA-L program as the person asks.';
 *   - the whole program written again (program-rewrite): 'You write a VERA-L program again, changed as the person asks.';
 *   - a widget: the card's part alone, what languageWith (AgentSurface.ets) puts where the UI catalogue was.
 * Every other request (catalogue holes, chat, Vera.Ask, Vera.Live, the plan) never carried the language and is sent as it
 * is. Pure: tools/vera-harness/local-model-check.js holds it to the rules above.
 */

export const EDIT_SYSTEM: string = 'You change a VERA-L program as the person asks.'
export const REWRITE_SYSTEM: string = 'You write a VERA-L program again, changed as the person asks.'
const WIDGET_START: string = 'UI constructors (all return ui.View):'
const WIDGET_END: string = 'Clock -- time.'
// A rewrite's request says so; its repair reads like any program repair, and was trained as one 170 times to 9 (data v1).
const REWRITE_MARKS: string[] = ['Write the whole program again']

let languages: string[] = []

/** The language an agent host was given (AgentAppHost), remembered so its requests can be cut. */
export function noteLocalLanguage(language: string): void {
  if (language.length === 0 || languages.indexOf(language) >= 0) { return }
  languages.push(language)
  if (languages.length > 4) { languages.shift() }
}

function contentOf(m: Record<string, Object>): string {
  let c = m['content']
  return typeof c === 'string' ? c as string : ''
}

/** The card's part of a widget writer's system prompt, or null when it is not the language built around one. */
function widgetPart(system: string, language: string): string | null {
  let start = language.indexOf(WIDGET_START)
  let end = language.indexOf(WIDGET_END)
  if (start < 0 || end <= start) { return null }
  let head = language.substring(0, start)
  let tail = language.substring(end)
  if (!system.startsWith(head) || !system.endsWith(tail) || system.length <= head.length + tail.length) { return null }
  return system.substring(head.length, system.length - tail.length).trim()
}

/** The system prompt for `system` and the request `user`, cut as the training data was; `system` itself when it carries no language. */
export function localSystem(system: string, user: string, known: string[] = languages): string {
  for (let language of known) {
    if (system.startsWith(language)) {
      let rest = system.substring(language.length).trimStart()
      if (rest.length > 0) { return rest }
      for (let mark of REWRITE_MARKS) {
        if (user.indexOf(mark) >= 0) { return REWRITE_SYSTEM }
      }
      return EDIT_SYSTEM
    }
    let widget = widgetPart(system, language)
    if (widget !== null) { return widget }
  }
  return system
}

/** `messages` with the system message cut by localSystem; the same array when nothing changes. */
export function localMessages(messages: Record<string, Object>[], known: string[] = languages): Record<string, Object>[] {
  if (messages.length === 0 || contentOf(messages[0]) === '' || messages[0]['role'] !== 'system') { return messages }
  let user = ''
  for (let m of messages) {
    if (m['role'] === 'user') { user = contentOf(m) }
  }
  let system = contentOf(messages[0])
  let cut = localSystem(system, user, known)
  if (cut === system) { return messages }
  let first: Record<string, Object> = {}
  for (let key of Object.keys(messages[0])) { first[key] = messages[0][key] }
  first['content'] = cut
  let out: Record<string, Object>[] = [first]
  for (let i = 1; i < messages.length; i++) { out.push(messages[i]) }
  return out
}

/** Whether a request starts something, changes it or mends it, and what it quotes as having gone wrong (LocalRequest.selectLocalAdapter). */
export class RequestKind {
  /** 'first', 'refine' (a change asked of what exists) or 'repair' (a failure quoted back) */
  turn: string = 'first'
  /** The failure the request quotes: compiler diagnostics, a check that did not pass; '' when none. */
  problem: string = ''
}

/** [opening, closing] of the failure each writer's repair request quotes; '' closes at the end of the request. */
const PROBLEMS: string[][] = [
  ['\nIt failed:\n', '\n\nMend your section'],
  ['failed validation:\n', '\n\nRepair the failed source'],
  ['\nCompiler errors: ', '\n'],
  ['\nIt does not work: ', '\nWrite the widget again'],
  ['The last answer could not be used: ', ' Answer with the JSON object only'],
]

function between(text: string, open: string, close: string): string {
  let at = text.indexOf(open)
  if (at < 0) { return '' }
  let start = at + open.length
  let end = close.length > 0 ? text.indexOf(close, start) : -1
  return (end < 0 ? text.substring(start) : text.substring(start, end)).trim()
}

/** What `system` (as cut for the model) and the last user message say the request is. */
export function describeRequest(system: string, user: string): RequestKind {
  let out = new RequestKind()
  for (let p of PROBLEMS) {
    let found = between(user, p[0], p[1])
    if (found.length > 0) { out.problem = found; break }
  }
  if (out.problem.length > 0) {
    out.turn = 'repair'
  } else if (user.indexOf('The change asked for now') >= 0 || user.indexOf('\nThe change: ') >= 0 ||
      user.indexOf('Write the whole program again') >= 0 || user.indexOf('The section as it is now.') >= 0) {
    out.turn = 'refine'
  }
  return out
}
