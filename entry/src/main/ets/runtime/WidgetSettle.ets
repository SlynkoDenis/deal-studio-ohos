import { RuntimeValue, VeraNumberValue } from '../vera/VeraInterpreter'
import { VeraUiNode, decodeVeraUi } from '../vera/VeraUi'

export const SETTLE_STEP_MS: number = 33
export const SETTLE_MAX_STEPS: number = 600
export const SETTLE_CALM_STEPS: number = 3
export const SETTLE_CLOCK_CALM_STEPS: number = 30
export const SETTLE_CLOCK_EARLY_STEPS: number = 300
export const SETTLE_REASK_STEPS: number = 5
export const SETTLE_MAX_WORK: number = 6000000
export const SETTLE_MIN_TICK_MS: number = 16

export interface WidgetClockDriver {
  handler: string
  interval: number
}

export interface WidgetSettleCallbacks {
  execute: (entry: string, args: RuntimeValue[]) => RuntimeValue
  view: (state: RuntimeValue) => RuntimeValue
  encode: (state: RuntimeValue) => Object
  decode: (encoded: Object) => RuntimeValue
  steps: () => number
  clearEffects: () => void
  now: () => number
  tolerateViewFailure?: boolean
}

export interface WidgetSettleRun {
  readonly state: RuntimeValue
  readonly outcome: 'rested' | 'left' | 'none'
  readonly steps: number
  readonly work: number
  readonly durationMs: number
}

export function widgetClockDrivers(view: RuntimeValue): WidgetClockDriver[] {
  let drivers: WidgetClockDriver[] = []
  let walk = (nodes: VeraUiNode[]): void => {
    for (let node of nodes) {
      if (node.kind === 'surface' && node.action.length > 0) {
        drivers.push({ handler: node.action, interval: 0 })
      }
      if (node.kind === 'ticker' && node.checked && node.action.length > 0 && node.minimum > 0) {
        drivers.push({ handler: node.action, interval: Math.max(SETTLE_MIN_TICK_MS, node.minimum) })
      }
      walk(node.children)
    }
  }
  walk(decodeVeraUi(view))
  return drivers
}

export function discoverWidgetClockDrivers(view: () => RuntimeValue,
    tolerateViewFailure: boolean = false): WidgetClockDriver[] {
  try { return widgetClockDrivers(view()) }
  catch (error) {
    if (tolerateViewFailure) { return [] }
    throw error as Error
  }
}

class StateClocks {
  private values: Map<string, string> = new Map<string, string>()
  private numbers: Map<string, number> = new Map<string, number>()
  private steps: Map<string, number> = new Map<string, number>()

  /** `unchanged`: the whole state encodes exactly as in the previous call, so a field already seen has the same text. */
  see(encoded: Object, unchanged: boolean = false): boolean {
    let fields = Array.isArray(encoded) && (encoded as Object[]).length > 2 && Array.isArray((encoded as Object[])[2]) ? (encoded as Object[])[2] as Object[] : []
    let onlyClocks = this.values.size > 0 || this.numbers.size > 0
    for (let entry of fields) {
      if (!Array.isArray(entry) || (entry as Object[]).length < 2) { continue }
      let name = String((entry as Object[])[0])
      let value = (entry as Object[])[1]
      let isNumber = Array.isArray(value) && (value as Object[])[0] === 'n' && typeof (value as Object[])[1] === 'number'
      if (!isNumber && unchanged && this.values.has(name)) { continue }
      let text = isNumber ? '' : JSON.stringify(value)
      if (isNumber) {
        let now = (value as Object[])[1] as number
        let before = this.numbers.get(name)
        let step = before !== undefined ? now - before : 0
        let stepBefore = this.steps.get(name)
        let clock = step !== 0 && stepBefore !== undefined && Math.abs(step - stepBefore) <= 1e-6 * Math.max(1, Math.abs(step))
        if (step !== 0 && !clock) { onlyClocks = false }
        this.numbers.set(name, now)
        this.steps.set(name, step)
      } else {
        if (this.values.has(name) && this.values.get(name) !== text) { onlyClocks = false }
        this.values.set(name, text)
      }
    }
    return onlyClocks
  }
}

export class WidgetSettle {
  private callbacks: WidgetSettleCallbacks
  private work: number = 0

  constructor(callbacks: WidgetSettleCallbacks) { this.callbacks = callbacks }

  copy(state: RuntimeValue): RuntimeValue { return this.callbacks.decode(this.callbacks.encode(state)) }

  private drivers(state: RuntimeValue): WidgetClockDriver[] {
    try {
      return discoverWidgetClockDrivers((): RuntimeValue => this.callbacks.view(state),
        this.callbacks.tolerateViewFailure === true)
    } finally { this.work += this.callbacks.steps() }
  }

  run(state: RuntimeValue, deadlineMs?: number): WidgetSettleRun {
    let started = this.callbacks.now()
    let current = state
    let step = 0
    let outcome: 'rested' | 'left' | 'none' = 'left'
    this.work = 0
    try {
      let drivers = this.drivers(current)
      if (drivers.length === 0) { outcome = 'none' }
      else {
        let owed = new Map<string, number>()
        let initialTree = this.callbacks.encode(current)
        let last = JSON.stringify(initialTree)
        // What the drivers were read from and what reading them cost: the view depends on the state alone, so an
        // unchanged state gives the same drivers at the same cost and is not run again (the work is still counted).
        let driversState = last
        let driversWork = this.work
        let calm = 0
        let clocks = new StateClocks()
        clocks.see(initialTree)
        let clockCalm = 0
        let rested = false
        let expired = false
        for (; step < SETTLE_MAX_STEPS && !rested && this.work < SETTLE_MAX_WORK; step++) {
          if (deadlineMs !== undefined && this.callbacks.now() - started >= deadlineMs) { expired = true; break }
          if (step > 0 && step % SETTLE_REASK_STEPS === 0) {
            if (last === driversState) { this.work += driversWork }
            else {
              let before = this.work
              drivers = this.drivers(current)
              driversState = last
              driversWork = this.work - before
            }
          }
          for (let driver of drivers) {
            this.callbacks.clearEffects()
            if (driver.interval === 0) {
              current = this.callbacks.execute(driver.handler, [current, new VeraNumberValue(SETTLE_STEP_MS)])
              this.work += this.callbacks.steps()
              continue
            }
            let due = (owed.has(driver.handler) ? owed.get(driver.handler)! : 0) + SETTLE_STEP_MS
            while (due >= driver.interval) {
              current = this.callbacks.execute(driver.handler, [current, new VeraNumberValue(driver.interval)])
              this.work += this.callbacks.steps()
              due -= driver.interval
            }
            owed.set(driver.handler, due)
          }
          this.callbacks.clearEffects()
          let tree = this.callbacks.encode(current)
          let encoded = JSON.stringify(tree)
          this.work += encoded.length
          let unchanged = encoded === last
          calm = unchanged ? calm + 1 : 0
          last = encoded
          clockCalm = clocks.see(tree, unchanged) ? clockCalm + 1 : 0
          let slowest = 0
          for (let driver of drivers) { slowest = Math.max(slowest, driver.interval) }
          rested = calm >= Math.max(SETTLE_CALM_STEPS, Math.ceil(slowest / SETTLE_STEP_MS) + 1) ||
            (step + 1 >= SETTLE_CLOCK_EARLY_STEPS && clockCalm >= SETTLE_CLOCK_CALM_STEPS)
        }
        if (!expired && !rested && clockCalm >= SETTLE_CLOCK_CALM_STEPS) { rested = true }
        if (rested && (deadlineMs === undefined || this.callbacks.now() - started < deadlineMs)) { outcome = 'rested' }
      }
    } catch (_error) {
      outcome = 'left'
    } finally { this.callbacks.clearEffects() }
    return { state: outcome === 'rested' ? current : state, outcome: outcome,
      steps: step, work: this.work, durationMs: this.callbacks.now() - started }
  }
}
