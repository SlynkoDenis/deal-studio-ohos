import { AppActor, AppActorCallbacks, AppActorCheckpoint, AppActorTurnError, AppActorTurnVersion } from './AppActor'
import { store } from '../vera/ProjectStore'
import { scheduleCardRefresh } from '../vera/FormUpdater'
import type { CardRefreshSaveReason, SourceCardHold, WidgetActionTarget } from '../vera/FormUpdater'
import type { ProjectStateLifecyclePort, ProjectStateScope, ProjectStateRemovalBarrier,
  ProjectRemovalOutcome, ProjectStateRecoveryOwner, ProjectStateRecoveryBarrier } from '../vera/ProjectStateMigration'
import { AcquireOptions, ActorHandle, AdmissionResult, AppSubscriber, DrawRequest,
  EffectRequest, FrameEnvelope, HostOperationError, HostStateVersion, InputEvent, InputPayload,
  ProgramRef, RevisionedEffectRequest, RevisionedFrameEnvelope, RuntimeMode, SceneDraw,
  SceneEventPayload, StateSnapshotEnvelope, SurfaceFrameEvent, TickEvent } from './shared/Messages'
import { RuntimeValue, VeraNumberValue, VeraStringValue, VeraBooleanValue } from '../vera/VeraInterpreter'
import { HostEffect, VeraUiNode } from '../vera/VeraUi'
import { GfxOp, pointerValue } from '../vera/VeraGfx'
import { sceneEventValue, WorldSpec } from '../vera/VeraScene'
import { StageTrace } from './trace/StageTrace'
import { EffectResultHost } from './HostEffectsBridge'
import type { StateSnapshot } from './shared/StatePort'
import type { AppActorTurnCall, WidgetActorResult, WidgetSettleResult } from './AppActor'
import { LiveFrame } from '../widget/CardModel'
import { WidgetAction, WidgetSourceDeliveryResult } from '../widget/WidgetAction'
import { validateWidgetSource, validateWidgetDescriptor, WidgetActionValidationError } from './WidgetActionValidation'
import { SOURCE_TARGET, sourceFetch } from '../vera/VeraSource'
import { WidgetFrameError } from './WidgetFrameBuilder'
import { widgetBackground, WidgetBackgroundGrant, APP_REFRESH_MIN_INTERVAL_MS,
  WIDGET_ACTION_MAX_MS, WIDGET_EFFECT_TIMEOUT_MS } from './WidgetBackground'

export interface HostWidgetActionDiagnostic {
  readonly action: WidgetAction
  readonly outcome: 'executed' | 'stale' | 'rejected' | 'failed'
  readonly reason: string
  readonly settle?: WidgetSettleResult
  readonly delivery?: WidgetSourceDeliveryResult
}

export interface HostWidgetActionDependencies {
  active?: () => boolean
  refreshTarget(action: WidgetAction): Promise<boolean>
  targetCurrent(action: WidgetAction): boolean
  prepareFrame(action: WidgetAction): Promise<LiveFrame | null>
  holdSource(formId: string): SourceCardHold
  respond(formId: string, response: 'touch' | 'committed' | 'stale', alive: () => boolean,
    hold: SourceCardHold): Promise<WidgetSourceDeliveryResult>
  effect(request: RevisionedEffectRequest): Promise<string>
  diagnostic(event: HostWidgetActionDiagnostic): void
  settleDeadlineMs: number
  effectTimeoutMs: number
  effectResultReserveMs: number
}

interface AppRefreshRequest {
  projectId: string
  resolveTarget: () => Promise<WidgetActionTarget | null>
  isCurrent: () => boolean
  settled: Promise<void>
  cancelWait: (() => void) | null
}

class WidgetEventChain {
  grant: WidgetBackgroundGrant
  deadline: number
  lease: HostLease | null = null
  failed: boolean = false
  closed: boolean = false
  expired: boolean = false
  commitUncertainReported: boolean = false
  effect: Promise<string> | null = null
  cancelEffect: (() => void) | null = null
  effectHandler: string = ''

  constructor(grant: WidgetBackgroundGrant, deadline: number) {
    this.grant = grant
    this.deadline = deadline
  }
}

class WidgetActionChain extends WidgetEventChain {
  action: WidgetAction
  dependencies: HostWidgetActionDependencies
  hold: SourceCardHold

  constructor(action: WidgetAction, dependencies: HostWidgetActionDependencies, hold: SourceCardHold,
      grant: WidgetBackgroundGrant, deadline: number) {
    super(grant, deadline)
    this.action = action
    this.dependencies = dependencies
    this.hold = hold
  }
}

class AppRefreshChain extends WidgetEventChain {
  request: AppRefreshRequest
  target: WidgetActionTarget
  completed: boolean = false
  settled: () => void = (): void => {}
  effectDeadline: number = Infinity

  constructor(request: AppRefreshRequest, target: WidgetActionTarget, grant: WidgetBackgroundGrant, deadline: number) {
    super(grant, deadline)
    this.request = request
    this.target = target
  }

  current(): boolean { return this.request.isCurrent() && this.target.current() }
}

export interface HostActor {
  ready(): boolean
  initialize(program: ProgramRef, options: AcquireOptions, refresh?: boolean, validate?: () => void): void | Promise<void>
  promote(options: AcquireOptions): void | Promise<void>
  reconcileState(): void | Promise<void>
  resume(refresh?: boolean): void | Promise<void>
  snapshot(): string | Promise<string>
  committedState?(): StateSnapshot | null
  notifyStateSnapshot(): void | Promise<void>
  runWidgetRefresh(): boolean | void | Promise<boolean | void>
  hasWidgetRefresh?(): boolean
  runWidgetAction?(calls: AppActorTurnCall[], validate: () => void, checkDeadline?: () => void): Promise<WidgetActorResult>
  runWidgetEffectResult?(calls: AppActorTurnCall[], validate: () => void, checkDeadline?: () => void): Promise<WidgetActorResult>
  runSettleTurn?(afterRevision: number, deadlineMs: number, validate?: () => void): Promise<WidgetSettleResult>
  saveNow(): boolean | Promise<boolean>
  dispatch(action: string, payload: RuntimeValue, persist?: boolean, kind?: string,
    skipIfSame?: boolean): void | Promise<void>
  frameHandlers(actions: string[], elapsed: number): void | Promise<void>
  move(action: string, payload: RuntimeValue): void | Promise<void>
  view(): VeraUiNode | null | Promise<VeraUiNode | null>
  draw(entry: string): GfxOp[] | Promise<GfxOp[]>
  buildScene(entry: string): WorldSpec | Promise<WorldSpec>
  checkpointBackground?(now: number): AppActorCheckpoint | Promise<AppActorCheckpoint>
  surfaceSave(now: number, editsPending: boolean): string | Promise<string>
  worldSave(now: number, editsPending: boolean, stopping: boolean): string | Promise<string>
  viewDue(now: number): boolean
  worldDirty(): boolean
  beginSurfaceLoop(now: number): void
  clearEffects(): void
  cancel(): void
  quiesce?(): void | Promise<void>
  closureConfirmed?(): boolean
  dispose(): void | Promise<void>
}

export type HostActorFactory = (callbacks: AppActorCallbacks, traceOwner: Object) => HostActor

function chain<T, U>(value: T | Promise<T>, next: (value: T) => U | Promise<U>): U | Promise<U> {
  return value instanceof Promise ? value.then(next) : next(value)
}

function attempt<T>(run: () => T | Promise<T>, failed: (error: Error) => T | Promise<T>): T | Promise<T> {
  try {
    let value = run()
    return value instanceof Promise ? value.catch(failed) : value
  } catch (e) { return failed(e as Error) }
}

export class HostOperationFailure extends Error {
  readonly code: string
  readonly handleInvalidated: boolean
  readonly cause: Error | null
  cleanupError: Error | null = null

  constructor(code: string, cause: Error | null = null, handleInvalidated: boolean = false) {
    super(cause === null ? code : cause.message)
    this.name = 'HostOperationError'
    this.code = code
    this.cause = cause
    this.handleInvalidated = handleInvalidated
  }
}

interface ReleaseOptions {
  saveState?: boolean
}

interface SurfaceGfx {
  nodeId: number
  surfaceRevision: number
  ops: GfxOp[]
}

class PendingEffect {
  handler: string = ''
  leaseId: string = ''
  admitted: boolean = false
}

class HostLease {
  handle: ActorHandle
  record: ActorRecord | null
  state: string = 'PENDING'
  pending: number = 0
  editsPending: boolean = false
  releasePromise: Promise<void> | null = null
  widget: WidgetEventChain | null = null
  ui: boolean = false

  constructor(handle: ActorHandle, record: ActorRecord) {
    this.handle = handle
    this.record = record
  }
}

class MailboxEntry {
  kind: string
  lease: HostLease
  handle: ActorHandle
  event: boolean = false
  critical: boolean = false
  coalescing: boolean = false
  key: string = ''
  segment: number = 0
  admissions: number = 0
  inputSeq: number | undefined = undefined
  input: InputEvent | null = null
  tick: TickEvent | null = null
  surface: SurfaceFrameEvent | null = null
  draws: DrawRequest[] = []
  effectId: number = 0
  afterRevision: number = 0
  text: string = ''
  program: ProgramRef | null = null
  options: AcquireOptions | null = null
  saveState: boolean = false
  reopen: boolean = false
  appRefresh: boolean = false
  checkpointOwner: HostPublicationFence | null = null
  resolveHandle: ((handle: ActorHandle) => void) | null = null
  resolveSnapshot: ((encoded: string) => void) | null = null
  resolveVoid: (() => void) | null = null
  reject: ((error: Error) => void) | null = null

  constructor(kind: string, lease: HostLease) {
    this.kind = kind
    this.lease = lease
    this.handle = lease.handle
  }
}

class ActorRecord {
  appId: string
  program: ProgramRef
  options: AcquireOptions
  actor: HostActor | null = null
  retiring: HostActor | null = null
  frames: Promise<void>[] = []
  checkpoints: number = 0
  closing: boolean = false
  starting: boolean = false
  subscriber: AppSubscriber | null
  leases: Map<string, HostLease> = new Map<string, HostLease>()
  mailbox: MailboxEntry[] = []
  current: MailboxEntry | null = null
  effects: Map<number, PendingEffect> = new Map<number, PendingEffect>()
  vmGeneration: number = 1
  inputSeq: number = 0
  appliedSeq: number = 0
  frameSeq: number = 0
  snapshotSeq: number = 0
  effectSeq: number = 0
  segment: number = 0
  eventSlots: number = 0
  noncriticalSlots: number = 0
  blockedCritical: boolean = false
  blockedNoncritical: boolean = false
  scheduled: boolean = false
  initialized: boolean = false
  transitioning: boolean = false
  destroyed: boolean = false
  destruction: Promise<void> | null = null
  idleTimer: number = -1
  idleSince: number = 0
  turnFailed: boolean = false
  reportedErrors: Set<string> = new Set<string>()
  readKind: string = ''
  firstFrameFailed: boolean = false
  requiringFirstFrame: boolean = false
  deliveries: (() => void)[] | null = null
  stateRevision: number = 0
  durable: boolean = false
  fenced: boolean = false
  recoveryOwner: ProjectStateRecoveryOwner | null = null
  settlementWaiters: (() => void)[] = []

  constructor(appId: string, program: ProgramRef, options: AcquireOptions, subscriber: AppSubscriber | null) {
    this.appId = appId
    this.program = program
    this.options = options
    this.subscriber = subscriber
  }
}

export interface HostPublicationFence {
  readonly incarnation: Object
  readonly appId: string
  readonly runtimeMode: RuntimeMode
  readonly vmGeneration: number
}

interface HostDeliveryOwner {
  fence: HostPublicationFence
  subscriber: AppSubscriber | null
  lease: HostLease | null
}

function publicationCounter(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0 && value < Number.MAX_SAFE_INTEGER
}

function publicationMode(mode: RuntimeMode): boolean {
  return mode === 'PREVIEW' || mode === 'LIVE_EPHEMERAL' || mode === 'LIVE_PERSISTENT'
}

function validateHostVersion(version: HostStateVersion): void {
  if (!publicationMode(version.runtimeMode) || !publicationCounter(version.vmGeneration) ||
      !publicationCounter(version.stateRevision) ||
      (version.runtimeMode !== 'LIVE_PERSISTENT' && version.stateRevision !== 0)) {
    throw new Error('Invalid host state version')
  }
}

function validatePublicationIdentity(appId: string, generation: number, version: HostStateVersion): void {
  validateHostVersion(version)
  if (typeof appId !== 'string' || appId.length === 0 || generation !== version.vmGeneration) {
    throw new Error('Invalid host publication identity')
  }
}

export function makeRevisionedFrame(frame: FrameEnvelope, version: HostStateVersion): RevisionedFrameEnvelope {
  validatePublicationIdentity(frame.appId, frame.vmGeneration, version)
  if (!publicationCounter(frame.frameSeq) || !publicationCounter(frame.appliedSeq)) {
    throw new Error('Invalid frame counters')
  }
  let result: RevisionedFrameEnvelope = {
    appId: frame.appId, vmGeneration: version.vmGeneration, runtimeMode: version.runtimeMode,
    stateRevision: version.stateRevision, frameSeq: frame.frameSeq, appliedSeq: frame.appliedSeq,
    reveal: frame.reveal, view: frame.view === null ? null : JSON.parse(JSON.stringify(frame.view)) as Object,
    gfx: JSON.parse(JSON.stringify(frame.gfx)) as Object[], timing: frame.timing.slice()
  }
  if (frame.scenes !== undefined) {
    result.scenes = frame.scenes.map((scene: SceneDraw): SceneDraw => {
      return { nodeId: scene.nodeId, spec: JSON.parse(JSON.stringify(scene.spec)) as WorldSpec }
    })
  }
  return result
}

export function makeRevisionedEffect(effect: EffectRequest,
    version: HostStateVersion): RevisionedEffectRequest | null {
  validatePublicationIdentity(effect.appId, effect.vmGeneration, version)
  if (!publicationCounter(effect.effectId)) { throw new Error('Invalid effect counter') }
  if (version.runtimeMode === 'PREVIEW') { return null }
  return {
    appId: effect.appId, vmGeneration: version.vmGeneration, runtimeMode: version.runtimeMode,
    stateRevision: version.stateRevision, effectId: effect.effectId, kind: effect.kind,
    rawTarget: effect.rawTarget, params: effect.params.slice(), resultHandler: effect.resultHandler,
    mode: effect.mode
  }
}

export function makeStateSnapshot(appId: string, encoded: string,
    version: HostStateVersion): StateSnapshotEnvelope | null {
  validatePublicationIdentity(appId, version.vmGeneration, version)
  if (typeof encoded !== 'string' || encoded.length === 0) { throw new Error('Invalid snapshot encoding') }
  if (version.runtimeMode === 'PREVIEW') { return null }
  return { appId: appId, encoded: encoded, runtimeMode: version.runtimeMode,
    vmGeneration: version.vmGeneration, stateRevision: version.stateRevision }
}

export function sameHostPublication(captured: HostPublicationFence, current: HostPublicationFence): boolean {
  return typeof captured.incarnation === 'object' && captured.incarnation !== null &&
    captured.incarnation === current.incarnation && typeof captured.appId === 'string' &&
    captured.appId.length > 0 && captured.appId === current.appId &&
    publicationMode(captured.runtimeMode) && captured.runtimeMode === current.runtimeMode &&
    publicationCounter(captured.vmGeneration) && captured.vmGeneration === current.vmGeneration
}

class HostStateRemovalBarrier implements ProjectStateRemovalBarrier {
  private drain: () => Promise<void>

  constructor(drain: () => Promise<void>) {
    this.drain = drain
  }

  quiesceActorsAndFinalSave(): Promise<void> {
    return this.drain()
  }

  drainAllCallersAndStorage(): Promise<void> {
    return this.drain()
  }

  release(_outcome: ProjectRemovalOutcome): void {}
}

class HostStateRecoveryBarrier implements ProjectStateRecoveryBarrier {
  private drain: () => Promise<void>

  constructor(drain: () => Promise<void>) {
    this.drain = drain
  }

  drainOtherActorsAndStorage(): Promise<void> {
    return this.drain()
  }

  release(): void {}
}

export class InProcessHost implements EffectResultHost, ProjectStateLifecyclePort {
  private static instance: InProcessHost | null = null
  private now: () => number
  private registry: Map<string, ActorRecord> = new Map<string, ActorRecord>()
  private leases: Map<string, HostLease> = new Map<string, HostLease>()
  private released: WeakMap<Object, boolean> = new WeakMap<Object, boolean>()
  private ready: ActorRecord[] = []
  private nextIdentity: number = 0
  private nextLease: number = 0
  private draining: boolean = false
  private drainTimer: number = -1
  private disposed: boolean = false
  private disposeResolve: (() => void) | null = null
  private disposeReject: ((error: Error) => void) | null = null
  private disposeFailure: Error | null = null
  private disposePromise: Promise<void> | null = null
  private actorFactory: HostActorFactory | null
  private pending: number = 0
  private idleWaiters: (() => void)[] = []
  private cleanups: WeakMap<Object, Promise<void> | null> = new WeakMap<Object, Promise<void> | null>()
  private records: Set<ActorRecord> = new Set<ActorRecord>()
  private unregisterLifecycle: () => void
  private stateSaved: (projectId: string, reason?: CardRefreshSaveReason) => void
  private widgetAcquiring: boolean = false
  private appRefreshTail: Promise<void> = Promise.resolve()
  private appRefreshPending: Map<string, AppRefreshRequest> = new Map<string, AppRefreshRequest>()
  private appRefreshCompleted: Map<string, number> = new Map<string, number>()

  constructor(now: () => number = () => Date.now(), actorFactory: HostActorFactory | null = null,
      stateSaved: (projectId: string, reason?: CardRefreshSaveReason) => void = scheduleCardRefresh) {
    this.now = now
    this.actorFactory = actorFactory
    this.stateSaved = stateSaved
    this.unregisterLifecycle = store.registerStateLifecycle(this)
  }

  fenceAllAdmissions(scope: ProjectStateScope): ProjectStateRemovalBarrier {
    let affected: Set<ActorRecord> = new Set<ActorRecord>()
    let matches = (appId: string): boolean => scope.versionId === undefined ?
      appId.startsWith(scope.projectId + '/') : appId === scope.projectId + '/' + scope.versionId
    this.records.forEach((record: ActorRecord): void => {
      if (!this.matchesStateScope(record, matches)) { return }
      record.fenced = true
      if (record.idleTimer !== -1) { clearTimeout(record.idleTimer); record.idleTimer = -1 }
      affected.add(record)
    })
    let settlement: Promise<void> | null = null
    let drain = (): Promise<void> => {
      if (settlement === null) {
        let failure: Error | null = null
        settlement = Promise.all(Array.from(affected).map(async (record: ActorRecord): Promise<void> => {
          try { await this.retireFencedRecord(record) }
          catch (error) { if (failure === null) { failure = error as Error } }
        })).then(() => { if (failure !== null) { throw failure } })
      }
      return settlement!
    }
    return new HostStateRemovalBarrier(drain)
  }

  private matchesStateScope(record: ActorRecord, matches: (appId: string) => boolean): boolean {
    if (record.options.mode === 'LIVE_PERSISTENT' && matches(record.options.persistKey)) { return true }
    let targeted = false
    this.registry.forEach((candidate: ActorRecord, identity: string): void => {
      if (candidate === record && matches(identity)) { targeted = true }
    })
    for (let entry of record.mailbox.concat(record.current === null ? [] : [record.current!])) {
      if (matches(entry.handle.appId)) { targeted = true }
      if (entry.options !== null && entry.options.mode === 'LIVE_PERSISTENT' && matches(entry.options.persistKey)) {
        targeted = true
      }
    }
    return targeted
  }

  fenceRecoveryAdmissions(appId: string, owner: ProjectStateRecoveryOwner): ProjectStateRecoveryBarrier {
    let affected: Set<ActorRecord> = new Set<ActorRecord>()
    this.records.forEach((record: ActorRecord): void => {
      if (record.recoveryOwner === owner || !this.matchesStateScope(record, (identity: string): boolean => identity === appId)) {
        return
      }
      record.fenced = true
      if (record.idleTimer !== -1) { clearTimeout(record.idleTimer); record.idleTimer = -1 }
      affected.add(record)
    })
    affected.forEach((record: ActorRecord): void => {
      this.discard(record, () => true, 'ACTOR_NOT_READY')
      this.settleRecord(record)
    })
    let settlement: Promise<void> | null = null
    let drain = (): Promise<void> => {
      if (settlement === null) {
        let failure: Error | null = null
        settlement = Promise.all(Array.from(affected).map(async (record: ActorRecord): Promise<void> => {
          try { await this.retireFencedRecord(record) }
          catch (error) { if (failure === null) { failure = error as Error } }
        })).then(() => { if (failure !== null) { throw failure } })
      }
      return settlement!
    }
    return new HostStateRecoveryBarrier(drain)
  }

  private recordSettled(record: ActorRecord): Promise<void> {
    if (record.current === null && record.mailbox.length === 0 && record.checkpoints === 0) { return Promise.resolve() }
    return new Promise<void>((resolve) => { record.settlementWaiters.push(resolve) })
  }

  private settleRecord(record: ActorRecord): void {
    if (record.current !== null || record.mailbox.length > 0 || record.checkpoints !== 0) { return }
    let waiters = record.settlementWaiters
    record.settlementWaiters = []
    for (let resolve of waiters) { resolve() }
  }

  private async retireFencedRecord(record: ActorRecord): Promise<void> {
    await this.recordSettled(record)
    let failure: Error | null = null
    try {
      if (!record.destroyed && record.actor !== null) {
        if (record.actor!.quiesce !== undefined) { await record.actor!.quiesce!() }
        if (record.options.mode === 'LIVE_PERSISTENT' && record.actor!.ready()) {
          if (!await record.actor!.saveNow()) { throw new HostOperationFailure('ACTOR_NOT_READY') }
        }
      }
    } catch (error) { failure = error as Error }
    try { await this.destroyRecord(record) }
    catch (error) { if (failure === null) { failure = error as Error } }
    if (failure !== null) { throw failure }
  }

  whenIdle(): Promise<void> {
    if (this.isIdle()) { return Promise.resolve() }
    return new Promise<void>((resolve) => { this.idleWaiters.push(resolve) })
  }

  private isIdle(): boolean {
    return !this.draining && this.pending === 0 && this.ready.length === 0 && this.drainTimer === -1
  }

  private settleIdle(): void {
    if (!this.isIdle()) { return }
    let waiters = this.idleWaiters
    this.idleWaiters = []
    for (let resolve of waiters) { resolve() }
    if (this.disposed) { this.finishDispose() }
  }

  static get(): InProcessHost {
    if (InProcessHost.instance === null) { InProcessHost.instance = new InProcessHost() }
    return InProcessHost.instance!
  }

  acquire(appId: string, program: ProgramRef, options: AcquireOptions,
      subscriber: AppSubscriber): Promise<ActorHandle> {
    return this.acquireActor(appId, program, options, subscriber, null)
  }

  private acquireActor(appId: string, program: ProgramRef, options: AcquireOptions,
      subscriber: AppSubscriber | null, widget: WidgetEventChain | null): Promise<ActorHandle> {
    if (this.disposed) { return Promise.reject(new HostOperationFailure('ACTOR_NOT_READY')) }
    if (widget !== null && !this.widgetActive(widget)) {
      return Promise.reject(new WidgetActionValidationError('EXPIRED'))
    }
    let config = this.copyOptions(options)
    let identity: string
    try {
      let requested = this.registry.get(appId)
      identity = this.identity(config, config.mode !== 'LIVE_PERSISTENT' && requested !== undefined ? requested : null)
      if (config.mode === 'LIVE_PERSISTENT') { store.assertStateAdmission(identity) }
      if (config.mode === 'LIVE_PERSISTENT' && appId.length > 0 && appId !== identity) {
        throw new HostOperationFailure('APP_ID_CONFLICT')
      }
    } catch (e) {
      return Promise.reject(e as Error)
    }
    let record = this.registry.get(identity)
    if (record !== undefined && (record.destroyed || record.fenced || record.transitioning || record.closing)) {
      return Promise.reject(new HostOperationFailure('ACTOR_NOT_READY'))
    }
    if (record !== undefined && record.leases.size === 0 &&
        (this.now() - record.idleSince >= 5000 || !this.compatible(record, program, config))) {
      if (record.current !== null) { return Promise.reject(new HostOperationFailure('ACTOR_NOT_READY')) }
      return Promise.resolve().then(() => this.destroyRecord(record!))
        .then(() => this.acquireActor(appId, program, config, subscriber, widget))
    }
    if (record !== undefined) {
      if (!this.compatible(record, program, config)) {
        return Promise.reject(new HostOperationFailure('APP_ID_CONFLICT'))
      }
      if (record.leases.size > 0 && subscriber !== null && record.subscriber !== null &&
          record.subscriber !== subscriber) {
        return Promise.reject(new HostOperationFailure('SUBSCRIBER_CONFLICT'))
      }
      if (record.initialized && !record.actor!.ready()) {
        return Promise.reject(new HostOperationFailure('ACTOR_NOT_READY'))
      }
    }
    if (widget !== null && record !== undefined && !this.capacity(record, true)) {
      return Promise.reject(new HostOperationFailure('ACTOR_NOT_READY'))
    }
    let initialize = record === undefined
    if (record === undefined) {
      record = new ActorRecord(identity, this.copyProgram(program), config, subscriber)
      this.records.add(record)
      this.createActor(record)
      this.registry.set(identity, record)
    }
    let target = record
    if (target.idleTimer !== -1) { clearTimeout(target.idleTimer); target.idleTimer = -1 }
    if (subscriber !== null) { target.subscriber = subscriber }
    let reopen = !initialize && target.initialized && target.leases.size === 0
    let lease = this.createLease(target)
    lease.ui = subscriber !== null
    lease.widget = widget
    if (widget !== null) { widget.lease = lease }
    let entry = new MailboxEntry(initialize ? 'INITIALIZE' : 'ACQUIRE', lease)
    entry.reopen = reopen
    let promise = new Promise<ActorHandle>((resolve, reject) => {
      entry.resolveHandle = resolve
      entry.reject = reject
    })
    if (widget === null) { this.control(target, entry) }
    else {
      entry.admissions++
      lease.pending++
      target.segment++
      entry.segment = target.segment
      target.mailbox.push(entry)
      let action = new MailboxEntry(widget instanceof AppRefreshChain ? 'APP_REFRESH' : 'WIDGET_ACTION', lease)
      action.critical = true
      this.enqueueEvent(target, action, true)
      this.kick(target)
    }
    return promise
  }

  promote(handle: ActorHandle, mode: RuntimeMode, persistKey: string): Promise<ActorHandle> {
    let lease = this.activeLease(handle)
    if (lease === null) { return Promise.reject(new HostOperationFailure('INVALID_HANDLE')) }
    let entry = new MailboxEntry('PROMOTE', lease)
    entry.options = { mode: mode, persistKey: mode === 'LIVE_PERSISTENT' ? persistKey : '', seedState: '' }
    return this.lifecycle(lease.record!, entry)
  }

  replaceProgram(handle: ActorHandle, program: ProgramRef, options: AcquireOptions): Promise<ActorHandle> {
    let lease = this.activeLease(handle)
    if (lease === null) { return Promise.reject(new HostOperationFailure('INVALID_HANDLE')) }
    let entry = new MailboxEntry('REPLACE', lease)
    entry.program = this.copyProgram(program)
    entry.options = this.copyOptions(options)
    return this.lifecycle(lease.record!, entry)
  }

  release(handle: ActorHandle, options?: ReleaseOptions): Promise<void> {
    if (this.released.has(handle)) { return Promise.resolve() }
    let lease = this.leases.get(handle.leaseId)
    if (lease === undefined || !this.matches(lease, handle)) {
      return Promise.reject(new HostOperationFailure('INVALID_HANDLE'))
    }
    if (lease.state === 'RELEASED') { return Promise.resolve() }
    if (lease.releasePromise !== null) { return lease.releasePromise! }
    if (this.disposed || lease.record === null) {
      return Promise.reject(new HostOperationFailure('INVALID_HANDLE'))
    }
    try {
      if (lease.record.fenced) { throw new HostOperationFailure('INVALID_HANDLE') }
      this.assertRecordAdmission(lease.record)
    } catch (error) { return Promise.reject(error as Error) }
    lease.state = 'CLOSING'
    let entry = new MailboxEntry('RELEASE', lease)
    entry.saveState = options !== undefined && options.saveState === true
    let promise = new Promise<void>((resolve, reject) => {
      entry.resolveVoid = resolve
      entry.reject = reject
    })
    lease.releasePromise = promise
    this.control(lease.record!, entry)
    return promise
  }

  postInput(handle: ActorHandle, input: InputEvent): AdmissionResult {
    let lease = this.liveLease(handle)
    if (lease === null) { return this.rejected(handle) }
    if (input.appId !== handle.appId || input.vmGeneration !== handle.vmGeneration) {
      return { status: 'REJECTED', reason: 'STALE_EVENT' }
    }
    if (input.kind !== 'HANDLER' && input.kind !== 'FIELD' && input.kind !== 'BACK' && input.kind !== 'SCENE' &&
        input.kind !== 'SURFACE_DOWN' && input.kind !== 'SURFACE_MOVE' &&
        input.kind !== 'SURFACE_UP' && input.kind !== 'SURFACE_CANCEL') {
      return { status: 'REJECTED', reason: 'INVALID_INPUT' }
    }
    if (!this.validPayload(input.payload) || input.action.length === 0 ||
        (input.kind === 'SCENE' && input.payload.kind !== 'SCENE') ||
        (input.skipIfSame !== undefined && typeof input.skipIfSame !== 'boolean')) {
      return { status: 'REJECTED', reason: 'INVALID_INPUT' }
    }
    let entry = new MailboxEntry(input.kind === 'SURFACE_MOVE' ? 'MOVE' : 'INPUT', lease)
    let payload: InputPayload = {
      kind: input.payload.kind, num: input.payload.num, str: input.payload.str,
      bool: input.payload.bool, phase: input.payload.phase, id: input.payload.id,
      x: input.payload.x, y: input.payload.y
    }
    if (input.payload.scene !== undefined) {
      let scene = input.payload.scene
      payload.scene = { kind: scene.kind, body: scene.body, other: scene.other,
        x: scene.x, y: scene.y, z: scene.z, speed: scene.speed,
        bodies: scene.bodies.slice(), values: scene.values.slice(),
        dir: scene.dir === undefined ? undefined : scene.dir.slice() }
    }
    entry.input = {
      appId: input.appId, vmGeneration: input.vmGeneration, kind: input.kind,
      action: input.action, payload: payload, persist: input.persist, draws: this.copyDraws(input.draws),
      skipIfSame: input.skipIfSame
    }
    entry.coalescing = entry.kind === 'MOVE'
    entry.key = input.action + ':' + input.payload.id.toString()
    return this.admit(lease.record!, entry, !entry.coalescing)
  }

  postTick(handle: ActorHandle, tick: TickEvent, ordered: boolean): AdmissionResult {
    let lease = this.liveLease(handle)
    if (lease === null) { return this.rejected(handle) }
    if (tick.action.length === 0 || tick.tickerId.length === 0) {
      return { status: 'REJECTED', reason: 'INVALID_TICK' }
    }
    let entry = new MailboxEntry('TICK', lease)
    entry.tick = { tickerId: tick.tickerId, action: tick.action, elapsed: tick.elapsed }
    entry.coalescing = !ordered
    entry.key = tick.tickerId
    return this.admit(lease.record!, entry, ordered)
  }

  postSurfaceFrame(handle: ActorHandle, frame: SurfaceFrameEvent): AdmissionResult {
    let lease = this.liveLease(handle)
    if (lease === null) { return this.rejected(handle) }
    let entry = new MailboxEntry('SURFACE_FRAME', lease)
    entry.surface = { elapsed: frame.elapsed, actions: frame.actions.slice(), draws: this.copyDraws(frame.draws),
      loopStartedAt: frame.loopStartedAt, worldOnly: frame.worldOnly, worldStopping: frame.worldStopping }
    entry.coalescing = frame.worldOnly !== true && frame.worldStopping !== true
    entry.critical = frame.worldStopping === true
    entry.key = frame.worldOnly === true ? 'world' : 'surface'
    return this.admit(lease.record!, entry, false)
  }

  async acquireWidgetAction(program: ProgramRef, options: AcquireOptions, action: WidgetAction,
      dependencies: HostWidgetActionDependencies): Promise<AdmissionResult> {
    if (options.mode !== 'LIVE_PERSISTENT' || options.persistKey !== action.appId) {
      return { status: 'REJECTED', reason: 'ACTOR_UNAVAILABLE' }
    }
    let rejected = this.widgetAdmission(dependencies)
    if (rejected !== null) { return rejected }
    let record = this.registry.get(action.appId)
    if (record !== undefined && !this.capacity(record, true)) { return { status: 'BACKPRESSURE' } }
    let widget: WidgetActionChain
    try { widget = this.createWidgetChain(action, dependencies) }
    catch (error) {
      return { status: 'REJECTED', reason: error instanceof WidgetActionValidationError ? error.reason : 'SOURCE_UNAVAILABLE' }
    }
    this.widgetAcquiring = true
    try {
      await this.acquireActor(action.appId, program, options, null, widget)
      return { status: 'ACCEPTED' }
    } catch (_) {
      this.closeWidgetChain(widget)
      return { status: 'REJECTED', reason: 'ACTOR_UNAVAILABLE' }
    } finally { this.widgetAcquiring = false }
  }

  private createWidgetChain(action: WidgetAction, dependencies: HostWidgetActionDependencies): WidgetActionChain {
    let copy = JSON.parse(JSON.stringify(action)) as WidgetAction
    let widget: WidgetActionChain | null = null
    let expired = false
    let started = this.now()
    let grant = widgetBackground.acquireAction((): void => {
      expired = true
      if (widget !== null) { this.expireWidgetChain(widget!) }
    })
    if (grant === null) {
      this.safe(() => dependencies.diagnostic({ action: copy, outcome: 'rejected', reason: 'RESOURCE_DENIED' }))
      throw new WidgetActionValidationError('RESOURCE_DENIED')
    }
    try {
      widget = new WidgetActionChain(copy, dependencies, dependencies.holdSource(copy.formId), grant,
        started + grant.durationMs)
    } catch (error) {
      this.safe(() => grant!.release())
      throw error as Error
    }
    if (expired) { this.expireWidgetChain(widget) }
    return widget
  }

  private expireWidgetChain(widget: WidgetEventChain): void {
    if (widget.closed || widget.expired) { return }
    widget.expired = true
    let cancel = widget.cancelEffect
    widget.cancelEffect = null
    if (cancel !== null) { this.safe(cancel) }
    if (widget instanceof WidgetActionChain) {
      this.safe(() => widget.dependencies.diagnostic({ action: widget.action, outcome: 'rejected', reason: 'EXPIRED' }))
    }
  }

  private closeWidgetChain(widget: WidgetEventChain): void {
    if (widget.closed || widget.lease !== null && widget.lease!.pending !== 0) { return }
    widget.closed = true
    let cancel = widget.cancelEffect
    widget.cancelEffect = null
    if (cancel !== null) { this.safe(cancel) }
    if (widget instanceof WidgetActionChain) { this.safe(() => widget.hold.release()) }
    this.safe(() => widget.grant.release())
    if (widget.lease !== null) { widget.lease!.widget = null }
    if (widget instanceof AppRefreshChain) {
      if (widget.completed) { this.appRefreshCompleted.set(widget.request.projectId, this.now()) }
      widget.settled()
    }
  }

  private widgetActive(widget: WidgetEventChain, checkDeadline: boolean = true): boolean {
    if (widget.closed || widget.expired) { return false }
    if (widget instanceof WidgetActionChain && widget.dependencies.active?.() === false) { return false }
    if (checkDeadline && (!widget.grant.alive() || this.now() >= widget.deadline)) {
      this.expireWidgetChain(widget)
      return false
    }
    return true
  }

  private widgetAdmission(dependencies: HostWidgetActionDependencies): AdmissionResult | null {
    if (widgetBackground.busy() || this.widgetAcquiring ||
        Array.from(this.leases.values()).some((lease: HostLease): boolean => lease.widget !== null)) {
      return { status: 'REJECTED', reason: 'BUSY' }
    }
    if (!Number.isFinite(dependencies.settleDeadlineMs) || dependencies.settleDeadlineMs < 0 ||
        !Number.isFinite(dependencies.effectTimeoutMs) || dependencies.effectTimeoutMs <= 0 ||
        !Number.isFinite(dependencies.effectResultReserveMs) || dependencies.effectResultReserveMs <= 0 ||
        dependencies.effectResultReserveMs >= WIDGET_ACTION_MAX_MS) {
      return { status: 'REJECTED', reason: 'INVALID_BUDGET' }
    }
    return null
  }

  postWidgetAction(handle: ActorHandle, action: WidgetAction,
      dependencies: HostWidgetActionDependencies): AdmissionResult {
    let owner = this.liveLease(handle)
    if (owner === null) { return this.rejected(handle) }
    let record = owner.record!
    if (record.options.mode !== 'LIVE_PERSISTENT' || action.appId !== record.appId ||
        record.actor!.runWidgetAction === undefined || record.actor!.runWidgetEffectResult === undefined ||
        record.actor!.runSettleTurn === undefined ||
        record.actor!.committedState === undefined) {
      return { status: 'REJECTED', reason: 'ACTOR_UNAVAILABLE' }
    }
    let rejected = this.widgetAdmission(dependencies)
    if (rejected !== null) { return rejected }
    if (!this.capacity(record, true)) { return { status: 'BACKPRESSURE' } }
    let widget: WidgetActionChain
    try { widget = this.createWidgetChain(action, dependencies) }
    catch (error) {
      return { status: 'REJECTED', reason: error instanceof WidgetActionValidationError ? error.reason : 'SOURCE_UNAVAILABLE' }
    }
    let lease = this.createLease(record)
    lease.state = 'ACTIVE'
    lease.widget = widget
    widget.lease = lease
    let entry = new MailboxEntry('WIDGET_ACTION', lease)
    entry.critical = true
    this.enqueueEvent(record, entry, true)
    this.kick(record)
    return { status: 'ACCEPTED', inputSeq: entry.inputSeq }
  }

  postAppRefresh(projectId: string, resolveTarget: () => Promise<WidgetActionTarget | null>,
      isCurrent: () => boolean): void {
    if (this.disposed || projectId.length === 0 || !isCurrent()) { return }
    let requestedAt = this.now()
    if (this.appRefreshThrottled(projectId, requestedAt)) { return }
    let pending = this.appRefreshPending.get(projectId)
    if (pending !== undefined) {
      if (pending.isCurrent()) { return }
      if (pending.cancelWait !== null) { pending.cancelWait(); pending.cancelWait = null }
    }
    let settle: () => void = (): void => {}
    let settled = new Promise<void>((resolve) => { settle = resolve })
    let request: AppRefreshRequest = { projectId: projectId, resolveTarget: resolveTarget,
      isCurrent: isCurrent, settled: settled, cancelWait: null }
    this.appRefreshPending.set(projectId, request)
    this.pending++
    this.appRefreshTail = this.appRefreshTail.then(() => this.runAppRefresh(request)).catch((error: Error): void => {
      if (!this.disposed) { this.safe(() => console.warn('VERA-FORM APP refresh: ' + error.message)) }
    }).finally((): void => {
      if (this.appRefreshPending.get(projectId) === request) { this.appRefreshPending.delete(projectId) }
      this.pending--
      settle()
      this.settleIdle()
    })
  }

  async whenAppRefreshSettled(projectId: string): Promise<void> {
    let request = this.appRefreshPending.get(projectId)
    while (request !== undefined) {
      await request.settled
      request = this.appRefreshPending.get(projectId)
    }
  }

  private appRefreshThrottled(projectId: string, at: number): boolean {
    let completed = this.appRefreshCompleted.get(projectId)
    return completed !== undefined && at - completed < APP_REFRESH_MIN_INTERVAL_MS
  }

  private appRefreshAdmitted(request: AppRefreshRequest): boolean {
    return !this.disposed && this.appRefreshPending.get(request.projectId) === request && request.isCurrent() &&
      !this.appRefreshThrottled(request.projectId, this.now())
  }

  private async runAppRefresh(request: AppRefreshRequest): Promise<void> {
    while (this.appRefreshAdmitted(request)) {
      let target = await request.resolveTarget()
      if (target === null || !this.appRefreshAdmitted(request) || !target.current() ||
          target.options.mode !== 'LIVE_PERSISTENT' || target.options.persistKey !== target.appId ||
          !target.appId.startsWith(request.projectId + '/')) { return }
      let event: AppRefreshChain | null = null
      const acquisition = widgetBackground.tryAcquireAction((): void => {
        if (event !== null) { this.expireWidgetChain(event!) }
      })
      if (acquisition.status === 'BUSY') {
        const wait = widgetBackground.waitForAvailability()
        request.cancelWait = wait.cancel
        await wait.promise
        if (request.cancelWait === wait.cancel) { request.cancelWait = null }
        continue
      }
      if (acquisition.status === 'DENIED') { throw new WidgetActionValidationError('RESOURCE_DENIED') }
      const grant = acquisition.grant
      const started = this.now()
      let refresh = new AppRefreshChain(request, target, grant, started + grant.durationMs)
      event = refresh
      let settled = new Promise<void>((resolve) => { refresh.settled = resolve })
      try {
        await this.acquireActor(target.appId, target.program, target.options, null, refresh)
      } catch (error) {
        this.closeWidgetChain(refresh)
        await settled
        throw error as Error
      }
      await settled
      return
    }
  }

  postRefresh(handle: ActorHandle, source: 'APP'): AdmissionResult {
    let lease = this.liveLease(handle)
    if (lease === null) { return this.rejected(handle) }
    if (source !== 'APP') { return { status: 'REJECTED', reason: 'INVALID_SOURCE' } }
    let entry = new MailboxEntry('APP_RESUME', lease)
    entry.critical = true
    return this.admit(lease.record!, entry, false)
  }

  requestView(handle: ActorHandle): AdmissionResult {
    let lease = this.activeLease(handle)
    if (lease === null) { return this.rejected(handle) }
    if (!lease.record!.transitioning && !lease.record!.starting &&
        (!lease.record!.initialized || !lease.record!.actor!.ready())) {
      return { status: 'REJECTED', reason: 'ACTOR_NOT_READY' }
    }
    let entry = new MailboxEntry('VIEW', lease)
    entry.coalescing = true
    entry.key = 'view'
    return this.admit(lease.record!, entry, false)
  }

  requestDraw(handle: ActorHandle, draws: DrawRequest[]): AdmissionResult {
    let lease = this.activeLease(handle)
    if (lease === null) { return this.rejected(handle) }
    if (!lease.record!.transitioning && !lease.record!.starting &&
        (!lease.record!.initialized || !lease.record!.actor!.ready())) {
      return { status: 'REJECTED', reason: 'ACTOR_NOT_READY' }
    }
    let record = lease.record!
    if (draws.length === 0) { return { status: 'ACCEPTED' } }
    let unique: Map<string, DrawRequest> = new Map<string, DrawRequest>()
    for (let draw of this.copyDraws(draws)) { unique.set(this.drawKey(draw), draw) }
    let index: Map<string, MailboxEntry> = new Map<string, MailboxEntry>()
    for (let candidate of record.mailbox) {
      if (candidate.kind === 'DRAW' && candidate.lease === lease && candidate.segment === record.segment) {
        for (let prior of candidate.draws) { index.set(this.drawKey(prior), candidate) }
      }
    }
    let missing: DrawRequest[] = []
    let touched: Set<MailboxEntry> = new Set<MailboxEntry>()
    unique.forEach((draw: DrawRequest) => {
      let match = index.get(this.drawKey(draw))
      if (match === undefined) { missing.push(draw) }
      else { touched.add(match) }
    })
    if (!this.capacity(record, false, missing.length > 0 ? 1 : 0)) { return { status: 'BACKPRESSURE' } }
    touched.forEach((entry: MailboxEntry) => {
      for (let index = 0; index < entry.draws.length; index++) {
        let replacement = unique.get(this.drawKey(entry.draws[index]))
        if (replacement !== undefined) { entry.draws[index] = replacement }
      }
      entry.admissions++
      entry.lease.pending++
    })
    if (missing.length > 0) {
      let entry = new MailboxEntry('DRAW', lease)
      entry.coalescing = true
      entry.key = 'batch'
      entry.draws = missing
      this.enqueueEvent(record, entry, false)
    }
    this.kick(record)
    if (missing.length === 0) { return { status: 'COALESCED' } }
    return { status: 'ACCEPTED' }
  }

  postEffectResult(handle: ActorHandle, effectId: number, text: string): AdmissionResult {
    let lease = this.liveLease(handle)
    if (lease === null) { return this.rejected(handle) }
    let effect = lease.record!.effects.get(effectId)
    if (effect === undefined || effect.leaseId !== handle.leaseId || effect.admitted) {
      return { status: 'REJECTED', reason: 'STALE_EFFECT' }
    }
    let entry = new MailboxEntry('EFFECT_RESULT', lease)
    entry.critical = true
    entry.effectId = effectId
    entry.text = text
    return this.admit(lease.record!, entry, true)
  }

  committedState(appId: string): StateSnapshot | null | undefined {
    let record = this.registry.get(appId)
    if (record === undefined || record.options.mode !== 'LIVE_PERSISTENT' && !record.transitioning) {
      return undefined
    }
    if (this.disposed || record.destroyed || record.fenced || record.closing || record.starting ||
        record.transitioning || !record.initialized || record.retiring !== null || record.actor === null ||
        record.appId !== appId || record.options.mode !== 'LIVE_PERSISTENT' || record.options.persistKey !== appId) {
      return null
    }
    let actor = record.actor!
    let fence = this.publicationFence(record)
    let stamp = record.program.stamp
    let revision = record.stateRevision
    try {
      this.assertRecordAdmission(record)
      if (actor.committedState === undefined) { return null }
      let snapshot = actor.committedState!()
      if (snapshot === null || this.disposed || record.destroyed || record.fenced || record.closing ||
          record.starting || record.transitioning || !record.initialized || record.retiring !== null ||
          this.registry.get(appId) !== record || !this.records.has(record) || record.options.persistKey !== appId ||
          record.program.stamp !== stamp || record.stateRevision !== revision ||
          fence.incarnation !== record.actor || fence.appId !== record.appId ||
          fence.runtimeMode !== record.options.mode || fence.vmGeneration !== record.vmGeneration ||
          snapshot.identity.appId !== appId || snapshot.identity.stamp !== stamp ||
          snapshot.version.vmGeneration !== fence.vmGeneration || snapshot.version.revision !== revision ||
          !publicationCounter(snapshot.version.vmGeneration) || !publicationCounter(snapshot.version.revision)) {
        return null
      }
      this.assertRecordAdmission(record)
      return snapshot
    } catch (_error) { return null }
  }

  requestSnapshot(handle: ActorHandle): Promise<string> {
    let lease = this.liveLease(handle)
    if (lease === null) { return Promise.reject(new HostOperationFailure('INVALID_HANDLE')) }
    let entry = new MailboxEntry('SNAPSHOT', lease)
    let promise = new Promise<string>((resolve, reject) => {
      entry.resolveSnapshot = resolve
      entry.reject = reject
    })
    this.control(lease.record!, entry)
    return promise
  }

  checkpointBackground(): Promise<void> {
    if (this.disposed) { return Promise.resolve() }
    let checkpoints: Promise<void>[] = []
    let failure: Error | null = null
    this.records.forEach((record: ActorRecord): void => {
      if (record.destroyed || record.fenced) { return }
      try { this.assertRecordAdmission(record) }
      catch (error) { if (failure === null) { failure = error as Error }; return }
      let handle: ActorHandle = { appId: record.appId, vmGeneration: record.vmGeneration, leaseId: '' }
      let entry = new MailboxEntry('BACKGROUND', new HostLease(handle, record))
      entry.checkpointOwner = this.publicationFence(record)
      let checkpoint = new Promise<void>((resolve, reject) => {
        entry.resolveVoid = resolve
        entry.reject = reject
      })
      checkpoints.push(checkpoint.catch((error: Error): void => {
        if (failure === null) { failure = error }
      }))
      this.control(record, entry)
    })
    return Promise.all(checkpoints).then((): void => {
      if (failure !== null) { throw failure }
    })
  }

  notifyEdits(handle: ActorHandle, pending: boolean): void {
    let lease = this.activeLease(handle)
    if (lease !== null) { lease.editsPending = pending }
  }

  dispose(): Promise<void> {
    if (this.disposePromise !== null) { return this.disposePromise! }
    this.disposed = true
    this.appRefreshPending.forEach((request: AppRefreshRequest): void => {
      if (request.cancelWait !== null) { request.cancelWait(); request.cancelWait = null }
    })
    if (this.drainTimer !== -1) { clearTimeout(this.drainTimer); this.drainTimer = -1 }
    this.ready = []
    let promise = new Promise<void>((resolve, reject) => {
      this.disposeResolve = resolve
      this.disposeReject = reject
    })
    this.disposePromise = promise
    this.pending++
    let cleanups: Promise<void>[] = []
    let failed = (error: Error): void => {
      if (this.disposeFailure === null) { this.disposeFailure = error }
    }
    Array.from(this.records).forEach((record: ActorRecord): void => {
      record.actor!.cancel()
      this.discard(record, () => true, 'ACTOR_NOT_READY')
      if (record.current === null) {
        let cleanup = attempt<void>(() => this.destroyRecord(record), failed)
        if (cleanup instanceof Promise) { cleanups.push(cleanup.catch(failed)) }
      } else if (record.idleTimer !== -1) { clearTimeout(record.idleTimer); record.idleTimer = -1 }
    })
    this.leases.clear()
    Promise.all(cleanups).then(() => {
      this.pending--
      this.settleIdle()
    })
    return promise
  }

  private copyProgram(program: ProgramRef): ProgramRef {
    return { vbc2: program.vbc2, stamp: program.stamp }
  }

  private copyOptions(options: AcquireOptions): AcquireOptions {
    return { mode: options.mode, persistKey: options.mode === 'LIVE_PERSISTENT' ? options.persistKey : '',
      seedState: options.mode === 'PREVIEW' ? '' : options.seedState }
  }

  private drawKey(draw: DrawRequest): string {
    return draw.surfaceRevision.toString() + ':' + draw.nodeId.toString()
  }

  private copyDraws(draws: DrawRequest[]): DrawRequest[] {
    return draws.map((draw: DrawRequest): DrawRequest => ({ nodeId: draw.nodeId, entry: draw.entry,
      surfaceRevision: draw.surfaceRevision }))
  }

  private identity(options: AcquireOptions, current: ActorRecord | null): string {
    if (options.mode === 'LIVE_PERSISTENT') {
      if (options.persistKey.length === 0) { throw new HostOperationFailure('APP_ID_CONFLICT') }
      return options.persistKey
    }
    if (options.mode !== 'PREVIEW' && options.mode !== 'LIVE_EPHEMERAL') {
      throw new HostOperationFailure('ACTOR_NOT_READY')
    }
    if (current !== null && current.options.mode === options.mode) { return current.appId }
    let identity = ''
    do {
      identity = (options.mode === 'PREVIEW' ? 'preview:' : 'live:') + (++this.nextIdentity).toString()
    } while (this.registry.has(identity))
    return identity
  }

  private compatible(record: ActorRecord, program: ProgramRef, options: AcquireOptions): boolean {
    return record.program.stamp === program.stamp && record.options.mode === options.mode &&
      record.options.persistKey === options.persistKey
  }

  private createLease(record: ActorRecord): HostLease {
    let handle: ActorHandle = { appId: record.appId, vmGeneration: record.vmGeneration,
      leaseId: 'lease:' + (++this.nextLease).toString() }
    let lease = new HostLease(handle, record)
    record.leases.set(handle.leaseId, lease)
    this.leases.set(handle.leaseId, lease)
    return lease
  }

  private matches(lease: HostLease, handle: ActorHandle): boolean {
    return lease.handle === handle && lease.handle.appId === handle.appId &&
      lease.handle.vmGeneration === handle.vmGeneration && lease.handle.leaseId === handle.leaseId
  }

  private assertRecordAdmission(record: ActorRecord): void {
    if (record.options.mode === 'LIVE_PERSISTENT') { store.assertStateAdmission(record.options.persistKey) }
  }

  private activeLease(handle: ActorHandle): HostLease | null {
    if (this.disposed) { return null }
    let lease = this.leases.get(handle.leaseId)
    if (lease === undefined || lease.state !== 'ACTIVE' || !this.matches(lease, handle) ||
        lease.record === null || lease.record.destroyed || lease.record.fenced ||
        (!lease.record.transitioning &&
          (lease.record.appId !== handle.appId || lease.record.vmGeneration !== handle.vmGeneration))) { return null }
    try { this.assertRecordAdmission(lease.record) } catch (_) { return null }
    return lease
  }

  private liveLease(handle: ActorHandle): HostLease | null {
    let lease = this.activeLease(handle)
    if (lease === null || (!lease.record!.transitioning && !lease.record!.starting &&
        (!lease.record!.initialized || !lease.record!.actor!.ready())) ||
        lease.record!.options.mode === 'PREVIEW') { return null }
    return lease
  }

  private rejected(handle: ActorHandle): AdmissionResult {
    if (this.disposed) { return { status: 'REJECTED', reason: 'DISPOSED' } }
    let lease = this.activeLease(handle)
    if (lease === null) { return { status: 'REJECTED', reason: 'INVALID_HANDLE' } }
    if (lease.record!.options.mode === 'PREVIEW') { return { status: 'REJECTED', reason: 'PREVIEW' } }
    return { status: 'REJECTED', reason: 'ACTOR_NOT_READY' }
  }

  private validScene(scene: SceneEventPayload | undefined): boolean {
    if (scene === undefined || scene === null || typeof scene !== 'object' ||
        typeof scene.kind !== 'string' || typeof scene.body !== 'string' || typeof scene.other !== 'string' ||
        typeof scene.x !== 'number' || !Number.isFinite(scene.x) ||
        typeof scene.y !== 'number' || !Number.isFinite(scene.y) ||
        typeof scene.z !== 'number' || !Number.isFinite(scene.z) ||
        typeof scene.speed !== 'number' || !Number.isFinite(scene.speed) ||
        !Array.isArray(scene.bodies) || !Array.isArray(scene.values)) { return false }
    for (let body of scene.bodies) { if (typeof body !== 'string') { return false } }
    for (let value of scene.values) {
      if (typeof value !== 'number' || !Number.isFinite(value)) { return false }
    }
    if (scene.dir !== undefined) {
      if (!Array.isArray(scene.dir)) { return false }
      for (let value of scene.dir) {
        if (typeof value !== 'number' || !Number.isFinite(value)) { return false }
      }
    }
    return true
  }

  private validPayload(payload: InputPayload): boolean {
    if (payload === null || payload === undefined ||
        (payload.scene !== undefined && !this.validScene(payload.scene))) { return false }
    if (payload.kind === 'SCENE') { return this.validScene(payload.scene) }
    return payload.kind === 'NONE' || payload.kind === 'NUMBER' || payload.kind === 'STRING' ||
      payload.kind === 'BOOLEAN' || payload.kind === 'POINTER'
  }

  private payload(payload: InputPayload): RuntimeValue {
    switch (payload.kind) {
      case 'NUMBER': return new VeraNumberValue(payload.num)
      case 'STRING': return new VeraStringValue(payload.str)
      case 'BOOLEAN': return new VeraBooleanValue(payload.bool)
      case 'POINTER': return pointerValue(payload.phase, payload.id, payload.x, payload.y)
      case 'SCENE': {
        let scene = payload.scene!
        return sceneEventValue(scene.kind, scene.body, scene.other, scene.x, scene.y, scene.z,
          scene.speed, scene.bodies, scene.values, scene.dir === undefined ? [0, 0, 0] : scene.dir)
      }
      default: return new VeraNumberValue(0)
    }
  }

  private lifecycle(record: ActorRecord, entry: MailboxEntry): Promise<ActorHandle> {
    try {
      if (record.fenced) { throw new HostOperationFailure('ACTOR_NOT_READY') }
      if (entry.options!.mode === 'LIVE_PERSISTENT') { store.assertStateAdmission(entry.options!.persistKey) }
    } catch (error) { return Promise.reject(error as Error) }
    let promise = new Promise<ActorHandle>((resolve, reject) => {
      entry.resolveHandle = resolve
      entry.reject = reject
    })
    this.control(record, entry)
    return promise
  }

  private control(record: ActorRecord, entry: MailboxEntry): void {
    record.segment++
    entry.segment = record.segment
    record.mailbox.push(entry)
    record.segment++
    this.kick(record)
  }

  private capacity(record: ActorRecord, critical: boolean, slots: number = 1): boolean {
    if (slots === 0 || (record.eventSlots + slots <= 256 &&
        (critical || record.noncriticalSlots + slots <= 240))) { return true }
    if (critical) { record.blockedCritical = true } else { record.blockedNoncritical = true }
    return false
  }

  private admit(record: ActorRecord, entry: MailboxEntry, ordered: boolean): AdmissionResult {
    if (entry.coalescing) {
      let prior = record.mailbox.find((candidate: MailboxEntry): boolean => candidate.coalescing &&
        candidate.kind === entry.kind && candidate.key === entry.key &&
        candidate.lease === entry.lease && candidate.segment === record.segment)
      if (prior !== undefined) {
        if (entry.kind === 'TICK') {
          prior.tick = { tickerId: entry.tick!.tickerId, action: entry.tick!.action,
            elapsed: prior.tick!.elapsed + entry.tick!.elapsed }
        } else if (entry.kind === 'SURFACE_FRAME') {
          prior.surface = { elapsed: Math.min(100, prior.surface!.elapsed + entry.surface!.elapsed),
            actions: entry.surface!.actions, draws: entry.surface!.draws,
            loopStartedAt: entry.surface!.loopStartedAt !== undefined
              ? entry.surface!.loopStartedAt : prior.surface!.loopStartedAt,
            worldOnly: entry.surface!.worldOnly, worldStopping: entry.surface!.worldStopping }
        } else if (entry.kind === 'MOVE') {
          prior.input = entry.input
        }
        prior.admissions++
        entry.lease.pending++
        return { status: 'COALESCED' }
      }
    }
    if (!this.capacity(record, entry.critical)) { return { status: 'BACKPRESSURE' } }
    this.enqueueEvent(record, entry, ordered)
    let result: AdmissionResult = { status: 'ACCEPTED', inputSeq: entry.inputSeq }
    this.kick(record)
    return result
  }

  private enqueueEvent(record: ActorRecord, entry: MailboxEntry, ordered: boolean): void {
    entry.event = true
    entry.admissions++
    entry.lease.pending++
    if (!entry.coalescing) { record.segment++ }
    entry.segment = record.segment
    if (ordered) { entry.inputSeq = ++record.inputSeq }
    if (entry.kind === 'EFFECT_RESULT') { record.effects.get(entry.effectId)!.admitted = true }
    record.eventSlots++
    if (!entry.critical) { record.noncriticalSlots++ }
    record.mailbox.push(entry)
    if (!entry.coalescing) { record.segment++ }
  }

  private kick(record: ActorRecord): void {
    if (this.disposed || record.destroyed) { return }
    if (record.current === null && record.mailbox.length > 0 && !record.scheduled) {
      record.scheduled = true
      this.ready.push(record)
    }
    if (!this.draining && this.drainTimer === -1) { this.drain() }
  }

  private drain(): void {
    if (this.draining || this.disposed) { return }
    this.draining = true
    let started = this.now()
    let turns = 0
    try {
      while (!this.disposed && this.ready.length > 0) {
        let record = this.ready.shift()!
        record.scheduled = false
        if (record.destroyed || record.current !== null || record.mailbox.length === 0) { continue }
        let entry = record.mailbox.shift()!
        this.freeSlot(record, entry)
        record.current = entry
        record.turnFailed = false
        record.reportedErrors.clear()
        record.readKind = ''
        this.pending++
        let turn = attempt<void>(() => this.runTurn(record, entry),
          (error: Error): void => { this.failTurn(record, entry, error) })
        let result = chain(turn, () => this.awaitFrames(record))
        if (result instanceof Promise) {
          result.then(() => this.finishTurn(record, entry),
            (error: Error) => {
              this.failTurn(record, entry, error)
              this.finishTurn(record, entry)
            })
        } else { this.finishTurn(record, entry) }
        turns++
        if (this.now() - started >= 8 || turns >= 256) { break }
      }
    } finally {
      this.draining = false
      if (!this.disposed && this.ready.length > 0 && this.drainTimer === -1) {
        this.drainTimer = setTimeout(() => {
          this.drainTimer = -1
          this.drain()
        }, 0)
      }
      this.settleIdle()
    }
  }

  private failTurn(record: ActorRecord, entry: MailboxEntry, error: Error): void {
    if (entry.kind === 'BACKGROUND') { this.report(record, 'state', error.message) }
    if (entry.reject !== null) { entry.reject!(error) }
    else {
      this.report(record, error instanceof AppActorTurnError ? error.kind : this.turnKind(entry), error.message)
    }
  }

  private finishTurn(record: ActorRecord, entry: MailboxEntry): void {
    this.complete(entry)
    record.current = null
    this.pending--
    if (this.disposed) { this.destroyRecord(record) }
    else {
      this.writable(record)
      this.kick(record)
    }
    this.settleRecord(record)
    this.settleIdle()
  }

  private awaitFrames(record: ActorRecord): void | Promise<void> {
    if (record.frames.length === 0) { return }
    let frames = record.frames
    record.frames = []
    return Promise.all(frames).then(() => this.awaitFrames(record))
  }

  private freeSlot(record: ActorRecord, entry: MailboxEntry): void {
    if (!entry.event) { return }
    record.eventSlots--
    if (!entry.critical) { record.noncriticalSlots-- }
  }

  private complete(entry: MailboxEntry): void {
    entry.lease.pending -= entry.admissions
    entry.admissions = 0
    let lease = entry.lease
    let widget = lease.widget
    if (widget !== null && lease.pending === 0) {
      this.closeWidgetChain(widget)
      if (lease.record !== null) { this.removeLease(lease.record, lease) }
    }
  }

  private writable(record: ActorRecord): void {
    if (record.destroyed || record.fenced || record.subscriber === null || record.leases.size === 0) { return }
    let available = false
    if (record.blockedCritical && record.eventSlots < 256) {
      record.blockedCritical = false
      available = true
    }
    if (record.blockedNoncritical && record.eventSlots < 256 && record.noncriticalSlots < 240) {
      record.blockedNoncritical = false
      available = true
    }
    if (available) { this.safe(() => record.subscriber!.onMailboxWritable()) }
  }

  private validEntry(record: ActorRecord, entry: MailboxEntry): boolean {
    return !record.destroyed && entry.lease.record === record && entry.lease.state !== 'RELEASED' &&
      (entry.kind === 'RELEASE' || this.matches(entry.lease, entry.handle) &&
        record.appId === entry.handle.appId && record.vmGeneration === entry.handle.vmGeneration)
  }

  private ownsCheckpoint(record: ActorRecord, entry: MailboxEntry): boolean {
    let owner = entry.checkpointOwner
    return !record.destroyed && owner !== null && owner!.incarnation === record.actor &&
      owner!.appId === record.appId && owner!.runtimeMode === record.options.mode &&
      owner!.vmGeneration === record.vmGeneration
  }

  private widgetAlive(record: ActorRecord, entry: MailboxEntry): boolean {
    let widget = entry.lease.widget
    return widget !== null && this.widgetActive(widget) && !this.disposed && !record.fenced &&
      this.validEntry(record, entry)
  }

  private initializingUiLease(record: ActorRecord, entry: MailboxEntry): HostLease | null {
    if (entry.kind !== 'INITIALIZE' || entry.lease.widget === null || record.subscriber === null) { return null }
    let acquire = record.mailbox.find((queued: MailboxEntry): boolean => queued.kind === 'ACQUIRE' &&
      queued.lease.ui && queued.lease.state === 'PENDING' && this.validEntry(record, queued))
    return acquire === undefined ? null : acquire.lease
  }

  private startupAlive(record: ActorRecord, entry: MailboxEntry): boolean {
    let widget = entry.lease.widget
    let eligible = !(widget instanceof AppRefreshChain) || entry.kind !== 'INITIALIZE' && entry.kind !== 'ACQUIRE' ||
      widget.current()
    let allowed = widget === null || eligible && this.widgetActive(widget) || this.initializingUiLease(record, entry) !== null
    return allowed && !this.disposed && !record.fenced && this.validEntry(record, entry)
  }

  private isWidgetCommitUncertain(reason: string): boolean {
    return reason === 'COMMIT_UNCERTAIN' || reason === 'STATE_COMMIT_UNCERTAIN' ||
      reason.startsWith('STATE_COMMIT_UNCERTAIN at ')
  }

  private widgetDiagnostic(widget: WidgetEventChain, outcome: 'executed' | 'stale' | 'rejected' | 'failed',
       reason: string, settle?: WidgetSettleResult, delivery?: WidgetSourceDeliveryResult): void {
    if (reason === 'EXPIRED') { this.expireWidgetChain(widget); return }
    if (widget instanceof AppRefreshChain) {
      if (outcome === 'failed') { this.safe(() => console.warn('VERA-FORM APP refresh failed: ' + reason)) }
      return
    }
    if (!(widget instanceof WidgetActionChain)) { return }
    let active = this.widgetActive(widget)
    if (outcome === 'failed' && this.isWidgetCommitUncertain(reason)) {
      if (widget.closed || widget.commitUncertainReported) { return }
      widget.commitUncertainReported = true
      reason = 'COMMIT_UNCERTAIN'
    } else if (!active) { return }
    this.safe(() => widget.dependencies.diagnostic({ action: widget.action, outcome: outcome,
      reason: reason, settle: settle, delivery: delivery }))
  }

  private async widgetResponse(record: ActorRecord, entry: MailboxEntry,
      response: 'touch' | 'committed' | 'stale'): Promise<WidgetSourceDeliveryResult | undefined> {
    let widget = entry.lease.widget
    if (!(widget instanceof WidgetActionChain) || !this.widgetAlive(record, entry)) { return undefined }
    try {
      return await widget.dependencies.respond(widget.action.formId, response,
        (): boolean => this.widgetAlive(record, entry), widget.hold)
    } catch (_) {
      return this.widgetAlive(record, entry) ? 'failed' : 'superseded'
    }
  }

  private enqueueContinuation(record: ActorRecord, entry: MailboxEntry): void {
    entry.critical = true
    if (entry.kind === 'WIDGET_SETTLE') {
      let prior = record.mailbox.find((candidate: MailboxEntry): boolean => candidate.kind === 'WIDGET_SETTLE')
      if (prior !== undefined) {
        prior.afterRevision = entry.afterRevision
        return
      }
    }
    this.enqueueEvent(record, entry, false)
    this.kick(record)
  }

  private async widgetCommitted(record: ActorRecord, entry: MailboxEntry, result: WidgetActorResult): Promise<void> {
    let widget = entry.lease.widget!
    if (widget.failed || !this.widgetAlive(record, entry)) { return }
    if (result.effects > 0) {
      if (widget.effect === null) { throw new Error('EFFECT_UNAVAILABLE') }
      let continuation = new MailboxEntry('WIDGET_EFFECT', entry.lease)
      this.enqueueContinuation(record, continuation)
    } else if (result.settlePending) {
      let continuation = new MailboxEntry('WIDGET_SETTLE', entry.lease)
      continuation.afterRevision = result.revision
      this.enqueueContinuation(record, continuation)
    } else {
      let delivery = await this.widgetResponse(record, entry, 'committed')
      this.widgetDiagnostic(widget, 'executed', '', undefined, delivery)
    }
  }

  private async runWidgetEntry(record: ActorRecord, entry: MailboxEntry): Promise<void> {
    let widget = entry.lease.widget
    if (!(widget instanceof WidgetActionChain)) { return }
    let dependencies = widget.dependencies
    let action = widget.action
    let actor = record.actor!
    try {
      if (!this.widgetAlive(record, entry)) { throw new WidgetActionValidationError('EXPIRED') }
      if (!actor.ready() || record.options.mode !== 'LIVE_PERSISTENT') {
        throw new WidgetActionValidationError('ACTOR_UNAVAILABLE')
      }
      if (entry.kind === 'WIDGET_SETTLE') {
        let started = this.now()
        let settle: WidgetSettleResult
        let reason = ''
        try {
          settle = await actor.runSettleTurn!(entry.afterRevision,
            Math.min(dependencies.settleDeadlineMs, Math.max(0, widget.deadline - this.now())), (): void => {
              if (!this.widgetAlive(record, entry)) { throw new WidgetActionValidationError('EXPIRED') }
            })
        } catch (error) {
          let code = error instanceof AppActorTurnError ? error.code : (error as Error)?.message ?? ''
          if (this.isWidgetCommitUncertain(code)) { throw error as Error }
          if (!this.widgetAlive(record, entry)) { throw new WidgetActionValidationError('EXPIRED') }
          if (!actor.ready() || (this.committedState(record.appId) ?? null) === null) { throw error as Error }
          settle = { revision: this.committedState(record.appId)!.version.revision,
            outcome: 'left', steps: 0, work: 0, durationMs: this.now() - started }
          reason = 'SETTLE_FAILED'
        }
        if (!this.widgetAlive(record, entry)) { throw new WidgetActionValidationError('EXPIRED') }
        if (!actor.ready() || (this.committedState(record.appId) ?? null) === null) {
          throw new Error('COMMIT_UNCERTAIN')
        }
        let delivery = await this.widgetResponse(record, entry, 'committed')
        this.widgetDiagnostic(widget, 'executed', reason, settle, delivery)
        return
      }
      let checkDeadline = (): void => {
        if (!this.widgetAlive(record, entry)) { throw new WidgetActionValidationError('EXPIRED') }
      }
      if (entry.kind === 'WIDGET_EFFECT') {
        let text = await widget.effect!
        widget.effect = null
        checkDeadline()
        let call: AppActorTurnCall = { entry: widget.effectHandler, args: [new VeraStringValue(text)], useState: true }
        let result = await actor.runWidgetEffectResult!([call], checkDeadline, checkDeadline)
        await this.widgetCommitted(record, entry, result)
        return
      }
      let current = await dependencies.refreshTarget(action)
      if (!this.widgetAlive(record, entry)) { throw new WidgetActionValidationError('EXPIRED') }
      if (!current) { throw new WidgetActionValidationError('TARGET_MISMATCH', true) }
      validateWidgetSource(action, this.committedState(record.appId) ?? null)
      let frame: LiveFrame | null
      try { frame = await dependencies.prepareFrame(action) }
      catch (error) {
        if (error instanceof WidgetFrameError && error.result === 'OVERRUN') {
          throw new WidgetActionValidationError('PREP_OVERRUN')
        }
        throw error as Error
      }
      if (!this.widgetAlive(record, entry)) { throw new WidgetActionValidationError('EXPIRED') }
      let validateTarget = (): void => {
        if (!dependencies.targetCurrent(action)) { throw new WidgetActionValidationError('TARGET_MISMATCH', true) }
        validateWidgetSource(action, this.committedState(record.appId) ?? null)
      }
      let validate = (): void => {
        checkDeadline()
        validateTarget()
      }
      validateTarget()
      if (frame === null) { throw new WidgetActionValidationError('PREP_UNAVAILABLE') }
      let calls = validateWidgetDescriptor(action, frame, this.committedState(record.appId)!)
      if (calls.length === 0) {
        let delivery = await this.widgetResponse(record, entry, 'touch')
        this.widgetDiagnostic(widget, 'executed', '', undefined, delivery)
        return
      }
      let result = await actor.runWidgetAction!(calls, validate, checkDeadline)
      if (result.revision <= action.sourceVersion.revision) { throw new Error('COMMIT_UNCERTAIN') }
      await this.widgetCommitted(record, entry, result)
    } catch (error) {
      let alive = this.widgetAlive(record, entry)
      let code = error instanceof AppActorTurnError ? error.code : (error as Error)?.message ?? ''
      if (this.isWidgetCommitUncertain(code)) {
        if (alive || widget.expired) { this.widgetDiagnostic(widget, 'failed', 'COMMIT_UNCERTAIN') }
        return
      }
      if (!alive || widget.failed) { return }
      if (error instanceof WidgetActionValidationError) {
        let delivery = error.stale || error.reason === 'PREP_OVERRUN' ?
          await this.widgetResponse(record, entry, 'stale') : undefined
        this.widgetDiagnostic(widget, error.stale ? 'stale' : 'rejected', error.reason, undefined, delivery)
      } else {
        this.widgetDiagnostic(widget, 'failed', code)
      }
    }
  }

  private async runAppRefreshEntry(record: ActorRecord, entry: MailboxEntry, refresh: AppRefreshChain): Promise<void> {
    let actor = record.actor!
    let checkDeadline = (): void => {
      if (!this.widgetAlive(record, entry) || this.now() >= refresh.effectDeadline) {
        throw new WidgetActionValidationError('EXPIRED')
      }
    }
    try {
      checkDeadline()
      if (entry.kind === 'WIDGET_EFFECT') {
        let text = await refresh.effect!
        refresh.effect = null
        if (this.now() >= refresh.effectDeadline || !this.widgetAlive(record, entry)) { return }
        let call: AppActorTurnCall = { entry: refresh.effectHandler, args: [new VeraStringValue(text)], useState: true }
        let result = await actor.runWidgetEffectResult!([call], checkDeadline, checkDeadline)
        if (result.effects > 0) { this.enqueueContinuation(record, new MailboxEntry('WIDGET_EFFECT', entry.lease)) }
      } else {
        if (!actor.hasWidgetRefresh?.() || !this.appRefreshAdmitted(refresh.request) || !refresh.current()) { return }
        let validate = (): void => {
          checkDeadline()
          if (!refresh.current()) { throw new WidgetActionValidationError('TARGET_MISMATCH') }
        }
        let call: AppActorTurnCall = { entry: 'widgetRefresh', args: [], useState: true }
        let result = await actor.runWidgetAction!([call], validate, validate)
        refresh.completed = true
        if (result.effects > 0 && refresh.effect !== null) {
          this.enqueueContinuation(record, new MailboxEntry('WIDGET_EFFECT', entry.lease))
        }
      }
    } catch (error) {
      if (!refresh.failed && !(error instanceof WidgetActionValidationError)) { this.appRefreshFailure(record, (error as Error).message) }
    }
  }

  private appRefreshFailure(record: ActorRecord, reason: string): void {
    StageTrace.emit(record, 'APP_REFRESH_FAILED', { reason: reason })
    this.safe(() => console.warn('VERA-FORM APP refresh failed: ' + reason))
  }

  private runTurn(record: ActorRecord, entry: MailboxEntry): void | Promise<void> {
    if (entry.kind === 'INITIALIZE' || entry.kind === 'ACQUIRE' || entry.kind === 'PROMOTE' || entry.kind === 'REPLACE') {
      if (record.fenced) { throw new HostOperationFailure('ACTOR_NOT_READY') }
      this.assertRecordAdmission(record)
      if (entry.options !== null && entry.options.mode === 'LIVE_PERSISTENT') {
        store.assertStateAdmission(entry.options.persistKey)
      }
    }
    if (entry.kind === 'BACKGROUND') {
      if (record.fenced || !this.ownsCheckpoint(record, entry)) {
        throw new HostOperationFailure('ACTOR_NOT_READY')
      }
      if (record.options.mode !== 'LIVE_PERSISTENT') { entry.resolveVoid!(); return }
      let actor = record.actor!
      if (!record.initialized || !actor.ready()) { throw new HostOperationFailure('ACTOR_NOT_READY') }
      if (actor.checkpointBackground === undefined) {
        return chain(actor.worldSave(this.now(), false, true), (result: string): void => {
          if (result === 'ERROR') { throw new Error('BACKGROUND_CHECKPOINT_FAILED') }
          entry.resolveVoid!()
        })
      }
      return chain(actor.checkpointBackground!(this.now()), (checkpoint: AppActorCheckpoint): void => {
        record.checkpoints++
        this.pending++
        checkpoint.completion.then((result: string): void => {
          if (result === 'ERROR') { throw new Error('BACKGROUND_CHECKPOINT_FAILED') }
          entry.resolveVoid!()
        }).catch((error: Error): void => {
          if (this.ownsCheckpoint(record, entry)) {
            this.report(record, 'state', error.message)
          }
          entry.reject!(error)
        }).finally((): void => {
          record.checkpoints--
          this.pending--
          this.settleRecord(record)
          this.settleIdle()
        })
      })
    }
    if (!this.validEntry(record, entry)) {
      if ((entry.kind === 'INITIALIZE' || entry.kind === 'ACQUIRE') && entry.lease.record === record) {
        this.removeLease(record, entry.lease)
      }
      throw new HostOperationFailure('INVALID_HANDLE')
    }
    if (entry.kind === 'INITIALIZE' || entry.kind === 'ACQUIRE') {
      return this.activate(record, entry)
    }
    if (entry.kind === 'RELEASE') {
      return this.finishRelease(record, entry)
    }
    if (entry.kind === 'PROMOTE' || entry.kind === 'REPLACE') {
      if (record.fenced) { throw new HostOperationFailure('ACTOR_NOT_READY') }
      return this.changeRuntime(record, entry)
    }
    let event = entry.lease.widget
    if (event instanceof AppRefreshChain) { return this.runAppRefreshEntry(record, entry, event) }
    if (event !== null) { return this.runWidgetEntry(record, entry) }
    if (!record.initialized || !record.actor!.ready()) { throw new HostOperationFailure('ACTOR_NOT_READY') }
    let actor = record.actor!
    switch (entry.kind) {
      case 'SNAPSHOT':
        return chain(actor.snapshot(), (encoded: string): void => {
          if (this.disposed || !this.validEntry(record, entry)) {
            throw new HostOperationFailure('ACTOR_NOT_READY')
          }
          entry.resolveSnapshot!(encoded)
        })
      case 'INPUT':
        return actor.dispatch(entry.input!.action, this.payload(entry.input!.payload), entry.input!.persist,
          entry.input!.kind, entry.input!.skipIfSame || false)
      case 'TICK':
        return actor.dispatch(entry.tick!.action, new VeraNumberValue(entry.tick!.elapsed), true, 'TICK')
      case 'EFFECT_RESULT': {
        let effect = record.effects.get(entry.effectId)
        record.effects.delete(entry.effectId)
        if (effect === undefined) { return }
        StageTrace.emit(record, 'EFFECT_RESULT', { id: entry.effectId, resultHandler: effect.handler,
          generation: entry.handle.vmGeneration,
          outcome: entry.text.startsWith('declined') ? 'DECLINED' : entry.text.startsWith('error') ? 'ERROR' : 'OK' })
        return actor.dispatch(effect.handler, new VeraStringValue(entry.text), true, 'EFFECT_RESULT')
      }
      case 'APP_RESUME':
        return actor.resume(record.options.mode !== 'LIVE_PERSISTENT')
      case 'VIEW':
        return this.render(record, false)
      case 'DRAW':
        return this.surfaceRender(record, entry.draws, false, 0)
      case 'SURFACE_FRAME': {
        let started = this.now()
        if (entry.surface!.loopStartedAt !== undefined) { actor.beginSurfaceLoop(entry.surface!.loopStartedAt!) }
        if (entry.surface!.worldOnly === true) {
          return chain(actor.worldSave(Date.now(), this.editsPending(record), entry.surface!.worldStopping === true),
            (save: string): void => {
              StageTrace.emit(record, 'SURFACE_FRAME', { actions: [], draws: [], save: save })
            })
        }
        let actions: string[] = entry.surface!.actions
        let frameDraws: DrawRequest[] = entry.surface!.draws
        return attempt<void>(() => chain(actor.frameHandlers(actions, entry.surface!.elapsed), () => {
          if (this.disposed) { return }
          return chain(this.surfaceRender(record, frameDraws, actor.viewDue(this.now()), this.now() - started), () => {
            if (record.turnFailed || this.disposed) { return }
            return chain(actor.surfaceSave(this.now(), this.editsPending(record)), (save: string): void => {
              StageTrace.emit(record, 'SURFACE_FRAME', {
                actions: actions,
                draws: frameDraws.map((draw: DrawRequest): string => draw.entry),
                save: save === 'NOT_SAVED' ? 'NOT_DUE' : save
              })
            })
          })
        }), (error: Error): void => {
          actor.clearEffects()
          this.report(record, 'frame', error.message)
        })
      }
      case 'MOVE': {
        let started = this.now()
        return attempt<void>(() => chain(actor.move(entry.input!.action, this.payload(entry.input!.payload)), () => {
          if (entry.inputSeq !== undefined) { record.appliedSeq = Math.max(record.appliedSeq, entry.inputSeq!) }
          if (this.disposed || entry.input!.draws.length === 0) { return }
          return this.surfaceRender(record, entry.input!.draws, actor.viewDue(this.now()), this.now() - started)
        }), (error: Error): void => {
          actor.clearEffects()
          this.report(record, 'move', error.message)
        })
      }
    }
  }

  private activate(record: ActorRecord, entry: MailboxEntry): void | Promise<void> {
    let frameSeq = record.frameSeq
    let snapshotSeq = record.snapshotSeq
    record.starting = true
    return attempt<void>(() => {
      if (!this.startupAlive(record, entry)) { throw new HostOperationFailure('ACTOR_NOT_READY') }
      let startup: void | Promise<void> = undefined
      if (entry.kind === 'INITIALIZE') {
        record.firstFrameFailed = false
        record.requiringFirstFrame = true
        startup = record.actor!.initialize(record.program, record.options, false,
          entry.lease.widget === null ? undefined : (): void => {
            if (!this.startupAlive(record, entry)) { throw new WidgetActionValidationError('EXPIRED') }
          })
      } else if (record.actor!.ready()) {
        if (entry.reopen) {
          record.firstFrameFailed = false
          record.requiringFirstFrame = true
          startup = record.actor!.reconcileState()
        }
        startup = chain(startup, () => {
          if (this.disposed) { throw new HostOperationFailure('ACTOR_NOT_READY') }
          return chain(this.awaitFrames(record), () => {
            if (entry.lease.widget !== null && !this.widgetAlive(record, entry)) {
              throw new WidgetActionValidationError('EXPIRED')
            }
            let snapshot = record.snapshotSeq === snapshotSeq ? record.actor!.notifyStateSnapshot() : undefined
            return chain(snapshot, () => {
              if (entry.lease.widget !== null && !this.widgetAlive(record, entry)) {
                throw new WidgetActionValidationError('EXPIRED')
              }
              if (record.frameSeq === frameSeq && !record.firstFrameFailed) { return this.render(record, false) }
            })
          })
        })
      }
      return chain(startup, () => chain(this.awaitFrames(record), () => {
        if (!this.startupAlive(record, entry) || !record.actor!.ready() || record.turnFailed ||
            record.firstFrameFailed || record.frameSeq === frameSeq) {
          throw new HostOperationFailure('ACTOR_NOT_READY')
        }
        record.initialized = true
        record.requiringFirstFrame = false
        entry.appRefresh = entry.lease.ui && (entry.kind === 'INITIALIZE' || entry.reopen)
        let refresh = entry.appRefresh ? record.actor!.runWidgetRefresh() : undefined
        return chain(refresh, (completed: boolean | void) => {
          if (completed === true && record.options.mode === 'LIVE_PERSISTENT') {
            this.appRefreshCompleted.set(record.appId.split('/')[0], this.now())
          }
          return chain(this.awaitFrames(record), () => {
            if (!this.startupAlive(record, entry) || !record.actor!.ready()) {
              throw new HostOperationFailure('ACTOR_NOT_READY')
            }
            record.starting = false
            if (entry.lease.widget !== null && entry.lease.widget!.expired) {
              this.discard(record, (queued: MailboxEntry): boolean => queued.lease === entry.lease, 'ACTOR_NOT_READY')
              entry.reject!(new HostOperationFailure('ACTOR_NOT_READY') as Error)
              return
            }
            entry.lease.state = 'ACTIVE'
            let event = entry.lease.widget
            if (event !== null && (record.actor!.runWidgetAction === undefined ||
                record.actor!.runWidgetEffectResult === undefined || event instanceof WidgetActionChain &&
                (record.actor!.runSettleTurn === undefined || record.actor!.committedState === undefined))) {
              throw new HostOperationFailure('ACTOR_NOT_READY')
            }
            entry.resolveHandle!(entry.lease.handle)
          })
        })
      }))
    }, (_: Error): void | Promise<void> => {
      record.requiringFirstFrame = false
      return chain(attempt<void>(() => this.awaitFrames(record), () => undefined), () => {
        record.starting = false
        let cleanup = entry.kind === 'INITIALIZE' ? this.destroyRecord(record) : undefined
        if (entry.kind !== 'INITIALIZE' && entry.lease.record === record) { this.removeLease(record, entry.lease) }
        return chain(cleanup, (): void => { throw new HostOperationFailure('ACTOR_NOT_READY') })
      })
    })
  }

  private changeRuntime(record: ActorRecord, entry: MailboxEntry): void | Promise<void> {
    let active = 0
    record.leases.forEach((lease: HostLease) => {
      if (lease.state === 'ACTIVE' || lease.state === 'CLOSING') { active++ }
    })
    if (active !== 1) { throw new HostOperationFailure('LEASE_CONFLICT') }
    if (!record.initialized || !record.actor!.ready()) { throw new HostOperationFailure('ACTOR_NOT_READY') }
    let options = entry.options!
    let identity = this.identity(options, record)
    let owner = this.registry.get(identity)
    if (owner !== undefined && owner !== record) { throw new HostOperationFailure('APP_ID_CONFLICT') }
    if (entry.kind === 'PROMOTE' && identity === record.appId && options.mode === record.options.mode) {
      entry.resolveHandle!(entry.lease.handle)
      return
    }
    let oldActor = record.actor!
    let oldAppId = record.appId
    let oldProgram = record.program
    let oldOptions = record.options
    let oldGeneration = record.vmGeneration
    let oldFrameSeq = record.frameSeq
    let oldAppliedSeq = record.appliedSeq
    let oldFirstFrameFailed = record.firstFrameFailed
    let oldRevision = record.stateRevision
    let oldDurable = record.durable
    let irreversible = false
    let candidateStarted = false
    let committed = false
    record.transitioning = true
    record.deliveries = []
    record.firstFrameFailed = false
    record.requiringFirstFrame = true
    this.registry.set(identity, record)
    return attempt<void>(() => {
      let prepare = oldActor.quiesce === undefined ? undefined : oldActor.quiesce!()
      prepare = chain(prepare, () => {
        if (oldOptions.mode !== 'LIVE_PERSISTENT') { return }
        return chain(oldActor.saveNow(), (saved: boolean): void => {
          if (!saved) { throw new HostOperationFailure('ACTOR_NOT_READY') }
          oldRevision = record.stateRevision
          oldDurable = record.durable
        })
      })
      let startup = chain(prepare, () => {
        if (this.disposed || record.destroyed || record.fenced) {
          throw new HostOperationFailure('ACTOR_NOT_READY')
        }
        let retirement: void | Promise<void> = undefined
        if (entry.kind === 'REPLACE' && oldOptions.mode === 'LIVE_PERSISTENT') {
          irreversible = true
          retirement = this.cleanupActor(oldActor)
        }
        return chain(retirement, () => {
          if (this.disposed || record.destroyed || record.fenced) {
            throw new HostOperationFailure('ACTOR_NOT_READY')
          }
          record.deliveries = []
          record.appId = identity
          record.options = options
          record.stateRevision = 0
          record.durable = false
          candidateStarted = true
          if (entry.kind === 'REPLACE' || options.mode !== 'LIVE_PERSISTENT') { record.vmGeneration++ }
          if (entry.kind === 'REPLACE') {
            record.retiring = oldActor
            record.program = entry.program!
            record.frameSeq = 0
            this.createActor(record)
            return record.actor!.initialize(record.program, options, false)
          }
          return record.actor!.promote(options)
        })
      })
      return chain(startup, () => {
        if (entry.kind === 'PROMOTE') { irreversible = true }
        return chain(this.awaitFrames(record), () => {
          if (this.disposed || record.destroyed || record.fenced || !record.actor!.ready() || record.turnFailed ||
              record.firstFrameFailed || record.frameSeq === (entry.kind === 'REPLACE' ? 0 : oldFrameSeq)) {
            throw new HostOperationFailure('ACTOR_NOT_READY')
          }
          record.requiringFirstFrame = false
          let deliveries = record.deliveries!
          record.deliveries = null
          let handle: ActorHandle = { appId: identity, vmGeneration: record.vmGeneration,
            leaseId: entry.lease.handle.leaseId }
          entry.lease.handle = handle
          if (entry.kind === 'REPLACE') { entry.lease.editsPending = false }
          this.discard(record, (pending: MailboxEntry): boolean => pending.kind !== 'RELEASE', 'INVALID_HANDLE')
          for (let pending of record.mailbox) {
            if (pending.kind === 'RELEASE' && pending.lease === entry.lease) { pending.handle = handle }
          }
          record.effects.clear()
          committed = true
          let publicationOwner = this.deliveryOwner(record)
          let cleanup = entry.kind === 'REPLACE' ? this.cleanupActor(oldActor) : undefined
          return chain(cleanup, () => {
            record.retiring = null
            if (this.ownsDelivery(record, publicationOwner) && entry.lease.handle === handle &&
                publicationOwner.subscriber!.onActorHandle !== undefined) {
              this.safe(() => publicationOwner.subscriber!.onActorHandle!(handle,
                entry.kind === 'REPLACE' ? 'REPLACE' : 'PROMOTE'))
            }
            for (let delivery of deliveries) {
              if (!this.ownsDelivery(record, publicationOwner)) { break }
              this.safe(delivery)
            }
            if (!this.ownsDelivery(record, publicationOwner) || !record.actor!.ready()) {
              throw new HostOperationFailure('ACTOR_NOT_READY')
            }
            let refresh: boolean | void | Promise<boolean | void> = undefined
            if (entry.kind === 'REPLACE' ||
                (entry.kind === 'PROMOTE' && oldOptions.mode === 'PREVIEW' && options.mode !== 'PREVIEW')) {
              entry.appRefresh = true
              refresh = record.actor!.runWidgetRefresh()
            }
            return chain(refresh, (completed: boolean | void) => {
              if (completed === true && record.options.mode === 'LIVE_PERSISTENT') {
                this.appRefreshCompleted.set(record.appId.split('/')[0], this.now())
              }
              return chain(this.awaitFrames(record), () => {
                if (this.disposed || record.fenced || !record.actor!.ready()) {
                  throw new HostOperationFailure('ACTOR_NOT_READY')
                }
                if (identity !== oldAppId && this.registry.get(oldAppId) === record) { this.registry.delete(oldAppId) }
                record.transitioning = false
                entry.resolveHandle!(handle)
              })
            })
          })
        })
      })
    }, (error: Error): void | Promise<void> => {
      record.requiringFirstFrame = false
      if (committed || irreversible || candidateStarted && record.durable || !oldActor.ready() ||
          this.disposed || record.destroyed || record.fenced) {
        record.deliveries = null
        let failure = new HostOperationFailure((error as HostOperationFailure).code || 'ACTOR_NOT_READY', error, true)
        let cleanup = attempt<void>(() => this.destroyRecord(record), (cleanupError: Error): void => {
          failure.cleanupError = cleanupError
        })
        return chain(cleanup, () => chain(attempt<void>(() => this.awaitFrames(record), () => undefined), (): void => {
          record.transitioning = false
          throw failure
        }))
      }
      let candidate = record.actor!
      record.actor = oldActor
      record.retiring = candidate !== oldActor ? candidate : null
      record.appId = oldAppId
      record.program = oldProgram
      record.options = oldOptions
      record.vmGeneration = oldGeneration
      record.stateRevision = oldRevision
      record.durable = oldDurable
      record.frameSeq = oldFrameSeq
      record.appliedSeq = oldAppliedSeq
      record.firstFrameFailed = oldFirstFrameFailed
      if (!this.disposed && !record.destroyed) { this.registry.set(oldAppId, record) }
      let failure: Error | null = null
      let cleanup = attempt<void>(() => entry.kind === 'REPLACE' && candidate !== oldActor ? this.cleanupActor(candidate) :
        candidateStarted && !this.disposed ? oldActor.promote(oldOptions) : undefined, (cleanupError: Error): void => {
        failure = cleanupError
      })
      return chain(cleanup, () => chain(attempt<void>(() => this.awaitFrames(record), () => undefined), (): void | Promise<void> => {
        record.deliveries = null
        record.transitioning = false
        if (failure !== null) {
          let invalidated = new HostOperationFailure((error as HostOperationFailure).code || 'ACTOR_NOT_READY', error, true)
          invalidated.cleanupError = failure
          let destruction = attempt<void>(() => this.destroyRecord(record), (): void => undefined)
          return chain(destruction, (): void => { throw invalidated })
        }
        record.retiring = null
        if (identity !== oldAppId && this.registry.get(identity) === record) { this.registry.delete(identity) }
        throw new HostOperationFailure('ACTOR_NOT_READY')
      }))
    })
  }

  private finishRelease(record: ActorRecord, entry: MailboxEntry): void | Promise<void> {
    let last = record.leases.size === 1
    record.closing = last
    let failure: Error | null = null
    return chain(attempt<void>(() => {
      if (last && entry.saveState && record.options.mode === 'LIVE_PERSISTENT') {
        return chain(record.actor!.saveNow(), (saved: boolean): void => {
          if (!saved) { throw new HostOperationFailure('ACTOR_NOT_READY') }
        })
      }
    }, (error: Error): void => { failure = error }), () => {
      let cleanup = attempt<void>(() => this.disposed ? this.cleanupActor(record.actor!) :
        last && record.actor!.quiesce !== undefined ? record.actor!.quiesce!() : undefined, (error: Error): void => {
        if (failure === null) { failure = error }
      })
      return chain(cleanup, () => {
        let teardown = attempt<void>(() => this.disposed || last && failure !== null ?
          this.destroyRecord(record) : undefined,
          (error: Error): void => { if (failure === null) { failure = error } })
        return chain(teardown, () => {
          if (failure !== null) { this.report(record, 'state', failure!.message) }
          if (entry.lease.record === record) { this.removeLease(record, entry.lease) }
          record.closing = false
          if (failure !== null) { entry.reject!(failure!) }
          else { entry.resolveVoid!() }
        })
      })
    })
  }

  private removeLease(record: ActorRecord, lease: HostLease): void {
    lease.state = 'RELEASED'
    lease.editsPending = false
    lease.record = null
    record.leases.delete(lease.handle.leaseId)
    this.leases.delete(lease.handle.leaseId)
    this.released.set(lease.handle, true)
    if (lease.widget !== null) { this.closeWidgetChain(lease.widget) }
    let stale: number[] = []
    record.effects.forEach((effect: PendingEffect, id: number) => {
      if (effect.leaseId === lease.handle.leaseId) { stale.push(id) }
    })
    for (let id of stale) { record.effects.delete(id) }
    if (!Array.from(record.leases.values()).some((candidate: HostLease): boolean => candidate.ui)) {
      record.subscriber = null
    }
    if (record.leases.size === 0) {
      record.blockedCritical = false
      record.blockedNoncritical = false
      if (!this.disposed && !record.destroyed && !record.fenced) {
        record.idleSince = this.now()
        record.idleTimer = setTimeout(() => {
          record.idleTimer = -1
          if (record.current === null && record.mailbox.length === 0 && record.checkpoints === 0) {
            if (record.leases.size === 0) { this.destroyRecord(record) }
          } else {
            this.recordSettled(record).then((): void | Promise<void> => {
              if (!record.destroyed && record.leases.size === 0 && this.now() - record.idleSince >= 5000) {
                return this.destroyRecord(record)
              }
            }).catch(() => undefined)
          }
        }, 5000)
      }
    }
  }

  private editsPending(record: ActorRecord): boolean {
    let pending = false
    record.leases.forEach((lease: HostLease) => { if (lease.editsPending) { pending = true } })
    return pending
  }

  private hostVersion(record: ActorRecord, version?: AppActorTurnVersion): HostStateVersion {
    let result: HostStateVersion = version === undefined ?
      { runtimeMode: record.options.mode, vmGeneration: record.vmGeneration, stateRevision: record.stateRevision } :
      { runtimeMode: version.mode, vmGeneration: version.vmGeneration, stateRevision: version.stateRevision }
    validateHostVersion(result)
    return result
  }

  private alignVersion(record: ActorRecord, version: AppActorTurnVersion): void {
    let next = this.hostVersion(record, version)
    if (next.runtimeMode !== record.options.mode) { throw new HostOperationFailure('ACTOR_NOT_READY') }
    let changed = record.vmGeneration !== next.vmGeneration
    record.vmGeneration = next.vmGeneration
    record.stateRevision = next.stateRevision
    if (!changed) { return }
    record.effects.clear()
    let renewed: HostLease[] = []
    record.leases.forEach((lease: HostLease): void => {
      if (!record.transitioning && (lease.state === 'ACTIVE' || lease.state === 'CLOSING')) {
        lease.handle = { appId: record.appId, vmGeneration: record.vmGeneration, leaseId: lease.handle.leaseId }
        for (let entry of record.mailbox) {
          if (entry.lease === lease && entry.kind === 'RELEASE') { entry.handle = lease.handle }
        }
        renewed.push(lease)
      } else if (lease.state === 'PENDING') {
        lease.handle = { appId: record.appId, vmGeneration: record.vmGeneration, leaseId: lease.handle.leaseId }
        for (let entry of record.mailbox) {
          if (entry.lease === lease && (entry.kind === 'INITIALIZE' || entry.kind === 'ACQUIRE' ||
              lease.widget !== null)) {
            entry.handle = lease.handle
          }
        }
        if (record.current !== null && record.current!.lease === lease &&
            (record.current!.kind === 'INITIALIZE' || record.current!.kind === 'ACQUIRE')) {
          record.current!.handle = lease.handle
        }
      }
    })
    this.discard(record, (entry: MailboxEntry): boolean => entry.kind !== 'RELEASE' &&
      entry.handle.vmGeneration !== record.vmGeneration, 'INVALID_HANDLE')
    let subscriber = record.subscriber
    if (subscriber !== null && subscriber.onActorHandle !== undefined) {
      for (let lease of renewed) {
        if (!lease.ui) { continue }
        let handle = lease.handle
        let owner = this.deliveryOwner(record)
        owner.lease = lease
        this.deliver(record, () => subscriber!.onActorHandle!(handle), owner)
      }
    }
  }

  private publicationFence(record: ActorRecord): HostPublicationFence {
    return { incarnation: record.actor!, appId: record.appId, runtimeMode: record.options.mode,
      vmGeneration: record.vmGeneration }
  }

  private createActor(record: ActorRecord): void {
    record.recoveryOwner = null
    let actor: HostActor | null = null
    let owns = (): boolean => !this.disposed && !record.destroyed && record.actor === actor
    let callbacks: AppActorCallbacks = {
      identity: (): string => record.appId,
      generation: (): number => record.vmGeneration,
      version: (version: AppActorTurnVersion): void => { if (owns()) { this.alignVersion(record, version) } },
      durable: (): void => { if (owns()) { record.durable = true } },
      recoveryOwner: (owner: ProjectStateRecoveryOwner | null): void => {
        if (owns()) { record.recoveryOwner = owner }
      },
      render: (_paint: boolean, reveal: boolean, version?: AppActorTurnVersion): void | Promise<void> => {
        if (!owns()) { return }
        if (record.current !== null && record.current!.lease.widget !== null &&
            !this.startupAlive(record, record.current!)) { return }
        let current = record.current
        if (current !== null && current.inputSeq !== undefined) {
          record.appliedSeq = Math.max(record.appliedSeq, current.inputSeq!)
        }
        let frame = this.render(record, reveal, this.hostVersion(record, version))
        if (frame instanceof Promise) { record.frames.push(frame) }
        return frame
      },
      snapshot: (encoded: string, version?: AppActorTurnVersion): void => {
        if (!owns() || record.subscriber === null) { return }
        let snapshot = makeStateSnapshot(record.appId, encoded, this.hostVersion(record, version))
        let subscriber = record.subscriber!
        if (snapshot !== null) {
          this.deliver(record, () => {
            record.snapshotSeq++
            subscriber.onStateSnapshot(encoded, snapshot!)
          })
        }
      },
      saved: (projectId: string): void => {
        if (!this.records.has(record) || record.actor !== actor || record.options.mode !== 'LIVE_PERSISTENT' ||
            projectId !== record.options.persistKey.split('/')[0]) { return }
        if (record.current !== null && record.current!.lease.widget !== null &&
            !this.startupAlive(record, record.current!)) { return }
        let reason: CardRefreshSaveReason = record.current?.lease.widget instanceof WidgetActionChain ? 'action' :
          record.current?.lease.widget instanceof AppRefreshChain || record.current?.appRefresh === true ? 'app' : 'save'
        this.safe(() => this.stateSaved(projectId, reason))
        if (owns() && record.subscriber !== null) {
          let subscriber = record.subscriber!
          this.deliver(record, () => subscriber.onStateSaved(projectId))
        }
      },
      effects: (effects: HostEffect[], version?: AppActorTurnVersion): void => {
        if (owns()) { this.deliverEffects(record, effects, this.hostVersion(record, version)) }
      },
      error: (kind: string, message: string): void => { if (owns()) { this.report(record, kind, message) } }
    }
    actor = this.actorFactory === null ? new AppActor(callbacks, record) :
      this.actorFactory!(callbacks, record)
    record.actor = actor
  }

  private read<T>(record: ActorRecord, kind: string, run: () => T | Promise<T>): T | Promise<T> {
    let previous = record.readKind
    record.readKind = kind
    return attempt<T>(() => chain(run(), (value: T): T => {
      record.readKind = previous
      return value
    }), (error: Error): T => {
      record.readKind = previous
      throw error
    })
  }

  private render(record: ActorRecord, reveal: boolean,
      version: HostStateVersion = this.hostVersion(record)): void | Promise<void> {
    if (this.disposed || record.destroyed) { return }
    if (record.current !== null && record.current!.lease.widget !== null &&
        !this.startupAlive(record, record.current!)) { return }
    let turnKind = record.current?.kind
    let owner = this.deliveryOwner(record)
    if (owner.subscriber === null && record.initialized && !record.requiringFirstFrame &&
        (turnKind === 'APP_REFRESH' || turnKind === 'WIDGET_ACTION' || turnKind === 'WIDGET_EFFECT' || turnKind === 'WIDGET_SETTLE')) {
      if (this.ownsDelivery(record, owner, true)) { record.frameSeq++ }
      return
    }
    let started = this.now()
    let actor = record.actor!
    let current = (): boolean => {
      let entry = record.current
      if (owner.subscriber === null && entry !== null && owner.lease === entry.lease) {
        let ui = this.initializingUiLease(record, entry)
        if (ui !== null) {
          owner.subscriber = record.subscriber
          owner.lease = ui
        }
      }
      return this.ownsDelivery(record, owner, true)
    }
    return attempt<void>(() => chain(this.read(record, 'view', () => actor.view()), (view: VeraUiNode | null) => {
      if (!current()) { return }
      if (view === null && record.requiringFirstFrame) {
        this.failFirstFrame(record)
        return
      }
      if (owner.subscriber === null) { record.frameSeq++; return }
      return this.deliverFrame(record, view, [], reveal, [0, 0, this.now() - started], version, owner)
    }), (error: Error): void => {
      if (!current()) { return }
      this.failFirstFrame(record)
      let kind = record.current?.kind
      if (kind !== 'WIDGET_ACTION' && kind !== 'WIDGET_EFFECT') { this.report(record, 'view', error.message) }
    })
  }

  private failFirstFrame(record: ActorRecord): void {
    if (!record.requiringFirstFrame) { return }
    record.firstFrameFailed = true
    if (record.current !== null &&
        (record.current!.kind === 'INITIALIZE' || record.current!.kind === 'REPLACE')) {
      record.actor!.cancel()
    }
  }

  private surfaceRender(record: ActorRecord, draws: DrawRequest[], withView: boolean,
      handlersMs: number): void | Promise<void> {
    if (this.disposed || record.destroyed) { return }
    let gfx: Object[] = []
    let actor = record.actor!
    let owner = this.deliveryOwner(record)
    let version = this.hostVersion(record)
    let started = this.now()
    let current: DrawRequest | null = null
    let drawNext = (index: number): void | Promise<void> => {
      for (let i = index; i < draws.length; i++) {
        if (this.disposed || record.destroyed || record.actor !== actor) { return }
        let draw = draws[i]
        current = draw
        let ops = this.read(record, 'draw', () => actor.draw(draw.entry))
        let append = (value: GfxOp[]): void => {
          let item: SurfaceGfx = { nodeId: draw.nodeId, surfaceRevision: draw.surfaceRevision, ops: value }
          gfx.push(item)
          StageTrace.emit(record, 'DRAW', { nodeId: draw.nodeId, result: 'OK' })
        }
        if (ops instanceof Promise) { return chain(ops, (value: GfxOp[]) => {
          append(value)
          return drawNext(i + 1)
        }) }
        append(ops)
      }
    }
    let failed = false
    return chain(attempt<void>(() => drawNext(0), (error: Error): void => {
      failed = true
      if (!this.ownsDelivery(record, owner)) { return }
      if (current !== null) { StageTrace.emit(record, 'DRAW', { nodeId: current.nodeId, result: 'ERROR' }) }
      actor.clearEffects()
      this.report(record, 'draw', error.message)
    }), () => {
      if (failed || !this.ownsDelivery(record, owner)) { return }
      let drawMs = this.now() - started
      started = this.now()
      let view = withView ? attempt<VeraUiNode | null>(() => this.read(record, 'view', () => actor.view()), (error: Error): null => {
        if (this.ownsDelivery(record, owner)) { this.report(record, 'view', error.message) }
        return null
      }) : null
      return chain(view, (node: VeraUiNode | null) => {
        if (!this.ownsDelivery(record, owner) || withView && node === null && gfx.length === 0) { return }
        return this.deliverFrame(record, node, gfx, false, [handlersMs, drawMs, this.now() - started], version, owner)
      })
    })
  }

  private deliverFrame(record: ActorRecord, view: Object | null, gfx: Object[], reveal: boolean,
      timing: number[], version: HostStateVersion = this.hostVersion(record),
      owner: HostDeliveryOwner = this.deliveryOwner(record)): void | Promise<void> {
    if (!this.ownsDelivery(record, owner)) { return }
    let fence = owner.fence
    let subscriber = owner.subscriber!
    let appliedSeq = record.appliedSeq
    let actor = record.actor!
    let scenes: SceneDraw[] = []
    let nodes: VeraUiNode[] = view === null ? [] : [view as VeraUiNode]
    let nextId = 1
    let buildNext = (): void | Promise<void> => {
      while (nodes.length > 0) {
        if (this.disposed || record.destroyed || record.actor !== actor || !this.ownsDelivery(record, owner, false, false)) { return }
        let node = nodes.pop()!
        node.id = nextId++
        for (let index = node.children.length - 1; index >= 0; index--) { nodes.push(node.children[index]) }
        if (node.kind === 'world') {
          if (!this.ownsDelivery(record, owner)) { return }
          let spec = this.read(record, 'world', () => actor.buildScene(node.label))
          let nodeId = node.id
          if (spec instanceof Promise) {
            return chain(spec, (value: WorldSpec) => {
              if (!this.ownsDelivery(record, owner)) { return }
              scenes.push({ nodeId: nodeId, spec: value })
              return buildNext()
            })
          }
          scenes.push({ nodeId: nodeId, spec: spec })
        }
      }
    }
    return attempt<void>(() => chain(buildNext(), () => {
      if (this.disposed || record.destroyed || record.actor !== actor) { return }
      if (!this.ownsDelivery(record, owner)) { return }
      let frame = makeRevisionedFrame({ appId: fence.appId, vmGeneration: version.vmGeneration,
        frameSeq: ++record.frameSeq, appliedSeq: appliedSeq, reveal: reveal,
        view: view, gfx: gfx, timing: timing, scenes: view === null ? undefined : scenes }, version)
      StageTrace.frame(record, view, reveal)
      this.deliver(record, () => subscriber.onViewFrame(frame), owner)
    }), (error: Error): void => {
      if (!this.ownsDelivery(record, owner)) { return }
      actor.clearEffects()
      this.failFirstFrame(record)
      this.report(record, 'WORLD', 'World error: ' + error.message)
    })
  }

  private deliverEffects(record: ActorRecord, effects: HostEffect[], version: HostStateVersion): void {
    if (this.disposed || record.destroyed || version.runtimeMode === 'PREVIEW' || record.current === null) { return }
    let lease = record.current!.lease
    let widget = lease.widget
    if (widget !== null && (!this.widgetAlive(record, record.current!) || widget.failed)) { return }
    if (widget === null && record.subscriber === null) { return }
    let subscriber = record.subscriber!
    let appId = record.appId
    for (let effect of effects) {
      let params: string[] = []
      effect.values.forEach((value: string, key: string) => { params.push(key, value) })
      let id = ++record.effectSeq
      let request = makeRevisionedEffect({ appId: appId, vmGeneration: version.vmGeneration,
        effectId: id, kind: effect.kind, rawTarget: effect.rawTarget, params: params,
        resultHandler: effect.resultHandler, mode: effect.rawMode.length > 0 ? effect.rawMode : 'background' }, version)
      if (request === null) { continue }
      if (widget !== null) {
        if (!this.widgetAlive(record, record.current!) || widget.failed) { return }
        if (effect.rawTarget !== SOURCE_TARGET || effect.resultHandler.length === 0 || widget.effect !== null) {
          widget.failed = true
          this.widgetDiagnostic(widget, 'failed', 'EFFECT_UNAVAILABLE')
          return
        }
        widget.effectHandler = effect.resultHandler
        let started = this.now()
        let remaining = Math.max(0, Math.min(widget.deadline - started, widget.grant.remainingMs()))
        let budget = widget instanceof WidgetActionChain ? Math.min(WIDGET_EFFECT_TIMEOUT_MS, widget.dependencies.effectTimeoutMs,
          Math.max(0, widget.deadline - started - widget.dependencies.effectResultReserveMs)) :
          Math.floor(Math.min(WIDGET_EFFECT_TIMEOUT_MS, remaining) / 2)
        if (widget instanceof AppRefreshChain) {
          widget.effectDeadline = started + Math.min(WIDGET_EFFECT_TIMEOUT_MS, remaining)
        }
        if (budget === 0) {
          widget.effect = Promise.resolve('error WIDGET_EFFECT_TIMEOUT')
          continue
        }
        widget.effect = new Promise<string>((resolve): void => {
          let done = false
          let timer = -1
          let complete = (text: string): void => {
            if (done) { return }
            done = true
            if (timer !== -1) { clearTimeout(timer); timer = -1 }
            widget!.cancelEffect = null
            resolve(text)
          }
          widget!.cancelEffect = (): void => complete('error WIDGET_EFFECT_EXPIRED')
          timer = setTimeout((): void => complete('error WIDGET_EFFECT_TIMEOUT'), budget)
          let finish = (text: string): void => {
            if (done) { return }
            if (!this.widgetActive(widget!)) { complete('error WIDGET_EFFECT_EXPIRED'); return }
            complete(text)
          }
          if (!this.widgetActive(widget!)) { complete('error WIDGET_EFFECT_EXPIRED'); return }
          try {
            let work = widget instanceof WidgetActionChain ? widget.dependencies.effect(request!) : sourceFetch(effect.values)
            work.then(finish, (): void => finish('error WIDGET_EFFECT_FAILED'))
          } catch (_) { finish('error WIDGET_EFFECT_FAILED') }
        })
        continue
      }
      StageTrace.associateEffectOwner(request, record)
      this.deliver(record, (): void => {
        if (lease.state === 'RELEASED' || lease.record !== record) { return }
        let pending = new PendingEffect()
        pending.handler = request!.resultHandler
        pending.leaseId = lease.handle.leaseId
        record.effects.set(id, pending)
        StageTrace.request(record, id, request!.rawTarget, effect.values, request!.resultHandler,
          request!.mode, request!.vmGeneration)
        subscriber.onEffectRequest(request!)
      })
    }
  }

  private turnKind(entry: MailboxEntry): string {
    if (entry.kind === 'SURFACE_FRAME') { return 'frame' }
    if (entry.kind === 'MOVE') { return 'move' }
    if (entry.kind === 'DRAW') { return 'draw' }
    if (entry.kind === 'VIEW') { return 'view' }
    if (entry.kind === 'INPUT' && entry.input!.kind === 'SCENE') { return 'scene' }
    return 'handler'
  }

  private report(record: ActorRecord, kind: string, message: string): void {
    let current = record.current
    let widget = current === null ? null : current.lease.widget
    if (widget !== null && this.initializingUiLease(record, current!) === null) {
      if (current!.kind === 'WIDGET_SETTLE') { return }
      widget.failed = true
      this.widgetDiagnostic(widget, 'failed', message)
      return
    }
    let normalized: string = kind.toLowerCase()
    if (normalized === 'field' || normalized === 'tick' || normalized === 'effect_result' ||
        normalized === 'back' || normalized === 'surface_down' || normalized === 'surface_up' ||
        normalized === 'surface_cancel') {
      normalized = 'handler'
    }
    if (normalized === 'handler' && record.current !== null) {
      normalized = this.turnKind(record.current!)
    } else if (normalized === 'view' && record.readKind.length > 0) {
      normalized = record.readKind
    }
    let failure = normalized === 'world' && message.startsWith('World error: ') ? message.substring(13) : message
    if (record.current !== null) {
      let key = normalized + ':' + failure
      if (record.reportedErrors.has(key)) { return }
      record.reportedErrors.add(key)
    }
    if (normalized === 'view' || normalized === 'draw' || normalized === 'move' || normalized === 'frame' ||
        normalized === 'world') {
      StageTrace.emit(record, 'ERROR', { kind: normalized.toUpperCase() })
    }
    if (normalized === 'handler' || normalized === 'frame' || normalized === 'move' || normalized === 'draw' ||
        normalized === 'world' || normalized === 'scene') {
      record.turnFailed = true
      if (record.deliveries === null) {
        this.discard(record, (entry: MailboxEntry): boolean => entry.kind === 'TICK' ||
          entry.kind === 'SURFACE_FRAME', 'INVALID_HANDLE')
      }
    } else if (normalized === 'init') { record.turnFailed = true }
    if (this.disposed || record.destroyed || record.subscriber === null) { return }
    let inputSeq = record.current === null ? undefined : record.current!.inputSeq
    if (normalized === 'state' && message === 'STATE_RECOVERY') {
      let owner = this.deliveryOwner(record)
      if (this.ownsDelivery(record, owner)) {
        this.safe(() => owner.subscriber!.onError(normalized, message))
      }
      return
    }
    this.deliver(record, () => record.subscriber!.onError(normalized, message, inputSeq))
  }

  private deliveryOwner(record: ActorRecord): HostDeliveryOwner {
    let current = record.current
    let lease = current === null ? null : this.initializingUiLease(record, current) ?? current.lease
    return { fence: this.publicationFence(record), subscriber: record.subscriber, lease: lease }
  }

  private ownsDelivery(record: ActorRecord, owner: HostDeliveryOwner, headless: boolean = false,
      checkDeadline: boolean = true): boolean {
    return !this.disposed && !record.destroyed && !record.fenced && (headless || owner.subscriber !== null) &&
      record.subscriber === owner.subscriber && sameHostPublication(owner.fence, this.publicationFence(record)) &&
      (owner.lease === null || owner.lease!.record === record && owner.lease!.state !== 'RELEASED' &&
        (owner.lease!.widget === null || this.widgetActive(owner.lease!.widget!, checkDeadline)))
  }

  private deliver(record: ActorRecord, callback: () => void,
      owner: HostDeliveryOwner = this.deliveryOwner(record)): void {
    let delivery = (): void => {
      if (this.ownsDelivery(record, owner)) { this.safe(callback) }
    }
    if (record.deliveries !== null) { record.deliveries!.push(delivery) }
    else { delivery() }
  }

  private safe(callback: () => void): void {
    try { callback() } catch (_) {}
  }

  private discard(record: ActorRecord, predicate: (entry: MailboxEntry) => boolean,
      code: HostOperationError): void {
    let discarded: MailboxEntry[] = []
    let retained: MailboxEntry[] = []
    for (let entry of record.mailbox) {
      if (predicate(entry)) { discarded.push(entry) } else { retained.push(entry) }
    }
    record.mailbox = retained
    for (let entry of discarded) {
      this.freeSlot(record, entry)
      this.complete(entry)
      if (entry.kind === 'INITIALIZE' || entry.kind === 'ACQUIRE') {
        this.removeLease(record, entry.lease)
      }
      if (entry.kind === 'EFFECT_RESULT') {
        let effect = record.effects.get(entry.effectId)
        StageTrace.emit(record, 'EFFECT_RESULT', {id: entry.effectId,
          resultHandler: effect == undefined ? '' : effect.handler,
          generation: entry.handle.vmGeneration, outcome: 'DROPPED_STALE' })
      }
      if (entry.reject !== null) { entry.reject!(new HostOperationFailure(code) as Error) }
    }
  }

  private destroyRecord(record: ActorRecord): void | Promise<void> {
    if (record.destroyed) { return record.destruction || undefined }
    record.destroyed = true
    if (record.idleTimer !== -1) { clearTimeout(record.idleTimer); record.idleTimer = -1 }
    this.discard(record, () => true, 'ACTOR_NOT_READY')
    record.effects.clear()
    record.subscriber = null
    record.leases.forEach((lease: HostLease) => {
      lease.state = 'RELEASED'
      lease.editsPending = false
      lease.record = null
      this.leases.delete(lease.handle.leaseId)
      this.released.set(lease.handle, true)
      if (lease.widget !== null) { this.closeWidgetChain(lease.widget) }
    })
    record.leases.clear()
    let identities: string[] = []
    this.registry.forEach((candidate: ActorRecord, identity: string) => {
      if (candidate === record) { identities.push(identity) }
    })
    let forget = (): void => {
      for (let identity of identities) {
        if (this.registry.get(identity) === record) { this.registry.delete(identity) }
      }
      this.records.delete(record)
      this.settleRecord(record)
    }
    this.ready = this.ready.filter((candidate: ActorRecord): boolean => candidate !== record)
    record.scheduled = false
    this.pending++
    let failure: Error | null = null
    let closureConfirmed = true
    let cleanups: Promise<void>[] = []
    let actors: HostActor[] = [record.actor!]
    if (record.retiring !== null) { actors.push(record.retiring!); record.retiring = null }
    for (let actor of actors) {
      let cleanup = attempt<void>(() => this.cleanupActor(actor), (error: Error): void => {
        if (failure === null) { failure = error }
        let confirmed = false
        try { confirmed = actor.closureConfirmed !== undefined && actor.closureConfirmed!() === true } catch (_) {}
        if (!confirmed) { closureConfirmed = false }
        if (this.disposed && this.disposeFailure === null) { this.disposeFailure = error }
      })
      if (cleanup instanceof Promise) { cleanups.push(cleanup) }
    }
    if (cleanups.length === 0 && failure === null) {
      forget()
      this.pending--
      this.settleIdle()
      return
    }
    let completion = Promise.all(cleanups).then(() => {
      if (closureConfirmed) { forget() }
      else { this.settleRecord(record) }
      this.pending--
      this.settleIdle()
      if (failure !== null) { throw failure! }
    })
    record.destruction = completion
    completion.catch(() => undefined)
    return completion
  }

  private cleanupActor(actor: HostActor): void | Promise<void> {
    if (this.cleanups.has(actor)) { return this.cleanups.get(actor) || undefined }
    this.cleanups.set(actor, null)
    let cleanup = attempt<void>(() => actor.dispose(), (error: Error): Promise<void> => Promise.reject(error))
    if (cleanup instanceof Promise) {
      this.pending++
      let completion = cleanup.then(() => {
        this.pending--
        this.settleIdle()
      }, (error: Error): void => {
        if (this.disposed && this.disposeFailure === null) { this.disposeFailure = error }
        this.pending--
        this.settleIdle()
        throw error
      })
      this.cleanups.set(actor, completion)
      completion.catch(() => undefined)
      return completion
    }
  }

  private finishDispose(): void {
    if (this.isIdle() && this.disposeResolve !== null) {
      let resolve = this.disposeResolve!
      let reject = this.disposeReject!
      this.disposeResolve = null
      this.disposeReject = null
      this.unregisterLifecycle()
      if (this.disposeFailure !== null) { reject(this.disposeFailure!) }
      else { resolve() }
    }
  }
}
