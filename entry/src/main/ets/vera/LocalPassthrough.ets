/**
 * A program as the on-device model edits it: a handler's returned state names only the fields it sets, and
 * `__PASSTHROUGH__` just before its closing brace stands for every other field of the state, as in a section's code
 * (AgentCustom.ets). In data v2 a third of what a program edit's answer said was `field: state.field`, and one new field meant
 * writing every handler again; written this way a new field is the class, init() and the handlers that set it.
 *
 * The program itself is never stored this way: it is collapsed when it is shown to the model and filled out before it is
 * compiled, run or kept, by the same fillPassthrough the sections are composed with. Filling adds no lines, so a
 * diagnostic's line is the same line of what the model is shown. Only in the trained local program pipelines.
 */

import { fillPassthrough, PASSTHROUGH } from './VeraSectionCompose'

/** The rule in place of the cloud's, which asks for every object literal to be written out. */
export const PASSTHROUGH_RULE: string = 'A new field of AppState is added to the class and to init(). A handler returns only ' +
  'the fields it changes, followed by __PASSTHROUGH__ just before the closing brace, which stands for every other field of ' +
  'the state kept as it is: return {count: state.count + 1__PASSTHROUGH__}; as the program\'s own handlers do.'

/** The fields of AppState, in the order of the class; empty when there is no such class. */
export function stateFields(source: string): string[] {
  let found = source.match(new RegExp('\\bclass\\s+AppState\\s*\\{([^}]*)\\}'))
  if (found === null) { return [] }
  let out: string[] = []
  for (let part of found[1].split(/[;\n]/)) {
    let field = part.trim().match(new RegExp('^([A-Za-z_][A-Za-z0-9_]*)\\s*:'))
    if (field !== null) { out.push(field[1]) }
  }
  return out
}

/** The entries of the object literal written in `inner` (between its braces), or null when it is not one: name, text and whether it is a copy. */
class Entry {
  name: string = ''
  text: string = ''
}

function entriesOf(inner: string): Entry[] | null {
  let parts: string[] = []
  let depth = 0
  let start = 0
  let i = 0
  while (i < inner.length) {
    let c = inner.charAt(i)
    if (c === '"') {
      i++
      while (i < inner.length && inner.charAt(i) !== '"') { i += inner.charAt(i) === '\\' ? 2 : 1 }
    } else if (c === '{' || c === '(' || c === '[') { depth++ }
    else if (c === '}' || c === ')' || c === ']') { depth-- }
    else if (c === ';' && depth === 0) { return null }
    else if (c === ',' && depth === 0) { parts.push(inner.substring(start, i)); start = i + 1 }
    i++
  }
  parts.push(inner.substring(start))
  let out: Entry[] = []
  for (let part of parts) {
    let named = part.match(new RegExp('^\\s*([A-Za-z_][A-Za-z0-9_]*)\\s*:([\\s\\S]*)$'))
    if (named === null) { return null }
    let e = new Entry()
    e.name = named[1]
    e.text = named[2].trim()
    out.push(e)
  }
  return out
}

/**
 * `source` with each state literal that copies fields of `state` written with the token: a literal that sets every field
 * of AppState, once each, at least one of them as `field: state.field`. A multi-line literal keeps its lines' number
 * by staying as it is. Anything else is left alone.
 */
export function collapseState(source: string): string {
  let fields = stateFields(source)
  if (fields.length < 2 || source.indexOf(PASSTHROUGH) >= 0) { return source }
  let opens: number[] = []
  // What each literal becomes, innermost first, by where it starts and ends.
  let starts: number[] = []
  let ends: number[] = []
  let becomes: string[] = []
  let i = 0
  while (i < source.length) {
    let c = source.charAt(i)
    if (c === '"') {
      i++
      while (i < source.length && source.charAt(i) !== '"') { i += source.charAt(i) === '\\' ? 2 : 1 }
    } else if (c === '/' && source.charAt(i + 1) === '/') {
      while (i < source.length && source.charAt(i) !== '\n') { i++ }
      continue
    } else if (c === '{') {
      opens.push(i)
    } else if (c === '}' && opens.length > 0) {
      let open = opens.pop()!
      let inner = source.substring(open + 1, i)
      if (inner.indexOf('\n') < 0) {
        let entries = entriesOf(inner)
        if (entries !== null && entries.length === fields.length && fields.every((f: string): boolean =>
            entries!.filter((e: Entry): boolean => e.name === f).length === 1)) {
          let set: string[] = []
          for (let e of entries) {
            if (e.text !== 'state.' + e.name) { set.push(e.name + ': ' + e.text) }
          }
          if (set.length < entries.length) {
            starts.push(open)
            ends.push(i + 1)
            becomes.push('{' + set.join(', ') + PASSTHROUGH + '}')
          }
        }
      }
    }
    i++
  }
  let out = ''
  let at = 0
  for (let k = 0; k < starts.length; k++) {
    if (starts[k] < at) { continue }
    out += source.substring(at, starts[k]) + becomes[k]
    at = ends[k]
  }
  return out + source.substring(at)
}

/** What the model wrote, whole again. A program without the token is itself. */
export function fillState(shown: string): string {
  return shown.indexOf(PASSTHROUGH) < 0 ? shown : fillPassthrough(shown, stateFields(shown))
}
