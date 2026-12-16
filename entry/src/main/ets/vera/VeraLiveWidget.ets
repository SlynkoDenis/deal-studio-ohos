import { VirtualMachine, deserializeVbc2, encodeRuntimeValue, decodeRuntimeValue, RuntimeValue,
  VeraNumberValue, VeraStringValue, VeraBooleanValue } from './VeraInterpreter'
import { UiHostEnvironment } from './VeraUi'
import { WidgetSettle } from '../runtime/WidgetSettle'
import { SOURCE_TARGET } from './VeraSource'
import { pointerValue } from './VeraGfx'
import type { ProjectRuntimeFlags } from './ProjectStore'
import { CardNode, LiveFrame, compactFrame, CARD_DIMENSIONS, TOUCH_ACTION } from '../widget/CardModel'
import { LIVE_MAX_STEPS, LIVE_MAX_JSON, projectWidgetFrame } from '../runtime/WidgetFrameBuilder'
import { stateDigestOf } from '../runtime/WidgetFrameDigest'
export { SETTLE_STEP_MS, SETTLE_MAX_STEPS, SETTLE_CALM_STEPS, SETTLE_CLOCK_CALM_STEPS,
  SETTLE_CLOCK_EARLY_STEPS, SETTLE_REASK_STEPS, SETTLE_MAX_WORK, SETTLE_MIN_TICK_MS } from '../runtime/WidgetSettle'
export { CardNode, LiveFrame, compactFrame, compactNode, normalizeNodes, CardSize, cardSize, CARD_DIMENSIONS, TOUCH_ACTION } from '../widget/CardModel'
export { LIVE_MAX_DEPTH, LIVE_MAX_TEXT, LIVE_MAX_COMMANDS, CARD_MOTIONS, LIVE_MAX_MOTIONS, LIVE_MAX_SURFACES,
  LIVE_MAX_PARTS, LIVE_MAX_DRIFTS, LIVE_MAX_SHAPES, LIVE_MAX_DRAWN, LIVE_MAX_TIMERS, LIVE_ROW_GAP,
  PICTURE_SIDE_MIN, LIVE_MAX_STEPS, LIVE_MAX_JSON, coverError, widgetHeight, pictureRoom } from '../runtime/WidgetFrameBuilder'

/** A live source call widgetRefresh made, for the card to make: its parameters and the handler its answer goes to. */
export class SourceRequest {
  params: Map<string, string>
  handler: string
  constructor(params: Map<string, string>, handler: string) { this.params = params; this.handler = handler }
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

  private settle(): void {
    let settle = new WidgetSettle({
      execute: (entry: string, args: RuntimeValue[]): RuntimeValue => this.vm.execute(entry, args),
      view: (state: RuntimeValue): RuntimeValue => this.vm.execute('view', [state]),
      encode: (state: RuntimeValue): Object => encodeRuntimeValue(state) as Object,
      decode: (encoded: Object): RuntimeValue => decodeRuntimeValue(encoded),
      steps: (): number => this.vm.stepsExecuted(),
      clearEffects: (): void => { this.host.pendingEffects = [] },
      now: (): number => Date.now(),
      tolerateViewFailure: true
    })
    this.host.effectsAllowed = true
    try {
      let result = settle.run(this.state)
      this.state = result.state
      this.lastTapRested = result.outcome !== 'left'
      if (result.outcome !== 'none') {
        console.info('VERA-WIDGET settle ' + (this.lastTapRested ? 'rested' : 'left as tapped') +
          ' steps=' + result.steps.toString() + ' work=' + result.work.toString() + ' ms=' + result.durationMs.toString())
      }
    } finally {
      this.host.effectsAllowed = false
      this.host.pendingEffects = []
    }
  }

  frame(projectId: string, title: string, icon: string, dimension: number = 2): LiveFrame {
    this.host.effectsAllowed = false
    return projectWidgetFrame({ appId: projectId + '/' + this.versionId, projectId: projectId,
      versionId: this.versionId, title: title, icon: icon, vbc2: this.bytecode }, dimension,
      { hasWidget: this.hasWidget, hasSize: this.hasSize, state: this.state,
        execute: (entry: string, args: RuntimeValue[]): RuntimeValue => this.executeRead(entry, args),
        encodedState: (): string => this.encodedState() },
      { digestOf: stateDigestOf, checkSize: (frame: LiveFrame): void => {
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
    // The card refuses a turn with more than one pending effect (AppActor.runWidgetTurn's precommit). tapSurface adds
    // the down and up calls together here, so a pointer handler that fetches once yields two and is refused too.
    if (requests.length > 1) {
      throw new Error('a widget turn may make at most one Vera.Source.fetch call')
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
