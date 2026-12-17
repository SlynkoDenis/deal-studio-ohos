import { backgroundTaskManager } from '@kit.BackgroundTasksKit'
import { BusinessError, systemDateTime } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

export const WIDGET_ACTION_MAX_MS: number = 10000
export const WIDGET_EFFECT_TIMEOUT_MS: number = 5000
export const APP_REFRESH_MIN_INTERVAL_MS: number = 60_000

export type BackgroundEvent = 'BG_BEGIN' | 'BG_GRANT' | 'BG_EXPIRED' | 'BG_CANCEL' | 'BG_TIMER_FAILED' | 'BG_SETTLED'
export type BackgroundOutcome = 'NONE' | 'GRANTED' | 'REFUSED' | 'UNAVAILABLE' | 'INVALID' | 'CALLBACK' |
  'TIMER' | 'CANCELLED' | 'FAILED' | 'HOST_RESOLVED' | 'HOST_REJECTED'
type BackgroundDiagnostic = (event: BackgroundEvent, outcome: BackgroundOutcome, expired?: boolean) => void

function report(diagnostic: BackgroundDiagnostic | undefined, event: BackgroundEvent, outcome: BackgroundOutcome,
    expired?: boolean): void {
  try { diagnostic?.(event, outcome, expired) } catch {}
}

export interface WidgetBackgroundGrant {
  readonly protection: 'SYSTEM' | 'BEST_EFFORT'
  readonly durationMs: number
  alive: () => boolean
  remainingMs: () => number
  release: () => void
}

export interface WidgetBackgroundAcquireSuccess {
  status: 'ACQUIRED'
  grant: WidgetBackgroundGrant
}

export interface WidgetBackgroundAcquireBusy {
  status: 'BUSY'
}

export interface WidgetBackgroundAcquireDenied {
  status: 'DENIED'
}

export type WidgetBackgroundAcquireResult =
  | WidgetBackgroundAcquireSuccess
  | WidgetBackgroundAcquireBusy
  | WidgetBackgroundAcquireDenied

export interface WidgetBackgroundWait {
  promise: Promise<void>
  cancel: () => void
}

function now(): number {
  const value = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)
  if (!Number.isFinite(value) || value < 0) { throw new Error('Invalid background clock') }
  return value
}

function logGrantFailure(reason: string, operation: string, error: BusinessError): void {
  try {
    hilog.warn(0, 'VERA', 'WIDGET_BACKGROUND_FAILURE reason=%{public}s operation=%{public}s code=%{public}d message=%{public}s',
      reason, operation, Number.isSafeInteger(error?.code) ? error.code : -1,
      typeof error?.message === 'string' ? error.message.slice(0, 256) : '')
  } catch {}
}

function isBackgroundWindowRefusal(error: BusinessError): boolean {
  const message = error?.message
  if (typeof message !== 'string') { return false }
  const reason = 'Request is not allow after the preset time of entering background.'
  const full = 'Transient task verification failed. ' + reason
  const native = message === 'BussinessError 9900002: ' + full || message === 'BusinessError 9900002: ' + full
  const code = error.code as number | string | undefined
  return (code === 9900002 && (message === reason || message === full || native)) ||
    (native && (code === '9900002' || code === undefined))
}

function requestGrant(reason: string, maximumMs: number, onExpire: () => void,
    onRelease: () => void, diagnostic?: BackgroundDiagnostic, allowBestEffort: boolean = false): WidgetBackgroundGrant | null {
  let requestId = -1
  let timer: number | null = null
  let expired = false
  let released = false
  let admitted = false
  let durationMs = 0
  let deadline = 0
  const cancel = (): void => {
    if (timer !== null) {
      const handle = timer
      timer = null
      try { clearTimeout(handle) } catch {}
    }
    if (requestId >= 0) {
      const id = requestId
      requestId = -1
      try {
        backgroundTaskManager.cancelSuspendDelay(id)
        report(diagnostic, 'BG_CANCEL', 'CANCELLED', expired)
      } catch (error) {
        logGrantFailure(reason, 'cancel', error as BusinessError)
        report(diagnostic, 'BG_CANCEL', 'FAILED', expired)
      }
    }
  }
  const expire = (outcome: BackgroundOutcome): void => {
    if (expired || released) { return }
    expired = true
    report(diagnostic, 'BG_EXPIRED', outcome, true)
    cancel()
    if (admitted) {
      try { onExpire() } catch {}
    }
  }
  let grantReported = false
  let unavailable = false
  try {
    const started = now()
    unavailable = typeof backgroundTaskManager.requestSuspendDelay !== 'function'
    let protection: 'SYSTEM' | 'BEST_EFFORT' = 'SYSTEM'
    try {
      const resource = backgroundTaskManager.requestSuspendDelay(reason, (): void => expire('CALLBACK'))
      if (resource !== null && resource !== undefined &&
          Number.isSafeInteger(resource.requestId) && resource.requestId >= 0) {
        requestId = resource.requestId
      }
      const valid = requestId >= 0 && Number.isFinite(resource.actualDelayTime) && resource.actualDelayTime > 0
      grantReported = true
      report(diagnostic, 'BG_GRANT', valid ? 'GRANTED' : 'INVALID', requestId >= 0 || expired ? expired : undefined)
      if (!valid || expired) {
        cancel()
        return null
      }
      durationMs = Math.min(resource.actualDelayTime, maximumMs)
    } catch (error) {
      if (!allowBestEffort || unavailable || grantReported || expired || requestId >= 0 ||
          !isBackgroundWindowRefusal(error as BusinessError)) { throw error as Error }
      grantReported = true
      logGrantFailure(reason, 'request', error as BusinessError)
      report(diagnostic, 'BG_GRANT', 'REFUSED')
      protection = 'BEST_EFFORT'
      durationMs = maximumMs
    }
    deadline = started + durationMs
    const remaining = deadline - now()
    if (remaining <= 0) {
      expire('TIMER')
      return null
    }
    try {
      timer = setTimeout((): void => expire('TIMER'), remaining)
      if (timer === null || timer === undefined ||
          (typeof timer === 'number' && (!Number.isSafeInteger(timer) || timer < 0))) {
        throw new Error('Invalid background timer')
      }
    } catch {
      report(diagnostic, 'BG_TIMER_FAILED', 'FAILED', expired)
      cancel()
      return null
    }
    if (expired || now() >= deadline) {
      expire('TIMER')
      cancel()
      return null
    }
    admitted = true
    if (protection === 'BEST_EFFORT') {
      try { hilog.warn(0, 'VERA', 'WIDGET_BACKGROUND_BEST_EFFORT reason=%{public}s durationMs=%{public}d', reason, durationMs) } catch {}
    }
    const remainingMs = (): number => {
      if (expired || released) { return 0 }
      try {
        const remaining = deadline - now()
        if (remaining > 0) { return remaining }
      } catch {}
      expire('TIMER')
      return 0
    }
    const grant: WidgetBackgroundGrant = {
      protection: protection,
      durationMs: durationMs,
      alive: (): boolean => remainingMs() > 0,
      remainingMs: remainingMs,
      release: (): void => {
        if (released) { return }
        released = true
        cancel()
        onRelease()
      }
    }
    return grant
  } catch (error) {
    if (!grantReported) {
      logGrantFailure(reason, 'request', error as BusinessError)
      report(diagnostic, 'BG_GRANT', unavailable ? 'UNAVAILABLE' : 'REFUSED')
    }
    cancel()
    return null
  }
}

class WidgetBackground {
  private action: WidgetBackgroundGrant | null = null
  private acquiringAction: boolean = false
  private queuedCheckpoint: Promise<void> | null = null
  private runningCheckpoint: Promise<void> | null = null
  private availableWaiters: Set<() => void> = new Set<() => void>()

  private notifyAvailable(): void {
    if (this.busy()) { return }
    const waiters = Array.from(this.availableWaiters)
    this.availableWaiters.clear()
    waiters.forEach((wake: () => void): void => wake())
  }

  waitForAvailability(): WidgetBackgroundWait {
    if (!this.busy()) {
      const completedWait: WidgetBackgroundWait = {
        promise: Promise.resolve(),
        cancel: (): void => {}
      }
      return completedWait
    }
    let resolvePromise: () => void = (): void => {}
    let settled = false
    const promise = new Promise<void>((resolve: () => void): void => { resolvePromise = resolve })
    const wake = (): void => {
      if (settled) { return }
      settled = true
      this.availableWaiters.delete(wake)
      resolvePromise()
    }
    this.availableWaiters.add(wake)
    if (!this.busy()) { wake() }
    return { promise: promise, cancel: wake } as WidgetBackgroundWait
  }

  busy(): boolean {
    return this.action !== null || this.acquiringAction || this.queuedCheckpoint !== null || this.runningCheckpoint !== null
  }

  tryAcquireAction(onExpire: () => void, allowBestEffort: boolean = false): WidgetBackgroundAcquireResult {
    if (this.busy()) {
      const result: WidgetBackgroundAcquireBusy = { status: 'BUSY' }
      return result
    }
    this.acquiringAction = true
    try {
      let grant: WidgetBackgroundGrant | null = null
      grant = requestGrant('VERA widget action', WIDGET_ACTION_MAX_MS, onExpire, (): void => {
        if (this.action !== grant) { return }
        this.action = null
        this.notifyAvailable()
      }, undefined, allowBestEffort)
      this.action = grant

      if (grant === null) {
        const result: WidgetBackgroundAcquireDenied = { status: 'DENIED' }
        return result
      }

      const result: WidgetBackgroundAcquireSuccess = {
        status: 'ACQUIRED',
        grant: grant
      }
      return result
    } finally {
      this.acquiringAction = false
    }
  }

  acquireAction(onExpire: () => void, allowBestEffort: boolean = false): WidgetBackgroundGrant | null {
    const result = this.tryAcquireAction(onExpire, allowBestEffort)
    return result.status === 'ACQUIRED' ? result.grant : null
  }

  /**
   * The checkpoint never waits for a widget action. Its grant is requested at once, because the window after entering the
   * background is short and a late request is refused, and the work is ordered behind the action's own turn by the actors'
   * mailboxes (an action commits durably, so there is nothing of it to wait for). Waiting for the action's grant to be released
   * let one stalled action chain block the final save and the card flush for good. While a checkpoint is queued or running,
   * new actions are still answered BUSY.
   */
  checkpoint(work: (grant: WidgetBackgroundGrant | null) => Promise<void>, diagnostic?: BackgroundDiagnostic): Promise<void> {
    if (this.queuedCheckpoint !== null) { return this.queuedCheckpoint }
    const previous = this.runningCheckpoint
    const pending: Promise<void> = Promise.resolve().then(async (): Promise<void> => {
      if (previous !== null) {
        try { await previous } catch {}
      }
      this.runningCheckpoint = pending
      this.queuedCheckpoint = null
      let grant: WidgetBackgroundGrant | null = null
      let expired = false
      let resolved = false
      let settled = false
      const observe: BackgroundDiagnostic = (event: BackgroundEvent, outcome: BackgroundOutcome, observed?: boolean): void => {
        if (settled) { return }
        if (observed === true) { expired = true }
        report(diagnostic, event, outcome, observed)
      }
      try {
        grant = requestGrant('VERA state checkpoint', 2147483647, (): void => {}, (): void => {}, observe)
        await work(grant)
        resolved = true
      } finally {
        if (grant !== null) { grant.release() }
        settled = true
        report(diagnostic, 'BG_SETTLED', resolved ? 'HOST_RESOLVED' : 'HOST_REJECTED', expired)
        this.runningCheckpoint = null
        this.notifyAvailable()
      }
    })
    this.queuedCheckpoint = pending
    report(diagnostic, 'BG_BEGIN', 'NONE')
    return pending
  }
}

export const widgetBackground = new WidgetBackground()
