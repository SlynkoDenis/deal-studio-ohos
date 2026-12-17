import { BytecodeFunction, BytecodeModule, deserializeVbc2 } from './VeraInterpreter'

const CLOCK_MODULE: string = 'std/time'

/**
 * A widget saved before the card refused ambient time may still read std/time in widget() or a helper it calls --
 * the old catalogue told the model to build ui.Timer from time.nowMillis(). The card cannot draw such a widget, and
 * nothing re-checks a saved version, so this finds them without running the program: follow the bytecode's
 * load-function edges from widget and look for a std/time external.
 */
function scanFunction(fn: BytecodeFunction, byName: Map<string, BytecodeFunction>, seen: Set<string>): boolean {
  if (seen.has(fn.name)) { return false }
  seen.add(fn.name)
  for (let instruction of fn.instructions) {
    if (instruction.op === 'load-external' && instruction.module === CLOCK_MODULE) { return true }
    if (instruction.op === 'load-function') {
      let next = byName.get(instruction.name)
      if (next !== undefined && scanFunction(next, byName, seen)) { return true }
    }
  }
  return false
}

export function widgetReadsClock(vbc2: string): boolean {
  if (vbc2.length === 0) { return false }
  let module: BytecodeModule
  try { module = deserializeVbc2(vbc2) } catch (_error) { return false }
  let byName: Map<string, BytecodeFunction> = new Map<string, BytecodeFunction>()
  for (let fn of module.functions) { byName.set(fn.name, fn) }
  let widget = byName.get('widget')
  if (widget === undefined) { return false }
  return scanFunction(widget, byName, new Set<string>())
}
