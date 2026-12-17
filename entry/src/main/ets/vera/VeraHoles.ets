/**
 * Holes: the model writes the body of a few small functions inside blocks the composer has already
 * chosen and bound (HoleSpec in VeraTemplates.ets), and the compiler is the only validator.
 *
 * Providers receive structured tasks and return body maps. Their prompt and wire formats are private. composeProgram
 * splices each body between two `//@hole <key><slot> begin|end` marker lines. When the program does
 * not compile, the diagnostics are mapped back through those markers to {hole, message} and sent to
 * the model for a repair, at most twice. A hole that still fails -- or an error that is not in any
 * hole, which is the block's own fault -- falls back to the hole's default body, which always
 * compiles, so a hole can cost the customisation but never the screen.
 */

import { OperationCancellation, throwIfCancelled } from './OperationCancellation'
import { fragments, FragmentSpec, HoleSpec } from './VeraTemplates'
import { markedHole } from './VeraSectionCompose'
import { compileVeraSource, CompileError, Diagnostic } from './VeraCompiler'

import { HoleTask, HoleRequest, HoleFeedback, CodeRequestHandler, FunctionBodiesRequest,
  FunctionBodiesRepairRequest } from './codewriter/routing/CodeRequestRouter'
/** Composes the whole program for the given hole bodies (key -> body); a key without a body keeps its default. */
export type HoleBuild = (bodies: Map<string, string>) => string

const MAX_BODY_CHARS: number = 600
const MAX_REPAIRS: number = 2

export class HoleInstance {
  /** "rowMatches2": the spec's key plus the slot's 1-based number. */
  key: string
  spec: HoleSpec
  /** The slot's 1-based number as text, the one "IDX" resolves to. */
  instance: string
  constructor(key: string, spec: HoleSpec, instance: string) {
    this.key = key
    this.spec = spec
    this.instance = instance
  }
}

export class HoleSpan {
  key: string
  /** First and last line of the body, 1-based, inclusive. */
  first: number
  last: number
  constructor(key: string, first: number, last: number) {
    this.key = key
    this.first = first
    this.last = last
  }
}

export class HoleError {
  hole: string
  message: string
  constructor(hole: string, message: string) {
    this.hole = hole
    this.message = message
  }
}

export class MappedDiagnostics {
  inside: HoleError[] = []
  /** Diagnostics whose line is in no hole. */
  outside: number = 0
}

export class HoleFill {
  /** key -> body that compiled; absent keys use the default. */
  bodies: Map<string, string>
  note: string
  repairs: number
  constructor(bodies: Map<string, string>, note: string, repairs: number) {
    this.bodies = bodies
    this.note = note
    this.repairs = repairs
  }
}

function findSpec(specs: FragmentSpec[], kind: string): FragmentSpec | null {
  for (let spec of specs) { if (spec.kind === kind) { return spec } }
  return null
}

/** Every hole to ask the model about for the chosen kinds (those whose `when` kind is also chosen), one entry per slot instance. Slot position is the original one, 'none' slots skipped. */
export function holesOf(kinds: string[], instanceValues: Map<string, string>[] | null = null): HoleInstance[] {
  let specs = fragments()
  let out: HoleInstance[] = []
  for (let i = 0; i < kinds.length; i++) {
    let spec = findSpec(specs, kinds[i])
    if (spec === null) { continue }
    for (let hole of spec.holes) {
      if (hole.when.length > 0 && kinds.indexOf(hole.when) < 0) { continue }
      // A hole tied to a slot is asked only when that slot came out true. Callers that pass no values want every hole.
      if (hole.slot.length > 0 && instanceValues !== null) {
        let values = i < instanceValues.length ? instanceValues[i] : undefined
        if (values === undefined || values.get(hole.slot) !== 'true') { continue }
      }
      out.push(new HoleInstance(hole.key + (i + 1).toString(), hole, (i + 1).toString()))
    }
  }
  return out
}

/**
 * Per-slot token -> marked body for the bodies given, to be merged into the slot's instance values
 * before composeProgram. Slots and holes without a body are left out: composeProgram puts the default in.
 */
export function holeValues(kinds: string[], bodies: Map<string, string>): Map<string, string>[] {
  let out: Map<string, string>[] = []
  for (let i = 0; i < kinds.length; i++) { out.push(new Map<string, string>()) }
  for (let hole of holesOf(kinds)) {
    let body = bodies.get(hole.key)
    if (body === undefined) { continue }
    out[parseInt(hole.instance) - 1].set(hole.spec.token, markedHole(hole.spec.key, hole.instance, body))
  }
  return out
}


/** Per slot, hole key (without the slot number) -> body, from the answer's slot-numbered keys. For storing with a composition. */
export function holeBodiesBySlot(kinds: string[], bodies: Map<string, string>): Map<string, string>[] {
  let out: Map<string, string>[] = []
  for (let i = 0; i < kinds.length; i++) { out.push(new Map<string, string>()) }
  for (let hole of holesOf(kinds)) {
    let body = bodies.get(hole.key)
    if (body !== undefined) { out[parseInt(hole.instance) - 1].set(hole.spec.key, body) }
  }
  return out
}

/** Finds each hole's body lines in a composed program from its marker lines. */
export function holeSpans(source: string): HoleSpan[] {
  let lines = source.split('\n')
  let spans: HoleSpan[] = []
  let open: Map<string, number> = new Map<string, number>()
  for (let i = 0; i < lines.length; i++) {
    let t = lines[i].trim()
    if (!t.startsWith('//@hole ')) { continue }
    let parts = t.split(' ')
    if (parts.length < 3) { continue }
    if (parts[2] === 'begin') {
      open.set(parts[1], i + 2)
    } else if (parts[2] === 'end') {
      let first = open.get(parts[1])
      if (first !== undefined) { spans.push(new HoleSpan(parts[1], first, i)) }
    }
  }
  return spans
}

export function mapDiagnostics(spans: HoleSpan[], diagnostics: Diagnostic[]): MappedDiagnostics {
  let mapped = new MappedDiagnostics()
  for (let d of diagnostics) {
    let line = d.span.start.line
    let found = ''
    for (let span of spans) { if (line >= span.first && line <= span.last) { found = span.key; break } }
    if (found.length > 0) { mapped.inside.push(new HoleError(found, d.message)) } else { mapped.outside++ }
  }
  return mapped
}

/** One model body as program text, or '' when it is not usable as a function body. */
export function cleanBody(raw: string): string {
  let text = raw.trim()
  if (text.startsWith('```')) {
    let firstNewline = text.indexOf('\n')
    text = firstNewline >= 0 ? text.substring(firstNewline + 1) : ''
    if (text.endsWith('```')) { text = text.substring(0, text.length - 3) }
    text = text.trim()
  }
  if (text.length === 0 || text.length > MAX_BODY_CHARS) { return '' }
  if (text.indexOf('//@hole') >= 0 || text.indexOf('function ') >= 0 || text.indexOf('import ') >= 0) { return '' }
  if (text.indexOf('return') < 0) { return '' }
  let lines = text.split('\n')
  let indented: string[] = []
  for (let line of lines) { indented.push('  ' + line.trim()) }
  return indented.join('\n')
}

/** Provider-independent body validation: accept requested keys only and copy provider-owned maps. */
export function acceptHoleBodies(raw: Map<string, string> | null, holes: HoleTask[]): Map<string, string> {
  let out: Map<string, string> = new Map<string, string>()
  if (raw === null) { return out }
  for (let hole of holes) {
    let value = raw.get(hole.key)
    if (typeof value !== 'string') { continue }
    let body = cleanBody(value)
    if (body.length > 0) { out.set(hole.key, body) }
  }
  return out
}

/** Fresh provider-facing values: no fallback body, template token or mutable template reference escapes. */
export function holeRequest(userPrompt: string, holes: HoleInstance[], sdkContext: string = '', attempt: number = 0,
    bodies: Map<string, string> = new Map<string, string>(), errors: HoleError[] = []): HoleRequest {
  let tasks: HoleTask[] = []
  let previous: Map<string, string> = new Map<string, string>()
  for (let hole of holes) {
    tasks.push(new HoleTask(hole.key, 'function ' + hole.spec.signature.replace(hole.spec.key, hole.key), hole.spec.purpose, hole.spec.usesSdk))
    let body = bodies.get(hole.key)
    if (body !== undefined) { previous.set(hole.key, body) }
  }
  return new HoleRequest(userPrompt, tasks, sdkContext, attempt, previous,
    errors.map((e: HoleError): HoleFeedback => new HoleFeedback(e.hole, e.message)))
}

/** Compiles `source`; [] when it compiles, the diagnostics when it does not, null for a failure that is not a compile error. */
function diagnosticsOf(source: string): Diagnostic[] | null {
  try {
    compileVeraSource(source)
    return []
  } catch (e) {
    if (e instanceof CompileError) { return (e as CompileError).diagnostics }
    return null
  }
}

function without(bodies: Map<string, string>, drop: string[]): Map<string, string> {
  let kept: Map<string, string> = new Map<string, string>()
  bodies.forEach((v: string, k: string) => { if (drop.indexOf(k) < 0) { kept.set(k, v) } })
  return kept
}

/**
 * Asks the model for the holes of the chosen kinds and settles them against the compiler. Never
 * throws: every failure ends as the default bodies with the reason in `note`.
 */
export async function fillHoles(userPrompt: string, kinds: string[], handleCodeRequest: CodeRequestHandler, build: HoleBuild,
    instanceValues: Map<string, string>[] | null = null, sdkContext: string = '',
    cancellation?: OperationCancellation): Promise<HoleFill> {
  throwIfCancelled(cancellation)
  let holes = holesOf(kinds, instanceValues).filter((h: HoleInstance): boolean => h.spec.byModel)
  let empty: Map<string, string> = new Map<string, string>()
  if (holes.length === 0) { return new HoleFill(empty, '', 0) }
  try {
    let first = new FunctionBodiesRequest(500, false)
    first.functionHoles = holeRequest(userPrompt, holes, sdkContext)
    throwIfCancelled(cancellation)
    let raw = (await handleCodeRequest(first)).holeBodies
    throwIfCancelled(cancellation)
    // Validate against fresh trusted metadata, not the provider-owned request after its callback.
    let bodies = acceptHoleBodies(raw, holeRequest(userPrompt, holes).holes)
    if (bodies.size === 0) {
      return new HoleFill(empty, 'holes=default(' + (raw === null ? 'no answer' : 'unusable answer') + ')', 0)
    }
    let repairs = 0
    while (true) {
      throwIfCancelled(cancellation)
      let diagnostics = diagnosticsOf(build(bodies))
      throwIfCancelled(cancellation)
      if (diagnostics !== null && diagnostics.length === 0) {
        return new HoleFill(bodies, 'holes=filled(' + bodies.size.toString() + ')' + (repairs > 0 ? ' repaired=' + repairs.toString() : ''), repairs)
      }
      if (diagnostics === null) { return new HoleFill(empty, 'holes=default(compiler failed)', repairs) }
      let mapped = mapDiagnostics(holeSpans(build(bodies)), diagnostics)
      if (mapped.inside.length === 0) {
        return new HoleFill(empty, 'holes=default(error outside the holes: ' + diagnostics[0].message + ')', repairs)
      }
      let failing: string[] = []
      for (let e of mapped.inside) { if (failing.indexOf(e.hole) < 0) { failing.push(e.hole) } }
      if (repairs >= MAX_REPAIRS) {
        let kept = without(bodies, failing)
        let again = diagnosticsOf(build(kept))
        if (again !== null && again.length === 0 && kept.size > 0) {
          return new HoleFill(kept, 'holes=partial(' + failing.join(',') + ' default)', repairs)
        }
        return new HoleFill(empty, 'holes=default(still failing after ' + repairs.toString() + ' repairs)', repairs)
      }
      let requested = holes.filter((h: HoleInstance): boolean => failing.indexOf(h.key) >= 0)
      let again = new FunctionBodiesRepairRequest(500, false)
      again.attempt = repairs + 1
      again.functionHoles = holeRequest(userPrompt, requested, sdkContext, again.attempt, bodies, mapped.inside)
      throwIfCancelled(cancellation)
      let reply = (await handleCodeRequest(again)).holeBodies
      throwIfCancelled(cancellation)
      let fixed = acceptHoleBodies(reply, holeRequest(userPrompt, requested).holes)
      // A failing hole the reply did not answer keeps failing and is dropped at the end; the others stay.
      fixed.forEach((v: string, k: string) => { bodies.set(k, v) })
      repairs++
    }
  } catch (e) {
    throwIfCancelled(cancellation)
    if ((e as Error).name === 'OperationCancelledError') { throw (e as Error) }
    return new HoleFill(empty, 'holes=default(' + (e as Error).message + ')', 0)
  }
}
