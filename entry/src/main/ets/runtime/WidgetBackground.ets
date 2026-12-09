import { backgroundTaskManager } from '@kit.BackgroundTasksKit'
import { systemDateTime } from '@kit.BasicServicesKit'

export const WIDGET_ACTION_MAX_MS: number = 10000
export const WIDGET_EFFECT_TIMEOUT_MS: number = 5000

export type BackgroundEvent = 'BG_BEGIN' | 'BG_GRANT' | 'BG_EXPIRED' | 'BG_CANCEL' | 'BG_TIMER_FAILED' | 'BG_SETTLED'
export type BackgroundOutcome = 'NONE' | 'GRANTED' | 'REFUSED' | 'UNAVAILABLE' | 'INVALID' | 'CALLBACK' |
  'TIMER' | 'CANCELLED' | 'FAILED' | 'HOST_RESOLVED' | 'HOST_REJECTED'
type BackgroundDiagnostic = (event: BackgroundEvent, outcome: BackgroundOutcome, expired?: boolean) => void

function report(diagnostic: BackgroundDiagnostic | undefined, event: BackgroundEvent, outcome: BackgroundOutcome,
    expired?: boolean): void {
  try { diagnostic?.(event, outcome, expired) } catch {}
}

export interface WidgetBackgroundGrant {
  readonly durationMs: number
  alive: () => boolean
  remainingMs: () => number
  release: () => void
}

function now(): number {
  const value = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)
  if (!Number.isFinite(value) || value < 0) { throw new Error('Invalid background clock') }
  return value
}

function requestGrant(reason: string, maximumMs: number, onExpire: () => void,
    onRelease: () => void, diagnostic?: BackgroundDiagnostic): WidgetBackgroundGrant | null {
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
      } catch {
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
  } catch {
    if (!grantReported) { report(diagnostic, 'BG_GRANT', unavailable ? 'UNAVAILABLE' : 'REFUSED') }
    cancel()
    return null
  }
}

class WidgetBackground {
  private action: WidgetBackgroundGrant | null = null
  private acquiringAction: boolean = false
  private queuedCheckpoint: Promise<void> | null = null
  private runningCheckpoint: Promise<void> | null = null
  private checkpointWake: (() => void) | null = null

  private wakeCheckpoint(): void {
    if (this.action !== null || this.acquiringAction) { return }
    const wake = this.checkpointWake
    this.checkpointWake = null
    if (wake !== null) { wake() }
  }

  busy(): boolean {
    return this.action !== null || this.acquiringAction || this.queuedCheckpoint !== null || this.runningCheckpoint !== null
  }

  acquireAction(onExpire: () => void): WidgetBackgroundGrant | null {
    if (this.busy()) { return null }
    this.acquiringAction = true
    try {
      const grant: WidgetBackgroundGrant | null = requestGrant('VERA widget action', WIDGET_ACTION_MAX_MS, onExpire, (): void => {
        if (this.action !== grant) { return }
        this.action = null
        this.wakeCheckpoint()
      })
      this.action = grant
      return grant
    } finally {
      this.acquiringAction = false
      this.wakeCheckpoint()
    }
  }

  checkpoint(work: (grant: WidgetBackgroundGrant | null) => Promise<void>, diagnostic?: BackgroundDiagnostic): Promise<void> {
    if (this.queuedCheckpoint !== null) { return this.queuedCheckpoint }
    const previous = this.runningCheckpoint
    const pending: Promise<void> = Promise.resolve().then(async (): Promise<void> => {
      if (previous !== null) {
        try { await previous } catch {}
      }
      if (this.action !== null || this.acquiringAction) {
        await new Promise<void>((resolve: () => void): void => { this.checkpointWake = resolve })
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
      }
    })
    this.queuedCheckpoint = pending
    report(diagnostic, 'BG_BEGIN', 'NONE')
    return pending
  }
}

export const widgetBackground = new WidgetBackground()
