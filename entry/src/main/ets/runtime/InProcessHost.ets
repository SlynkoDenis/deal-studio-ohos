import { AppActor, AppActorCallbacks, AppActorCheckpoint, AppActorTurnError, AppActorTurnVersion } from './AppActor'
import { store } from '../vera/ProjectStore'
import { scheduleCardRefresh } from '../vera/FormUpdater'
import type { CardRefreshSaveReason, WidgetActionTarget } from '../vera/FormUpdater'
import type { ProjectStateLifecyclePort, ProjectStateScope, ProjectStateRemovalBarrier,
  ProjectRemovalOutcome, ProjectStateRecoveryOwner, ProjectStateRecoveryBarrier } from '../vera/ProjectStateMigration'
import { AcquireOptions, ActorHandle, AdmissionResult, AppSubscriber, DrawRequest,
  HostOperationError, HostStateVersion, InputEvent, InputPayload, ProgramRef, RuntimeMode,
  SceneEventPayload, SurfaceFrameEvent, TickEvent } from './shared/Messages'
import { RuntimeValue, VeraNumberValue, VeraStringValue, VeraBooleanValue } from '../vera/VeraInterpreter'
import { HostEffect } from '../vera/VeraUi'
import { pointerValue } from '../vera/VeraGfx'
import { sceneEventValue } from '../vera/VeraScene'
import { StageTrace } from './trace/StageTrace'
import { EffectResultHost } from './HostEffectsBridge'
import type { StateSnapshot } from './shared/StatePort'
import { WidgetAction } from '../widget/WidgetAction'
import { WidgetActionValidationError } from './WidgetActionValidation'
import { SOURCE_TARGET, sourceFetch } from '../vera/VeraSource'
import { WIDGET_EFFECT_TIMEOUT_MS } from './WidgetBackground'
import { AppRefreshChain, HostWidgetEvents, WidgetActionChain, WidgetEventChain } from './HostWidgetEvents'
import type { HostWidgetActionDependencies, HostWidgetEventsPort, WidgetActionEntryContext,
  WidgetContinuationKind, WidgetEntryContext } from './HostWidgetEvents'
import { ActorRecord, HostLease, MailboxEntry, PendingEffect } from './HostRecords'
import type { HostActor, HostActorFactory } from './HostRecords'
import { HostPublication, makeRevisionedEffect, makeStateSnapshot, publicationCounter } from './HostPublication'
import type { HostPublicationPort } from './HostPublication'
import { attempt, chain, safe } from './HostTurnResult'

export type { HostWidgetActionDependencies, HostWidgetActionDiagnostic } from './HostWidgetEvents'
export type { HostActor, HostActorFactory } from './HostRecords'
export type { HostPublicationFence } from './HostPublication'
export { makeRevisionedFrame, makeRevisionedEffect, makeStateSnapshot, sameHostPublication } from './HostPublication'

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
  private widgetLeases: WeakMap<WidgetEventChain, HostLease> = new WeakMap<WidgetEventChain, HostLease>()
  private widgetEvents: HostWidgetEvents
  private appRefreshCoverage: (appId: string) => Promise<boolean> =
    (): Promise<boolean> => Promise.resolve(false)
  /** Actors whose last background APP refresh failed; their next UI resume refreshes itself instead of trusting a card. */
  private appRefreshFailed: Set<string> = new Set<string>()
  private readonly publication: HostPublication

  constructor(now: () => number = () => Date.now(), actorFactory: HostActorFactory | null = null,
      stateSaved: (projectId: string, reason?: CardRefreshSaveReason) => void = scheduleCardRefresh) {
    this.now = now
    this.actorFactory = actorFactory
    this.stateSaved = stateSaved
    const widgetPort: HostWidgetEventsPort = {
      now: (): number => this.now(),
      disposed: (): boolean => this.disposed,
      widgetBusy: (): boolean => this.widgetAcquiring ||
        Array.from(this.leases.values()).some((lease: HostLease): boolean => lease.widget !== null),
      acquireAppRefresh: (target: WidgetActionTarget, refresh: AppRefreshChain): Promise<ActorHandle> =>
        this.acquireActor(target.appId, target.program, target.options, null, refresh),
      closeWidgetChain: (widget: WidgetEventChain): void => this.closeWidgetChain(widget),
      beginAppRefresh: (): void => { this.pending++ },
      finishAppRefresh: (settle: () => void): void => {
        this.pending--
        settle()
        this.settleIdle()
      }
    }
    this.widgetEvents = new HostWidgetEvents(widgetPort)
    const publicationPort: HostPublicationPort = {
      disposed: (): boolean => this.disposed,
      now: (): number => this.now(),
      initializingUiLease: (record: ActorRecord, entry: MailboxEntry): HostLease | null =>
        this.initializingUiLease(record, entry),
      startupAlive: (record: ActorRecord, entry: MailboxEntry): boolean => this.startupAlive(record, entry),
      widgetActive: (widget: WidgetEventChain, checkDeadline: boolean): boolean =>
        this.widgetEvents.widgetActive(widget, checkDeadline),
      report: (record: ActorRecord, kind: string, message: string): void => this.report(record, kind, message)
    }
    this.publication = new HostPublication(publicationPort)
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
    if (widget !== null && !this.widgetEvents.widgetActive(widget)) {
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
    if (widget !== null) { this.linkWidgetChain(lease, widget) }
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
      dependencies: HostWidgetActionDependencies, protection: 'REQUIRED' | 'CALL_BEST_EFFORT' = 'REQUIRED'): Promise<AdmissionResult> {
    if (options.mode !== 'LIVE_PERSISTENT' || options.persistKey !== action.appId) {
      return { status: 'REJECTED', reason: 'ACTOR_UNAVAILABLE' }
    }
    let widget = this.widgetEvents.admitWidgetAction(action, dependencies, (): boolean => {
      let record = this.registry.get(action.appId)
      return record === undefined || this.capacity(record, true)
    }, protection === 'CALL_BEST_EFFORT')
    if (!(widget instanceof WidgetActionChain)) { return widget }
    this.widgetAcquiring = true
    try {
      await this.acquireActor(action.appId, program, options, null, widget)
      return { status: 'ACCEPTED' }
    } catch (_) {
      this.closeWidgetChain(widget)
      return { status: 'REJECTED', reason: 'ACTOR_UNAVAILABLE' }
    } finally { this.widgetAcquiring = false }
  }

  private linkWidgetChain(lease: HostLease, widget: WidgetEventChain): void {
    lease.widget = widget
    this.widgetLeases.set(widget, lease)
  }

  private closeWidgetChain(widget: WidgetEventChain): void {
    const lease = this.widgetLeases.get(widget)
    if (lease !== undefined && lease.pending !== 0) { return }
    this.widgetEvents.closeWidgetChain(widget, (): void => {
      if (lease !== undefined) { lease.widget = null }
      this.widgetLeases.delete(widget)
    })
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
    let widget = this.widgetEvents.admitWidgetAction(action, dependencies, (): boolean => this.capacity(record, true))
    if (!(widget instanceof WidgetActionChain)) { return widget }
    let lease = this.createLease(record)
    lease.state = 'ACTIVE'
    this.linkWidgetChain(lease, widget)
    let entry = new MailboxEntry('WIDGET_ACTION', lease)
    entry.critical = true
    this.enqueueEvent(record, entry, true)
    this.kick(record)
    return { status: 'ACCEPTED', inputSeq: entry.inputSeq }
  }

  /**
   * Told by the UI side whether the APP or headless refresh would cover an actor, so the Worker-side host never
   * imports the registries or the form updater. Without it every persistent UI resume refreshes itself.
   */
  configureAppRefreshCoverage(coverage: (appId: string) => Promise<boolean>): void {
    this.appRefreshCoverage = coverage
  }

  postAppRefresh(projectId: string, resolveTarget: () => Promise<WidgetActionTarget | null>,
      isCurrent: () => boolean): void {
    this.widgetEvents.postAppRefresh(projectId, resolveTarget, isCurrent)
  }

  whenAppRefreshSettled(projectId: string): Promise<void> {
    return this.widgetEvents.whenAppRefreshSettled(projectId)
  }

  private consumeHeadlessAppRefresh(record: ActorRecord): boolean {
    return record.options.mode === 'LIVE_PERSISTENT' &&
      this.widgetEvents.consumeHeadlessAppRefresh(record.appId, record.program.stamp)
  }

  /**
   * A UI lease that comes back in the background runs its widgetRefresh itself unless the APP or headless refresh
   * covers it: that path needs a card bound to this exact latest version, which an open project may not have.
   */
  private async resumeActor(record: ActorRecord, entry: MailboxEntry): Promise<void> {
    let refresh = record.options.mode !== 'LIVE_PERSISTENT'
    let fallback = false
    if (!refresh && entry.lease.ui) {
      fallback = this.appRefreshFailed.delete(record.appId)
      if (fallback) {
        refresh = true
      } else {
        try {
          refresh = !(await this.appRefreshCoverage(record.appId))
        } catch (_) {
          refresh = true
        }
      }
    }
    let refreshed = await record.actor!.resume(refresh)
    if (fallback && refreshed === true) {
      this.widgetEvents.markAppRefreshed(record.appId, this.now())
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
    let fence = this.publication.publicationFence(record)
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
      entry.checkpointOwner = this.publication.publicationFence(record)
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
    this.widgetEvents.cancelAppRefreshWaits()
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
    if (available) { safe(() => record.subscriber!.onMailboxWritable()) }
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
    return widget !== null && this.widgetEvents.widgetActive(widget) && !this.disposed && !record.fenced &&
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
    let allowed = widget === null || eligible && this.widgetEvents.widgetActive(widget) || this.initializingUiLease(record, entry) !== null
    return allowed && !this.disposed && !record.fenced && this.validEntry(record, entry)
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

  private runWidgetTurn(record: ActorRecord, entry: MailboxEntry, widget: WidgetEventChain): void | Promise<void> {
    let kind = entry.kind
    let enqueue = (next: WidgetContinuationKind, afterRevision: number = 0): void => {
      let continuation = new MailboxEntry(next, entry.lease)
      continuation.afterRevision = afterRevision
      this.enqueueContinuation(record, continuation)
    }
    let alive = (): boolean => entry.lease.widget === widget && this.widgetAlive(record, entry)
    if (widget instanceof AppRefreshChain) {
      let context: WidgetEntryContext = { actor: record.actor!, alive: alive, enqueue: enqueue }
      return this.widgetEvents.runAppRefreshEntry(widget, kind === 'WIDGET_EFFECT' ? kind : 'APP_REFRESH',
        context, (reason: string): void => this.appRefreshFailure(record, widget, reason))
    }
    if (widget instanceof WidgetActionChain) {
      let context: WidgetActionEntryContext = { actor: record.actor!, alive: alive, enqueue: enqueue,
        persistent: (): boolean => record.options.mode === 'LIVE_PERSISTENT',
        committedState: (): StateSnapshot | null | undefined => this.committedState(record.appId) }
      return this.widgetEvents.runWidgetEntry(widget, kind === 'WIDGET_EFFECT' || kind === 'WIDGET_SETTLE' ? kind : 'WIDGET_ACTION',
        entry.afterRevision, context)
    }
  }

  private appRefreshFailure(record: ActorRecord, widget: AppRefreshChain, reason: string): void {
    if (widget.failed) { return }
    widget.failed = true
    // The background refresh did not complete, so a bound card no longer proves the actor is up to date: the next UI
    // resume runs widgetRefresh itself. (An EFFECT_UNAVAILABLE refresh never marks itself completed, so it never throttles.)
    this.appRefreshFailed.add(record.appId)
    StageTrace.emit(record, 'APP_REFRESH_FAILED', { reason: reason })
    safe(() => console.warn('VERA-FORM APP refresh failed: ' + reason))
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
    if (event !== null) { return this.runWidgetTurn(record, entry, event) }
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
        return this.resumeActor(record, entry)
      case 'VIEW':
        return this.publication.render(record, false)
      case 'DRAW':
        return this.publication.surfaceRender(record, entry.draws, false, 0)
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
          return chain(this.publication.surfaceRender(record, frameDraws, actor.viewDue(this.now()), this.now() - started), () => {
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
          return this.publication.surfaceRender(record, entry.input!.draws, actor.viewDue(this.now()), this.now() - started)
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
              if (record.frameSeq === frameSeq && !record.firstFrameFailed) { return this.publication.render(record, false) }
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
        entry.appRefresh = entry.lease.ui && (entry.kind === 'INITIALIZE' || entry.reopen) &&
          !this.consumeHeadlessAppRefresh(record)
        let refresh = entry.appRefresh ? record.actor!.runWidgetRefresh() : undefined
        return chain(refresh, (completed: boolean | void) => {
          if (completed === true && record.options.mode === 'LIVE_PERSISTENT') {
            this.widgetEvents.markAppRefreshed(record.appId.split('/')[0], this.now())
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
          let publicationOwner = this.publication.deliveryOwner(record)
          let cleanup = entry.kind === 'REPLACE' ? this.cleanupActor(oldActor) : undefined
          return chain(cleanup, () => {
            record.retiring = null
            if (this.publication.ownsDelivery(record, publicationOwner) && entry.lease.handle === handle &&
                publicationOwner.subscriber!.onActorHandle !== undefined) {
              safe(() => publicationOwner.subscriber!.onActorHandle!(handle,
                entry.kind === 'REPLACE' ? 'REPLACE' : 'PROMOTE'))
            }
            for (let delivery of deliveries) {
              if (!this.publication.ownsDelivery(record, publicationOwner)) { break }
              safe(delivery)
            }
            if (!this.publication.ownsDelivery(record, publicationOwner) || !record.actor!.ready()) {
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
                this.widgetEvents.markAppRefreshed(record.appId.split('/')[0], this.now())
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

  private alignVersion(record: ActorRecord, version: AppActorTurnVersion): void {
    let next = this.publication.hostVersion(record, version)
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
        let owner = this.publication.deliveryOwner(record)
        owner.lease = lease
        this.publication.deliver(record, () => subscriber!.onActorHandle!(handle), owner)
      }
    }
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
        let frame = this.publication.render(record, reveal, this.publication.hostVersion(record, version))
        if (frame instanceof Promise) { record.frames.push(frame) }
        return frame
      },
      snapshot: (encoded: string, version?: AppActorTurnVersion): void => {
        if (!owns() || record.subscriber === null) { return }
        let snapshot = makeStateSnapshot(record.appId, encoded, this.publication.hostVersion(record, version))
        let subscriber = record.subscriber!
        if (snapshot !== null) {
          this.publication.deliver(record, () => {
            record.snapshotSeq++
            subscriber.onStateSnapshot(encoded, snapshot!)
          })
        }
      },
      saved: (projectId: string): void => {
        if (!this.records.has(record) || record.actor !== actor || record.options.mode !== 'LIVE_PERSISTENT' ||
            projectId !== record.options.persistKey.split('/')[0]) { return }
        let current = record.current
        let widget = current?.lease.widget
        let expired = current !== null && current.lease.widget !== null && !this.startupAlive(record, current)
        if (expired && !(widget instanceof WidgetActionChain)) { return }
        let reason: CardRefreshSaveReason = widget instanceof WidgetActionChain ? 'action' :
          widget instanceof AppRefreshChain || current?.appRefresh === true ? 'app' : 'save'
        safe(() => this.stateSaved(projectId, reason))
        if (!expired && owns() && record.subscriber !== null) {
          let subscriber = record.subscriber!
          this.publication.deliver(record, () => subscriber.onStateSaved(projectId))
        }
      },
      effects: (effects: HostEffect[], version?: AppActorTurnVersion): void => {
        if (owns()) { this.deliverEffects(record, effects, this.publication.hostVersion(record, version)) }
      },
      error: (kind: string, message: string): void => { if (owns()) { this.report(record, kind, message) } }
    }
    actor = this.actorFactory === null ? new AppActor(callbacks, record) :
      this.actorFactory!(callbacks, record)
    record.actor = actor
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
      if (request === null) {
        if (widget instanceof WidgetActionChain) { widget.effectRejected = true }
        continue
      }
      if (widget !== null) {
        if (!this.widgetAlive(record, record.current!) || widget.failed) { return }
        if (effect.rawTarget !== SOURCE_TARGET || effect.resultHandler.length === 0 || widget.effect !== null) {
          if (widget instanceof WidgetActionChain) {
            // Committed already: widgetCommitted answers the card and reports the dropped effect.
            widget.effectRejected = true
          } else if (widget instanceof AppRefreshChain) {
            this.appRefreshFailure(record, widget, 'EFFECT_UNAVAILABLE')
          }
          return
        }
        widget.effectHandler = effect.resultHandler
        let started = this.now()
        let remaining = Math.max(0, Math.min(widget.deadline - started, widget.grant.remainingMs()))
        let budget = widget instanceof WidgetActionChain ? Math.min(WIDGET_EFFECT_TIMEOUT_MS, widget.dependencies.effectTimeoutMs,
          Math.max(0, remaining - widget.dependencies.effectResultReserveMs)) :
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
            if (!this.widgetEvents.widgetActive(widget!)) { complete('error WIDGET_EFFECT_EXPIRED'); return }
            complete(text)
          }
          if (!this.widgetEvents.widgetActive(widget!)) { complete('error WIDGET_EFFECT_EXPIRED'); return }
          try {
            let work = widget instanceof WidgetActionChain ? widget.dependencies.effect(request!) : sourceFetch(effect.values)
            work.then(finish, (): void => finish('error WIDGET_EFFECT_FAILED'))
          } catch (_) { finish('error WIDGET_EFFECT_FAILED') }
        })
        continue
      }
      StageTrace.associateEffectOwner(request, record)
      this.publication.deliver(record, (): void => {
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
      if (widget instanceof AppRefreshChain && message !== 'EXPIRED' &&
          (current!.kind === 'APP_REFRESH' || current!.kind === 'WIDGET_EFFECT')) {
        this.appRefreshFailure(record, widget, message)
      } else {
        widget.failed = true
        this.widgetEvents.widgetDiagnostic(widget, 'failed', message)
      }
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
      let owner = this.publication.deliveryOwner(record)
      if (this.publication.ownsDelivery(record, owner)) {
        safe(() => owner.subscriber!.onError(normalized, message))
      }
      return
    }
    this.publication.deliver(record, () => record.subscriber!.onError(normalized, message, inputSeq))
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
