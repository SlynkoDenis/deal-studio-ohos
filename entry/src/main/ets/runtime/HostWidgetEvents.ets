import { AppActorTurnError } from './AppActor'
import type { AppActorTurnCall, WidgetActorResult, WidgetSettleResult } from './AppActor'
import type { SourceCardHold, WidgetActionTarget } from '../vera/FormUpdater'
import { VeraStringValue } from '../vera/VeraInterpreter'
import type { LiveFrame } from '../widget/CardModel'
import type { WidgetAction, WidgetSourceDeliveryResult } from '../widget/WidgetAction'
import type { ActorHandle, BackpressureAdmission, RejectedAdmission, RevisionedEffectRequest } from './shared/Messages'
import type { StateSnapshot } from './shared/StatePort'
import { validateWidgetSource, validateWidgetDescriptor, WidgetActionValidationError } from './WidgetActionValidation'
import { widgetBackground, APP_REFRESH_MIN_INTERVAL_MS, WIDGET_ACTION_MAX_MS } from './WidgetBackground'
import type { WidgetBackgroundGrant } from './WidgetBackground'
import { WidgetFrameError } from './WidgetFrameBuilder'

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

export class WidgetEventChain {
  grant: WidgetBackgroundGrant
  deadline: number
  failed: boolean = false
  closed: boolean = false
  expired: boolean = false
  commitUncertainReported: boolean = false
  effect: Promise<string> | null = null
  cancelEffect: (() => void) | null = null
  effectHandler: string = ''
  /** An effect of the turn that has just committed could not be started (see widgetCommitted). */
  effectRejected: boolean = false

  constructor(grant: WidgetBackgroundGrant, deadline: number) {
    this.grant = grant
    this.deadline = deadline
  }
}

export class WidgetActionChain extends WidgetEventChain {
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

interface HeadlessAppRefreshCompletion {
  appId: string
  stamp: string
  at: number
}

export class AppRefreshChain extends WidgetEventChain {
  request: AppRefreshRequest
  target: WidgetActionTarget
  completed: boolean = false
  succeeded: boolean = false
  settled: () => void = (): void => {}
  effectDeadline: number = Infinity

  constructor(request: AppRefreshRequest, target: WidgetActionTarget, grant: WidgetBackgroundGrant, deadline: number) {
    super(grant, deadline)
    this.request = request
    this.target = target
  }

  current(): boolean { return this.request.isCurrent() && this.target.current() }
}

export interface WidgetTurnActor {
  ready(): boolean
  hasWidgetRefresh?(): boolean
  runWidgetAction?(calls: AppActorTurnCall[], validate: () => void, checkDeadline?: () => void): Promise<WidgetActorResult>
  runWidgetEffectResult?(calls: AppActorTurnCall[], validate: () => void, checkDeadline?: () => void): Promise<WidgetActorResult>
  runSettleTurn?(afterRevision: number, deadlineMs: number, validate?: () => void): Promise<WidgetSettleResult>
}

export type WidgetContinuationKind = 'WIDGET_EFFECT' | 'WIDGET_SETTLE'

export interface WidgetEntryContext {
  actor: WidgetTurnActor
  alive: () => boolean
  enqueue: (kind: WidgetContinuationKind, afterRevision?: number) => void
}

export interface WidgetActionEntryContext extends WidgetEntryContext {
  persistent: () => boolean
  committedState: () => StateSnapshot | null | undefined
}

export interface HostWidgetEventsPort {
  now: () => number
  disposed: () => boolean
  widgetBusy: () => boolean
  acquireAppRefresh: (target: WidgetActionTarget, refresh: AppRefreshChain) => Promise<ActorHandle>
  closeWidgetChain: (widget: WidgetEventChain) => void
  beginAppRefresh: () => void
  finishAppRefresh: (settle: () => void) => void
}

function safe(callback: () => void): void {
  try { callback() } catch (_) {}
}

function isWidgetCommitUncertain(reason: string): boolean {
  return reason === 'COMMIT_UNCERTAIN' || reason === 'STATE_COMMIT_UNCERTAIN' ||
    reason.startsWith('STATE_COMMIT_UNCERTAIN at ')
}

function dropWidgetEffect(widget: WidgetEventChain): void {
  widget.effectRejected = false
  if (widget.cancelEffect !== null) { widget.cancelEffect() }
  widget.effect = null
  widget.effectHandler = ''
}

/**
 * A publication step (snapshot, effects, save, render) failed after the commit was already durable. The card
 * can still be answered when the host's committed snapshot has caught up with that commit.
 */
function committedFrameAvailable(context: WidgetActionEntryContext, error: Error): boolean {
  if (!(error instanceof AppActorTurnError) || error.acceptance === null || error.acceptance.status !== 'COMMITTED') {
    return false
  }
  let committed = context.committedState()
  return committed !== undefined && committed !== null && committed.version.revision >= error.acceptance.revision
}

async function widgetResponse(widget: WidgetActionChain, context: WidgetEntryContext,
    response: 'touch' | 'committed' | 'stale'): Promise<WidgetSourceDeliveryResult | undefined> {
  if (!context.alive()) { return undefined }
  try {
    return await widget.dependencies.respond(widget.action.formId, response, (): boolean => context.alive(), widget.hold)
  } catch (_) {
    return context.alive() ? 'failed' : 'superseded'
  }
}

export class HostWidgetEvents {
  private port: HostWidgetEventsPort
  private appRefreshTail: Promise<void> = Promise.resolve()
  private appRefreshPending: Map<string, AppRefreshRequest> = new Map<string, AppRefreshRequest>()
  private appRefreshCompleted: Map<string, number> = new Map<string, number>()
  private headlessAppRefreshSucceeded: Map<string, HeadlessAppRefreshCompletion> = new Map<string, HeadlessAppRefreshCompletion>()

  constructor(port: HostWidgetEventsPort) { this.port = port }

  admitWidgetAction(action: WidgetAction, dependencies: HostWidgetActionDependencies, hasCapacity: () => boolean,
      allowBestEffort: boolean = false): WidgetActionChain | BackpressureAdmission | RejectedAdmission {
    if (widgetBackground.busy() || this.port.widgetBusy()) {
      const denied: RejectedAdmission = { status: 'REJECTED', reason: 'BUSY' }
      return denied
    }
    if (!Number.isFinite(dependencies.settleDeadlineMs) || dependencies.settleDeadlineMs < 0 ||
        !Number.isFinite(dependencies.effectTimeoutMs) || dependencies.effectTimeoutMs <= 0 ||
        !Number.isFinite(dependencies.effectResultReserveMs) || dependencies.effectResultReserveMs <= 0 ||
        dependencies.effectResultReserveMs >= WIDGET_ACTION_MAX_MS) {
      const denied: RejectedAdmission = { status: 'REJECTED', reason: 'INVALID_BUDGET' }
      return denied
    }
    if (!hasCapacity()) {
      const denied: BackpressureAdmission = { status: 'BACKPRESSURE' }
      return denied
    }
    try { return this.createWidgetChain(action, dependencies, allowBestEffort) }
    catch (error) {
      const denied: RejectedAdmission = { status: 'REJECTED',
        reason: error instanceof WidgetActionValidationError ? error.reason : 'SOURCE_UNAVAILABLE' }
      return denied
    }
  }

  private createWidgetChain(action: WidgetAction, dependencies: HostWidgetActionDependencies,
      allowBestEffort: boolean): WidgetActionChain {
    let copy = JSON.parse(JSON.stringify(action)) as WidgetAction
    let widget: WidgetActionChain | null = null
    let expired = false
    let started = this.port.now()
    let acquisition = widgetBackground.tryAcquireAction((): void => {
      expired = true
      if (widget !== null) { this.expireWidgetChain(widget!) }
    }, allowBestEffort)
    if (acquisition.status === 'BUSY' || acquisition.status === 'DENIED') {
      let reason = acquisition.status === 'BUSY' ? 'BUSY' : 'RESOURCE_DENIED'
      safe(() => dependencies.diagnostic({ action: copy, outcome: 'rejected', reason: reason }))
      throw new WidgetActionValidationError(reason)
    }
    let grant = acquisition.grant
    try {
      widget = new WidgetActionChain(copy, dependencies, dependencies.holdSource(copy.formId), grant,
        started + grant.durationMs)
    } catch (error) {
      safe(() => grant.release())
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
    if (cancel !== null) { safe(cancel) }
    if (widget instanceof WidgetActionChain) {
      safe(() => widget.dependencies.diagnostic({ action: widget.action, outcome: 'rejected', reason: 'EXPIRED' }))
    }
  }

  closeWidgetChain(widget: WidgetEventChain, unlink: () => void): void {
    if (widget.closed) { return }
    widget.closed = true
    let cancel = widget.cancelEffect
    widget.cancelEffect = null
    if (cancel !== null) { safe(cancel) }
    if (widget instanceof WidgetActionChain) { safe(() => widget.hold.release()) }
    const appRefreshSucceeded = widget instanceof AppRefreshChain && widget.succeeded && !widget.failed &&
      !widget.expired && !this.port.disposed() && this.port.now() < widget.deadline && widget.grant.alive()
    safe(() => widget.grant.release())
    unlink()
    if (widget instanceof AppRefreshChain) {
      const at = this.port.now()
      if (widget.completed) { this.markAppRefreshed(widget.request.projectId, at) }
      if (appRefreshSucceeded) {
        const completion: HeadlessAppRefreshCompletion = { appId: widget.target.appId, stamp: widget.target.program.stamp, at: at }
        this.headlessAppRefreshSucceeded.set(widget.request.projectId, completion)
      }
      widget.settled()
    }
  }

  widgetActive(widget: WidgetEventChain, checkDeadline: boolean = true): boolean {
    if (widget.closed || widget.expired) { return false }
    if (widget instanceof WidgetActionChain && widget.dependencies.active?.() === false) { return false }
    if (checkDeadline && (!widget.grant.alive() || this.port.now() >= widget.deadline)) {
      this.expireWidgetChain(widget)
      return false
    }
    return true
  }

  postAppRefresh(projectId: string, resolveTarget: () => Promise<WidgetActionTarget | null>,
      isCurrent: () => boolean): void {
    if (this.port.disposed() || projectId.length === 0 || !isCurrent()) { return }
    let requestedAt = this.port.now()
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
    this.port.beginAppRefresh()
    this.appRefreshTail = this.appRefreshTail.then(() => this.runAppRefresh(request)).catch((error: Error): void => {
      if (!this.port.disposed()) { safe(() => console.warn('VERA-FORM APP refresh: ' + error.message)) }
    }).finally((): void => {
      if (this.appRefreshPending.get(projectId) === request) { this.appRefreshPending.delete(projectId) }
      this.port.finishAppRefresh(settle)
    })
  }

  async whenAppRefreshSettled(projectId: string): Promise<void> {
    let request = this.appRefreshPending.get(projectId)
    while (request !== undefined) {
      await request.settled
      request = this.appRefreshPending.get(projectId)
    }
  }

  cancelAppRefreshWaits(): void {
    this.appRefreshPending.forEach((request: AppRefreshRequest): void => {
      if (request.cancelWait !== null) { request.cancelWait(); request.cancelWait = null }
    })
  }

  /** Accepts a project ID for the normal throttle or an app ID for a version-specific UI fallback. */
  markAppRefreshed(key: string, at: number): void {
    this.appRefreshCompleted.forEach((completed: number, id: string): void => {
      if (at - completed >= APP_REFRESH_MIN_INTERVAL_MS) { this.appRefreshCompleted.delete(id) }
    })
    this.appRefreshCompleted.set(key, at)
  }

  private appRefreshThrottled(key: string, at: number): boolean {
    let completed = this.appRefreshCompleted.get(key)
    return completed !== undefined && at - completed < APP_REFRESH_MIN_INTERVAL_MS
  }

  consumeHeadlessAppRefresh(appId: string, stamp: string): boolean {
    const projectId = appId.split('/')[0]
    const completion = this.headlessAppRefreshSucceeded.get(projectId)
    if (completion === undefined || completion.appId !== appId || completion.stamp !== stamp) {
      return false
    }
    this.headlessAppRefreshSucceeded.delete(projectId)
    const elapsed = this.port.now() - completion.at
    return elapsed >= 0 && elapsed < APP_REFRESH_MIN_INTERVAL_MS
  }

  private appRefreshAdmitted(request: AppRefreshRequest): boolean {
    return !this.port.disposed() && this.appRefreshPending.get(request.projectId) === request && request.isCurrent() &&
      !this.appRefreshThrottled(request.projectId, this.port.now())
  }

  private async runAppRefresh(request: AppRefreshRequest): Promise<void> {
    while (this.appRefreshAdmitted(request)) {
      let target = await request.resolveTarget()
      if (target === null || !this.appRefreshAdmitted(request) ||
          this.appRefreshThrottled(target.appId, this.port.now()) || !target.current() ||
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
      const started = this.port.now()
      let refresh = new AppRefreshChain(request, target, grant, started + grant.durationMs)
      event = refresh
      let settled = new Promise<void>((resolve) => { refresh.settled = resolve })
      try {
        await this.port.acquireAppRefresh(target, refresh)
      } catch (error) {
        this.port.closeWidgetChain(refresh)
        await settled
        throw error as Error
      }
      await settled
      return
    }
  }

  widgetDiagnostic(widget: WidgetEventChain, outcome: 'executed' | 'stale' | 'rejected' | 'failed',
       reason: string, settle?: WidgetSettleResult, delivery?: WidgetSourceDeliveryResult): void {
    if (reason === 'EXPIRED') { this.expireWidgetChain(widget); return }
    if (widget instanceof AppRefreshChain) {
      if (outcome === 'failed') { safe(() => console.warn('VERA-FORM APP refresh failed: ' + reason)) }
      return
    }
    if (!(widget instanceof WidgetActionChain)) { return }
    let active = this.widgetActive(widget)
    if (outcome === 'failed' && isWidgetCommitUncertain(reason)) {
      if (widget.closed || widget.commitUncertainReported) { return }
      widget.commitUncertainReported = true
      reason = 'COMMIT_UNCERTAIN'
    } else if (!active) { return }
    safe(() => widget.dependencies.diagnostic({ action: widget.action, outcome: outcome,
      reason: reason, settle: settle, delivery: delivery }))
  }

  private async widgetCommitted(widget: WidgetActionChain, context: WidgetEntryContext, result: WidgetActorResult): Promise<void> {
    if (widget.failed || !context.alive()) { return }
    if (result.effects > 0 && widget.effect !== null && !widget.effectRejected) {
      context.enqueue('WIDGET_EFFECT')
    } else if (result.effects > 0) {
      // The turn is durably committed but its effect could not be started. The card must still show what was
      // committed, so answer with the frame first and report the dropped effect with the delivery result.
      dropWidgetEffect(widget)
      let delivery = await widgetResponse(widget, context, 'committed')
      this.widgetDiagnostic(widget, 'failed', 'EFFECT_UNAVAILABLE', undefined, delivery)
      widget.failed = true
    } else if (result.settlePending) {
      context.enqueue('WIDGET_SETTLE', result.revision)
    } else {
      let delivery = await widgetResponse(widget, context, 'committed')
      this.widgetDiagnostic(widget, 'executed', '', undefined, delivery)
    }
  }

  async runWidgetEntry(widget: WidgetActionChain, kind: 'WIDGET_ACTION' | WidgetContinuationKind,
      afterRevision: number, context: WidgetActionEntryContext): Promise<void> {
    let dependencies = widget.dependencies
    let action = widget.action
    let actor = context.actor
    try {
      if (!context.alive()) { throw new WidgetActionValidationError('EXPIRED') }
      if (!actor.ready() || !context.persistent()) { throw new WidgetActionValidationError('ACTOR_UNAVAILABLE') }
      if (kind === 'WIDGET_SETTLE') {
        let started = this.port.now()
        let settle: WidgetSettleResult
        let reason = ''
        try {
          settle = await actor.runSettleTurn!(afterRevision,
            Math.min(dependencies.settleDeadlineMs, Math.max(0, widget.deadline - this.port.now())), (): void => {
              if (!context.alive()) { throw new WidgetActionValidationError('EXPIRED') }
            })
        } catch (error) {
          let code = error instanceof AppActorTurnError ? error.code : (error as Error)?.message ?? ''
          if (isWidgetCommitUncertain(code)) { throw error as Error }
          if (!context.alive()) { throw new WidgetActionValidationError('EXPIRED') }
          if (!actor.ready() || (context.committedState() ?? null) === null) { throw error as Error }
          settle = { revision: context.committedState()!.version.revision,
            outcome: 'left', steps: 0, work: 0, durationMs: this.port.now() - started }
          reason = 'SETTLE_FAILED'
        }
        if (!context.alive()) { throw new WidgetActionValidationError('EXPIRED') }
        if (!actor.ready() || (context.committedState() ?? null) === null) {
          throw new Error('COMMIT_UNCERTAIN')
        }
        let delivery = await widgetResponse(widget, context, 'committed')
        this.widgetDiagnostic(widget, 'executed', reason, settle, delivery)
        return
      }
      let checkDeadline = (): void => {
        if (!context.alive()) { throw new WidgetActionValidationError('EXPIRED') }
      }
      if (kind === 'WIDGET_EFFECT') {
        let text = await widget.effect!
        widget.effect = null
        checkDeadline()
        let call: AppActorTurnCall = { entry: widget.effectHandler, args: [new VeraStringValue(text)], useState: true }
        let result = await actor.runWidgetEffectResult!([call], checkDeadline, checkDeadline)
        await this.widgetCommitted(widget, context, result)
        return
      }
      let current = await dependencies.refreshTarget(action)
      if (!context.alive()) { throw new WidgetActionValidationError('EXPIRED') }
      if (!current) { throw new WidgetActionValidationError('TARGET_MISMATCH', true) }
      validateWidgetSource(action, context.committedState() ?? null)
      let frame: LiveFrame | null
      try { frame = await dependencies.prepareFrame(action) }
      catch (error) {
        if (error instanceof WidgetFrameError && error.result === 'OVERRUN') {
          throw new WidgetActionValidationError('PREP_OVERRUN')
        }
        throw error as Error
      }
      if (!context.alive()) { throw new WidgetActionValidationError('EXPIRED') }
      let validateTarget = (): void => {
        if (!dependencies.targetCurrent(action)) { throw new WidgetActionValidationError('TARGET_MISMATCH', true) }
        validateWidgetSource(action, context.committedState() ?? null)
      }
      let validate = (): void => {
        checkDeadline()
        validateTarget()
      }
      validateTarget()
      if (frame === null) { throw new WidgetActionValidationError('PREP_UNAVAILABLE') }
      let calls = validateWidgetDescriptor(action, frame, context.committedState()!)
      if (calls.length === 0) {
        let delivery = await widgetResponse(widget, context, 'touch')
        this.widgetDiagnostic(widget, 'executed', '', undefined, delivery)
        return
      }
      let result = await actor.runWidgetAction!(calls, validate, checkDeadline)
      if (result.revision <= action.sourceVersion.revision) { throw new Error('COMMIT_UNCERTAIN') }
      await this.widgetCommitted(widget, context, result)
    } catch (error) {
      let alive = context.alive()
      let code = error instanceof AppActorTurnError ? error.code : (error as Error)?.message ?? ''
      if (isWidgetCommitUncertain(code)) {
        if (alive || widget.expired) { this.widgetDiagnostic(widget, 'failed', 'COMMIT_UNCERTAIN') }
        return
      }
      if (alive && committedFrameAvailable(context, error as Error)) {
        // report() has already filed the failure; the committed state still has to reach the card.
        await widgetResponse(widget, context, 'committed')
      }
      if (!alive || widget.failed) { return }
      if (error instanceof WidgetActionValidationError) {
        let delivery = error.stale || error.reason === 'PREP_OVERRUN' ?
          await widgetResponse(widget, context, 'stale') : undefined
        this.widgetDiagnostic(widget, error.stale ? 'stale' : 'rejected', error.reason, undefined, delivery)
      } else {
        this.widgetDiagnostic(widget, 'failed', code)
      }
    }
  }

  async runAppRefreshEntry(refresh: AppRefreshChain, kind: 'APP_REFRESH' | 'WIDGET_EFFECT',
      context: WidgetEntryContext, failure: (reason: string) => void): Promise<void> {
    let actor = context.actor
    let checkDeadline = (): void => {
      if (!context.alive() || this.port.now() >= refresh.effectDeadline) {
        throw new WidgetActionValidationError('EXPIRED')
      }
    }
    try {
      checkDeadline()
      if (kind === 'WIDGET_EFFECT') {
        let text = await refresh.effect!
        refresh.effect = null
        if (this.port.now() >= refresh.effectDeadline || !context.alive()) { return }
        let call: AppActorTurnCall = { entry: refresh.effectHandler, args: [new VeraStringValue(text)], useState: true }
        let result = await actor.runWidgetEffectResult!([call], checkDeadline, checkDeadline)
        if (result.effects > 0) { context.enqueue('WIDGET_EFFECT') }
        else { refresh.succeeded = true }
      } else {
        if (!actor.hasWidgetRefresh?.() || !this.appRefreshAdmitted(refresh.request) ||
            this.appRefreshThrottled(refresh.target.appId, this.port.now()) || !refresh.current()) { return }
        let validate = (): void => {
          checkDeadline()
          if (!refresh.current()) { throw new WidgetActionValidationError('TARGET_MISMATCH') }
        }
        let call: AppActorTurnCall = { entry: 'widgetRefresh', args: [], useState: true }
        let result = await actor.runWidgetAction!([call], validate, validate)
        refresh.completed = true
        if (result.effects > 0 && refresh.effect !== null) {
          context.enqueue('WIDGET_EFFECT')
        } else if (result.effects === 0) { refresh.succeeded = true }
      }
    } catch (error) {
      if (!refresh.failed && !(error instanceof WidgetActionValidationError)) { failure((error as Error).message) }
    }
  }
}
