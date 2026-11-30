import { VirtualMachine, deserializeVbc2, encodeRuntimeValue, decodeRuntimeValue, RuntimeValue,
  VeraNumberValue, VeraStringValue, VeraBooleanValue } from './VeraInterpreter'
import { UiHostEnvironment, VeraUiNode, decodeVeraUi } from './VeraUi'
import { SOURCE_TARGET } from './VeraSource'
import { pointerValue } from './VeraGfx'
import type { ProjectRuntimeFlags } from './ProjectStore'
import { CardNode, LiveFrame, compactFrame, CARD_DIMENSIONS, TOUCH_ACTION } from '../widget/CardModel'
import { LIVE_MAX_STEPS, LIVE_MAX_JSON, projectWidgetFrame } from '../runtime/WidgetFrameBuilder'
export { CardNode, LiveFrame, compactFrame, compactNode, normalizeNodes, CardSize, cardSize, CARD_DIMENSIONS, TOUCH_ACTION } from '../widget/CardModel'
export { LIVE_MAX_DEPTH, LIVE_MAX_TEXT, LIVE_MAX_COMMANDS, CARD_MOTIONS, LIVE_MAX_MOTIONS, LIVE_MAX_SURFACES,
  LIVE_MAX_PARTS, LIVE_MAX_DRIFTS, LIVE_MAX_SHAPES, LIVE_MAX_DRAWN, LIVE_MAX_TIMERS, LIVE_ROW_GAP,
  PICTURE_SIDE_MIN, LIVE_MAX_STEPS, LIVE_MAX_JSON, coverError, widgetHeight, pictureRoom } from '../runtime/WidgetFrameBuilder'

/** After a tap the app's frame handlers run in steps of this many ms (a card has no frames of its own)... */
export const SETTLE_STEP_MS: number = 33
/**
 * ...for at most this many steps (20 s: a wheel takes 4 or 5, a 10 s countdown and the launch after it 14), and the state they reach is kept only
 * once this many steps in a row change nothing.
 */
export const SETTLE_MAX_STEPS: number = 600
export const SETTLE_CALM_STEPS: number = 3
/**
 * A state whose only changing fields are clocks (each step adds the same to them: an animation's time, for the twinkle of stars or a flame)
 * for this many steps (1 s) by the end of the budget is at rest: the clock never stops, what it animates has.
 */
export const SETTLE_CLOCK_CALM_STEPS: number = 30
/**
 * ...and from this step on (10 s) such a state is taken at once rather than at the end of the budget: a motion at a steady speed (a rocket
 * rising) looks like a clock too, and most are over by then. On the phone it halved what a tap on a never-resting scene cost (365 ms).
 */
export const SETTLE_CLOCK_EARLY_STEPS: number = 300
/** How often, in steps, the view is asked again what runs (a tap may have started a ticker that the next tick stops). */
export const SETTLE_REASK_STEPS: number = 5
/**
 * The most work settling may do, whatever the steps: a tap runs in the form extension, which the system stops when it is busy for long.
 * Counted, not timed, so a tap comes to rest or not the same on every device and at any load: the check in a TaskPool worker, the
 * card in the form extension and the preview in the app agree (a wall-clock limit let a busy form extension leave a wheel spinning
 * that the check had seen land). The work is the VM steps the handlers and the views run plus the characters of the state encoded
 * each step (encoding was most of a step's cost on the phone: SETTLE_MAX_STEPS). A state not at rest by then is left as the tap left it.
 * About 2 s on the phone at worst. Measured there (2026-11-12): a frame handler heavy on VM steps did 1000000 of this work in 309 ms on
 * the card (form extension) and 291 ms in the app's TaskPool worker; a state of 5500 characters, where encoding is most of the work, did
 * it in 22 ms, and a light wheel that never stops (600 steps, 110000) in 29 ms. A wheel that lands is about 5000.
 */
export const SETTLE_MAX_WORK: number = 6000000
/** A ticker runs at most this often, in ms, as the app runs it (VeraPreview.startTimer): an interval of 1 is not a thousand ticks a second. */
export const SETTLE_MIN_TICK_MS: number = 16

/** A live source call widgetRefresh made, for the card to make: its parameters and the handler its answer goes to. */
export class SourceRequest {
  params: Map<string, string>
  handler: string
  constructor(params: Map<string, string>, handler: string) { this.params = params; this.handler = handler }
}

/** A handler that moves a state on with the time: a ui.Surface frame function (interval 0, every step) or a running ui.Ticker's. */
class ClockDriver {
  handler: string
  interval: number
  constructor(handler: string, interval: number) { this.handler = handler; this.interval = interval }
}

/**
 * The fields of a state from one step to the next: see() says whether nothing but clocks changed -- numbers that grew by the same amount as
 * at the step before -- while everything else stayed as it was.
 */
class StateClocks {
  private values: Map<string, string> = new Map<string, string>()
  private numbers: Map<string, number> = new Map<string, number>()
  private steps: Map<string, number> = new Map<string, number>()

  /** `encoded` is the state as encodeRuntimeValue wrote it. */
  see(encoded: Object): boolean {
    let fields = Array.isArray(encoded) && (encoded as Object[]).length > 2 && Array.isArray((encoded as Object[])[2]) ? (encoded as Object[])[2] as Object[] : []
    let onlyClocks = this.values.size > 0 || this.numbers.size > 0
    for (let entry of fields) {
      if (!Array.isArray(entry) || (entry as Object[]).length < 2) { continue }
      let name = String((entry as Object[])[0])
      let value = (entry as Object[])[1]
      let isNumber = Array.isArray(value) && (value as Object[])[0] === 'n' && typeof (value as Object[])[1] === 'number'
      // A number is compared as a number; anything else as its text, written only for what is not a number.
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

function slowest(drivers: ClockDriver[]): number {
  let most = 0
  for (let driver of drivers) { most = Math.max(most, driver.interval) }
  return most
}

export class WidgetSession {
  private host: UiHostEnvironment = new UiHostEnvironment()
  private vm: VirtualMachine
  private state: RuntimeValue
  private bytecode: string
  private versionId: string
  private hasWidget: boolean = false
  private hasRefresh: boolean = false
  /** widget(state, size: number): the program asked for the card's size too. */
  private hasSize: boolean = false
  /** Whether what the last tap started came to rest on the card (settle); true when there was nothing to run. */
  lastTapRested: boolean = true
  /** What the settle under way has done so far (SETTLE_MAX_WORK). */
  private work: number = 0

  private readOnly: boolean = false

  constructor(vbc2: string, versionId: string, saved: string, readOnlyFlags: ProjectRuntimeFlags | null = null) {
    this.bytecode = vbc2
    this.versionId = versionId
    this.readOnly = readOnlyFlags !== null
    if (this.readOnly && saved.length === 0) { throw new Error('Open app to initialize state') }
    if (readOnlyFlags !== null && !readOnlyFlags.vmJournal) {
      throw new Error('Read-only widget rendering requires VM safety; open app')
    }
    let module = deserializeVbc2(vbc2)
    this.hasWidget = module.functions.some((fn): boolean => fn.name === 'widget')
    this.hasRefresh = module.functions.some((fn): boolean => fn.name === 'widgetRefresh')
    this.hasSize = module.functions.some((fn): boolean => fn.name === 'widget' && fn.parameterCount === 2)
    this.vm = readOnlyFlags === null ? new VirtualMachine(module, this.host, LIVE_MAX_STEPS) :
      new VirtualMachine(module, this.host, LIVE_MAX_STEPS, { now: (): number => Date.now(), deadlineMs: 1000 },
        { journalMode: readOnlyFlags.journalMode })
    this.state = saved.length > 0 ? decodeRuntimeValue(JSON.parse(saved) as Object) : this.vm.execute('init')
  }

  private executeRead(entry: string, args: RuntimeValue[]): RuntimeValue {
    if (!this.readOnly) { return this.vm.execute(entry, args) }
    let scope = this.vm.beginTurn(new Object(), this.state)
    try {
      let result = this.vm.executePure(entry, args)
      scope.accept()
      return result
    } catch (error) {
      scope.rollback()
      throw error as Error
    }
  }

  private assertMutable(): void {
    if (this.readOnly) { throw new Error('Open app to interact; widget actions unavailable') }
  }

  encodedState(): string { return JSON.stringify(encodeRuntimeValue(this.state)) }

  /** Puts the session where a tap from the same state got to before, settling included (VeraWidgetRefine's TapMemo), as if it had just run. */
  restoreTap(encoded: string, rested: boolean): void {
    this.assertMutable()
    this.state = decodeRuntimeValue(JSON.parse(encoded) as Object)
    this.lastTapRested = rested
  }

  /**
   * What moves the app's state on with the time, as its view now asks: the ui.Surface frame functions (about 60 a second) and the ui.Ticker
   * handlers that are running, with their intervals. Asked again as the state goes on, since a tap often starts a ticker (a countdown).
   */
  private clockDrivers(state: RuntimeValue): ClockDriver[] {
    let drivers: ClockDriver[] = []
    let view: RuntimeValue
    try {
      view = this.vm.execute('view', [state])
    } catch (e) {
      this.work += this.vm.stepsExecuted()
      return []
    }
    this.work += this.vm.stepsExecuted()
    try {
      let walk = (nodes: VeraUiNode[]): void => {
        for (let node of nodes) {
          if (node.kind === 'surface' && node.action.length > 0) { drivers.push(new ClockDriver(node.action, 0)) }
          if (node.kind === 'ticker' && node.checked && node.action.length > 0 && node.minimum > 0) {
            drivers.push(new ClockDriver(node.action, Math.max(SETTLE_MIN_TICK_MS, node.minimum)))
          }
          walk(node.children)
        }
      }
      walk(decodeVeraUi(view))
    } catch (e) {
      return []
    }
    return drivers
  }

  /**
   * What a tap started, finished: a card has no frames or tickers, so a wheel set spinning by a tap would spin for ever and its Spin button
   * stay off, and a countdown started by a tap would never reach its launch (found on the phone). The app's frame handlers and running tickers
   * run on the state in SETTLE_STEP_MS steps of its clock, as the app would run them (a ticker of 200 ms every sixth step or so), and the state
   * they reach is kept once it stops changing. What they ask of the phone (a tick's vibration, a sound) is dropped, as the card can do none of
   * it, and never answered. A state that does not come to rest within SETTLE_MAX_STEPS -- a game that plays on, a clock that counts -- is left
   * as the tap left it, so the card never plays a game on for the person; so is one whose step traps, and one not at rest after SETTLE_MAX_WORK.
   */
  private settle(): void {
    let started = Date.now()
    this.work = 0
    let current = this.state
    let drivers = this.clockDrivers(current)
    this.lastTapRested = true
    if (drivers.length === 0) { return }
    let owed = new Map<string, number>()
    let last = JSON.stringify(encodeRuntimeValue(current))
    let calm = 0
    let clocks = new StateClocks()
    clocks.see(encodeRuntimeValue(current) as Object)
    let clockCalm = 0
    let step = 0
    let rested = false
    this.host.effectsAllowed = true
    try {
      for (; step < SETTLE_MAX_STEPS && !rested && this.work < SETTLE_MAX_WORK; step++) {
        // What runs may change with the state: a ticker started or stopped. Asked again every few steps, not every one (a view is not free).
        if (step > 0 && step % SETTLE_REASK_STEPS === 0) { drivers = this.clockDrivers(current) }
        for (let driver of drivers) {
          this.host.pendingEffects = []
          if (driver.interval === 0) {
            current = this.vm.execute(driver.handler, [current, new VeraNumberValue(SETTLE_STEP_MS)])
            this.work += this.vm.stepsExecuted()
            continue
          }
          let due = (owed.has(driver.handler) ? owed.get(driver.handler)! : 0) + SETTLE_STEP_MS
          while (due >= driver.interval) {
            current = this.vm.execute(driver.handler, [current, new VeraNumberValue(driver.interval)])
            this.work += this.vm.stepsExecuted()
            due -= driver.interval
          }
          owed.set(driver.handler, due)
        }
        // One encoding a step serves both: the state as a whole, and its fields one by one (encoding is most of a step's cost).
        let tree = encodeRuntimeValue(current) as Object
        let encoded = JSON.stringify(tree)
        this.work += encoded.length
        calm = encoded === last ? calm + 1 : 0
        last = encoded
        clockCalm = clocks.see(tree) ? clockCalm + 1 : 0
        // A ticker slower than the calm window would look like rest between its ticks: wait out the slowest one too.
        rested = calm >= Math.max(SETTLE_CALM_STEPS, Math.ceil(slowest(drivers) / SETTLE_STEP_MS) + 1) ||
          (step + 1 >= SETTLE_CLOCK_EARLY_STEPS && clockCalm >= SETTLE_CLOCK_CALM_STEPS)
      }
      // Only its clocks still going, everything they animate still for a second: what the tap started is over.
      if (!rested && clockCalm >= SETTLE_CLOCK_CALM_STEPS) { rested = true }
      if (rested) { this.state = current }
      this.lastTapRested = rested
    } catch (e) {
      this.lastTapRested = false
      // A step that traps does not count: the state stays as the tap left it.
    } finally {
      this.host.effectsAllowed = false
      this.host.pendingEffects = []
    }
    console.info('VERA-WIDGET settle ' + (rested ? 'rested' : 'left as tapped') + ' steps=' + step.toString() + ' work=' + this.work.toString() + ' ms=' + (Date.now() - started).toString())
  }

  frame(projectId: string, title: string, icon: string, dimension: number = 2): LiveFrame {
    this.host.effectsAllowed = false
    return projectWidgetFrame({ appId: projectId + '/' + this.versionId, projectId: projectId,
      versionId: this.versionId, title: title, icon: icon, vbc2: this.bytecode }, dimension,
      { hasWidget: this.hasWidget, hasSize: this.hasSize, state: this.state,
        execute: (entry: string, args: RuntimeValue[]): RuntimeValue => this.executeRead(entry, args),
        encodedState: (): string => this.encodedState() },
      { checkSize: (frame: LiveFrame): void => {
        if (JSON.stringify(compactFrame(frame)).length > LIVE_MAX_JSON) { throw new Error('widget binding exceeds size budget') }
      } })
  }

  /** widget(state, size: number): the program draws differently for the card's size. */
  takesSize(): boolean { return this.hasSize }

  /** The sizes the widget is drawn at differently: every card size when it takes the size, else only 2x2 (the others draw the same, centred). */
  dimensions(): number[] { return this.hasSize ? CARD_DIMENSIONS.slice() : [2] }

  /** The program has widgetRefresh: the card's periodic update brings its state up to date with the clock. */
  refreshes(): boolean { return this.hasRefresh }

  /**
   * widgetRefresh, as a tap runs a handler: the state is kept only when it returns. The one call it may make is its live source
   * (Vera.Source.fetch, a GET the program was generated with): returned for the card to make, the answer going to `answer`.
   * Any other phone effect is refused.
   */
  refresh(): SourceRequest[] {
    this.assertMutable()
    let requests: SourceRequest[] = []
    if (!this.hasRefresh) { return requests }
    this.host.effectsAllowed = true
    this.host.pendingEffects = []
    try {
      let next = this.vm.execute('widgetRefresh', [this.state])
      requests = this.sourceRequests('widgetRefresh asked for a phone action')
      this.state = next
    } finally {
      this.host.effectsAllowed = false
      this.host.pendingEffects = []
    }
    return requests
  }

  /** A source's answer to its handler, as the app delivers one: handler(state, answer). No phone effects. */
  answer(handler: string, text: string): void {
    this.assertMutable()
    this.host.effectsAllowed = true
    this.host.pendingEffects = []
    try {
      let next = this.vm.execute(handler, [this.state, new VeraStringValue(text)])
      if (this.host.pendingEffects.length > 0) { throw new Error(handler + ' asked for a phone action') }
      this.state = next
    } finally {
      this.host.effectsAllowed = false
      this.host.pendingEffects = []
    }
  }

  /** A button's handler; its live source call (Vera.Source.fetch), if it makes one, is returned for the card to make. */
  tap(frame: LiveFrame, token: string, action: string, value: number): SourceRequest[] {
    this.assertMutable()
    if (!frame.live || token !== frame.token) { throw new Error('Widget changed; tap again') }
    // A touch on a ui.Motion that has nothing of its own to run: no handler, only a new frame, in which the movement plays.
    if (action === TOUCH_ACTION) { return [] }
    let allowed = (nodes: CardNode[]): boolean => nodes.some((node: CardNode): boolean =>
      ((node.kind === 'button' || node.kind === 'path' || node.kind === 'iconbutton') && node.enabled && node.action.length > 0 && node.action === action && node.value === value) || allowed(node.children))
    if (!Number.isFinite(value) || !allowed(frame.nodes)) { throw new Error('Action is not available on this widget') }
    this.host.effectsAllowed = true
    this.host.pendingEffects = []
    try {
      let next = this.vm.execute(action, [this.state, new VeraNumberValue(value)])
      let requests = this.sourceRequests('Open app to continue: phone action required')
      this.state = next
      this.settleAfter(requests)
      return requests
    } finally {
      this.host.effectsAllowed = false
      this.host.pendingEffects = []
    }
  }

  /**
   * A tap on a toggle or a checkbox: the program's handler, told whether it is now on (as the app's switch tells it). Like a button, one
   * state change; the answer is the next frame.
   */
  tapSwitch(frame: LiveFrame, token: string, handler: string, on: boolean): SourceRequest[] {
    this.assertMutable()
    if (!frame.live || token !== frame.token) { throw new Error('Widget changed; tap again') }
    let found = (nodes: CardNode[]): boolean => nodes.some((node: CardNode): boolean =>
      ((node.kind === 'toggle' || node.kind === 'checkbox') && node.enabled && node.action.length > 0 && node.action === handler) || found(node.children))
    if (!found(frame.nodes)) { throw new Error('Action is not available on this widget') }
    this.host.effectsAllowed = true
    this.host.pendingEffects = []
    try {
      let next = this.vm.execute(handler, [this.state, new VeraBooleanValue(on)])
      let requests = this.sourceRequests('Open app to continue: phone action required')
      this.state = next
      this.settleAfter(requests)
      return requests
    } finally {
      this.host.effectsAllowed = false
      this.host.pendingEffects = []
    }
  }

  /**
   * A tap on the picture: the handler the program named for pointers, told the finger went down and came up at x, y (in the
   * picture's own units), as the app's surface tells it. One state change, made together; a card has no moves.
   */
  tapSurface(frame: LiveFrame, token: string, handler: string, x: number, y: number): SourceRequest[] {
    this.assertMutable()
    if (!frame.live || token !== frame.token) { throw new Error('Widget changed; tap again') }
    let found = (nodes: CardNode[]): boolean => nodes.some((node: CardNode): boolean =>
      (node.kind === 'surface' && node.pointer.length > 0 && node.pointer === handler) || found(node.children))
    if (!Number.isFinite(x) || !Number.isFinite(y) || !found(frame.nodes)) { throw new Error('Action is not available on this widget') }
    this.host.effectsAllowed = true
    this.host.pendingEffects = []
    try {
      let down = this.vm.execute(handler, [this.state, pointerValue('down', 0, x, y)])
      let up = this.vm.execute(handler, [down, pointerValue('up', 0, x, y)])
      let requests = this.sourceRequests('Open app to continue: phone action required')
      this.state = up
      this.settleAfter(requests)
      return requests
    } finally {
      this.host.effectsAllowed = false
      this.host.pendingEffects = []
    }
  }

  /** settle, unless the tap is waiting for its live source: its answer, not the frames, finishes it. */
  private settleAfter(requests: SourceRequest[]): void {
    if (requests.length === 0) { this.settle() }
  }

  /** The effects collected, when every one is a call to the program's live source; else `refused` is thrown. */
  private sourceRequests(refused: string): SourceRequest[] {
    let requests: SourceRequest[] = []
    for (let effect of this.host.pendingEffects) {
      if (effect.rawTarget !== SOURCE_TARGET || effect.resultHandler.length === 0) { throw new Error(refused) }
      requests.push(new SourceRequest(effect.values, effect.resultHandler))
    }
    return requests
  }
}

/** A tap on the widget preview, as the card gets it: a button's (value), a switch's (on) or a picture's (x, y). */
export class PreviewTapRequest {
  vbc2: string = ''
  state: string = ''
  title: string = ''
  dimension: number = 2
  /** 'button', 'switch' or 'picture'. */
  kind: string = 'button'
  token: string = ''
  handler: string = ''
  value: number = 0
  on: boolean = false
  x: number = 0
  y: number = 0
}

/** What the tap left: the state, whether it came to rest, and its live source call (handler and parameters), if it made one. */
export class PreviewTapResult {
  state: string = ''
  rested: boolean = true
  error: string = ''
  handlers: string[] = []
  params: string[][][] = []
}

/**
 * A tap on the app's widget preview, run where it cannot hang the app (agent/WidgetCheckTask: a TaskPool worker): the session is made
 * again from the program and the state, as the card makes it (LiveFormService), the tap played to rest, and what it left handed back.
 */
export function runPreviewTap(request: PreviewTapRequest): PreviewTapResult {
  let result = new PreviewTapResult()
  try {
    let session = new WidgetSession(request.vbc2, 'preview', request.state)
    let shown = session.frame('', request.title, '', request.dimension)
    let requests: SourceRequest[] = request.kind === 'picture' ? session.tapSurface(shown, request.token, request.handler, request.x, request.y) :
      request.kind === 'switch' ? session.tapSwitch(shown, request.token, request.handler, request.on) :
      session.tap(shown, request.token, request.handler, request.value)
    result.state = session.encodedState()
    result.rested = session.lastTapRested
    for (let call of requests) {
      result.handlers.push(call.handler)
      let pairs: string[][] = []
      call.params.forEach((value: string, key: string): void => { pairs.push([key, value]) })
      result.params.push(pairs)
    }
  } catch (e) {
    result.error = (e as Error).message
  }
  return result
}

/**
 * Whether two programs' widgets draw the same card over the same data: what is on it, its colours and sizes, not the
 * frame's token. A widget that cannot be drawn is not the same as one that can.
 */
export function sameCard(before: string, after: string, seed: string): boolean {
  let draw = (vbc2: string): string => {
    try {
      let frame = new WidgetSession(vbc2, 'compare', seed).frame('', '', '')
      return frame.live ? JSON.stringify(frame.nodes) + frame.background : ''
    } catch (_e) {
      return ''
    }
  }
  let a = draw(before)
  return a.length > 0 && a === draw(after)
}
