import { abilityAccessCtrl, Callee, common } from '@kit.AbilityKit'
import { process } from '@kit.ArkTS'
import { rpc } from '@kit.IPCKit'
import { WidgetActionAdmission, WidgetActionCaller, WidgetActionEvent, WidgetActionPort } from '../runtime/WidgetActionPort'
import type { InProcessHost, HostWidgetActionDependencies, HostWidgetActionDiagnostic } from '../runtime/InProcessHost'
import { AcquireOptions, ProgramRef, RevisionedEffectRequest } from '../runtime/shared/Messages'
import { WIDGET_EFFECT_TIMEOUT_MS } from '../runtime/WidgetBackground'
import type { LiveFrame } from '../widget/CardModel'
import { WidgetAction, WidgetSourceDeliveryResult, WIDGET_ACTION_DELIVERY_ENABLED, WIDGET_ACTION_METHOD } from '../widget/WidgetAction'
import { boundProject } from './FormBindings'
import { holdSourceCard, prepareWidgetActionFrame, refreshWidgetActionTarget, respondToSourceCard, widgetActionTargetCurrent } from './FormUpdater'
import type { SourceCardHold } from './FormUpdater'
import { store } from './ProjectStore'
import { veraStateStamp } from './VeraStateStamp'
import { SOURCE_TARGET, sourceFetch } from './VeraSource'
import { hilog } from '@kit.PerformanceAnalysisKit'

const PROVISIONAL_WIDGET_SETTLE_DEADLINE_MS: number = 300

function authorizeWidgetCaller(caller: WidgetActionCaller, context: common.Context): boolean {
  try {
    if (!rpc.IPCSkeleton.isLocalCalling() || caller.tokenId <= 0 || caller.pid <= 0) { return false }
    const self = context.applicationInfo
    const selfIdentityValid = Number.isSafeInteger(self.uid) && Number.isSafeInteger(self.accessTokenId) &&
      self.uid > 0 && self.accessTokenId > 0
    if (!selfIdentityValid) {
      hilog.error(0, 'VERA', 'WIDGET_ACTION_CALLER_SELF_IDENTITY_INVALID')
      return false
    }
    const uidMatches = caller.uid === self.uid
    const tokenMatches = caller.tokenId === self.accessTokenId
    if (uidMatches && tokenMatches) { return true }
    const brokerUid = new process.ProcessManager().getUidForName('foundation')
    if (brokerUid > 0 && caller.uid === brokerUid && !tokenMatches &&
        abilityAccessCtrl.createAtManager().checkAccessTokenSync(caller.tokenId, 'ohos.permission.REQUIRE_FORM') ===
          abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) { return true }
    if (uidMatches || tokenMatches) {
      hilog.warn(0, 'VERA',
        'WIDGET_ACTION_CALLER_IDENTITY_PARTIAL uidMatch=%{public}d tokenMatch=%{public}d callerUid=%{public}d callerTokenId=%{public}d',
        uidMatches ? 1 : 0, tokenMatches ? 1 : 0, caller.uid, caller.tokenId)
    }
    hilog.warn(0, 'VERA',
      'WIDGET_ACTION_CALLER_UNTRUSTED callerUid=%{public}d callerTokenId=%{public}d callerPid=%{public}d selfUid=%{public}d selfTokenId=%{public}d brokerUid=%{public}d',
      caller.uid, caller.tokenId, caller.pid, self.uid, self.accessTokenId, brokerUid)
    return false
  } catch {
    hilog.error(0, 'VERA', 'WIDGET_ACTION_CALLER_IDENTITY_UNAVAILABLE')
    return false
  }
}

const PROVISIONAL_WIDGET_EFFECT_RESULT_RESERVE_MS: number = 1000

export const WIDGET_ACTION_CALL_METHOD: string = WIDGET_ACTION_METHOD

class WidgetActionReply implements rpc.Parcelable {
  marshalling(parcel: rpc.MessageSequence): boolean {
    try {
      parcel.writeInt(-1)
      return true
    } catch { return false }
  }

  unmarshalling(_parcel: rpc.MessageSequence): boolean { return false }
}

class CallWidgetActionDependencies implements HostWidgetActionDependencies {
  active: () => boolean
  private current: () => boolean
  private action: WidgetAction
  private report: (event: HostWidgetActionDiagnostic) => void
  settleDeadlineMs: number = PROVISIONAL_WIDGET_SETTLE_DEADLINE_MS
  effectTimeoutMs: number = WIDGET_EFFECT_TIMEOUT_MS
  effectResultReserveMs: number = PROVISIONAL_WIDGET_EFFECT_RESULT_RESERVE_MS

  constructor(action: WidgetAction, active: () => boolean, current: () => boolean,
      report: (event: HostWidgetActionDiagnostic) => void) {
    this.action = action
    this.active = active
    this.current = current
    this.report = report
  }

  async refreshTarget(candidate: WidgetAction): Promise<boolean> {
    return this.current() && await refreshWidgetActionTarget(candidate) && this.current()
  }

  targetCurrent(candidate: WidgetAction): boolean {
    return this.current() && widgetActionTargetCurrent(candidate)
  }

  async prepareFrame(candidate: WidgetAction): Promise<LiveFrame | null> {
    return this.current() ? await prepareWidgetActionFrame(candidate) : null
  }

  holdSource(formId: string): SourceCardHold {
    return holdSourceCard(formId)
  }

  respond(formId: string, response: 'touch' | 'committed' | 'stale', alive: () => boolean,
      hold: SourceCardHold): Promise<WidgetSourceDeliveryResult> {
    return respondToSourceCard(formId, response, (): boolean => this.active() && alive(), hold, this.action)
  }

  effect(request: RevisionedEffectRequest): Promise<string> {
    if (request.rawTarget !== SOURCE_TARGET || request.resultHandler.length === 0 || request.params.length % 2 !== 0) {
      return Promise.reject(new Error('EFFECT_UNAVAILABLE'))
    }
    const params = new Map<string, string>()
    for (let i = 0; i < request.params.length; i += 2) { params.set(request.params[i], request.params[i + 1]) }
    return sourceFetch(params)
  }

  diagnostic(event: HostWidgetActionDiagnostic): void {
    this.report(event)
  }
}

async function enqueueWidgetAction(host: InProcessHost, event: WidgetActionEvent,
    active: () => boolean): Promise<WidgetActionAdmission> {
  const action = event.action
  const started = Date.now()
  let reported = false
  const kind = action.actionId === '#touch' ? 'touch' : action.params.on !== undefined ? 'switch' :
    action.params.x !== undefined ? 'surface' : 'fixed'
  const diagnostic = (event: HostWidgetActionDiagnostic): void => {
    reported = true
    const settle = event.settle
    const reason = /^[A-Z][A-Z0-9_]{0,63}$/.test(event.reason) ? event.reason : event.reason.length === 0 ? '' : 'ACTION_FAILED'
    try {
      hilog.info(0, 'VERA', 'WIDGET_ACTION appId=%{public}s subtype=%{public}d kind=%{public}s outcome=%{public}s reason=%{public}s delivery=%{public}s durationMs=%{public}d settle=%{public}s steps=%{public}d work=%{public}d settleMs=%{public}d',
        action.appId, action.subtype, kind, event.outcome, reason, event.delivery ?? '',
        Math.max(0, Date.now() - started), settle?.outcome ?? 'none', settle?.steps ?? 0, settle?.work ?? 0, settle?.durationMs ?? 0)
    } catch {}
  }
  const reject = (reason: string): WidgetActionAdmission => {
    if (!reported) { diagnostic({ action: action, outcome: 'rejected', reason: reason }) }
    return { outcome: 'rejected', reason: reason }
  }
  if (!active()) { return reject('INACTIVE') }
  const projectId = action.appId.split('/')[0]
  const project = store.getProject(projectId)
  const version = project === null ? null : store.getVersion(projectId, action.versionId)
  if (version === null || version.id !== action.versionId || version.vbc2.length === 0) {
    return reject('ACTOR_UNAVAILABLE')
  }
  const current = (): boolean => active() && store.getProject(projectId)?.createdAt === project?.createdAt &&
    store.getVersion(projectId, action.versionId)?.vbc2 === version.vbc2
  if (!current()) { return reject('INACTIVE') }
  try { store.assertStateAdmission(action.appId) } catch { return reject('ACTOR_UNAVAILABLE') }
  const program: ProgramRef = { vbc2: version.vbc2, stamp: veraStateStamp(version.vbc2) }
  const options: AcquireOptions = { mode: 'LIVE_PERSISTENT', persistKey: action.appId, seedState: '' }
  const dependencies = new CallWidgetActionDependencies(action, active, current, diagnostic)
  const result = await host.acquireWidgetAction(program, options, action, dependencies, 'CALL_BEST_EFFORT')
  if (result.status === 'ACCEPTED') { return { outcome: 'enqueued', reason: '' } }
  return reject(result.status === 'REJECTED' ? result.reason : result.status)
}

export function registerWidgetActionCall(callee: Callee, context: common.Context, host: InProcessHost): (() => void) | null {
  if (!WIDGET_ACTION_DELIVERY_ENABLED) { return null }
  let disposed: boolean = false
  let port: WidgetActionPort
  try {
    port = new WidgetActionPort({
      authorize: (caller: WidgetActionCaller): boolean => authorizeWidgetCaller(caller, context),
      boundProject: async (formId: string): Promise<string> => {
        if (disposed) { return '' }
        let projectId: string = await boundProject(context, formId)
        return disposed ? '' : projectId
      },
      enqueue: (event: WidgetActionEvent): Promise<WidgetActionAdmission> => enqueueWidgetAction(host, event, (): boolean => !disposed)
    })
  } catch { return null }
  let cleanup = (): void => {
    if (disposed) { return }
    disposed = true
    try { port.dispose() } catch {}
    try { callee.off(WIDGET_ACTION_CALL_METHOD) } catch {}
  }
  try {
    callee.on(WIDGET_ACTION_CALL_METHOD, (data: rpc.MessageSequence): rpc.Parcelable => {
      let reply = new WidgetActionReply()
      if (disposed) { return reply }
      try {
        let caller: WidgetActionCaller = {
          uid: rpc.IPCSkeleton.getCallingUid(),
          pid: rpc.IPCSkeleton.getCallingPid(),
          tokenId: rpc.IPCSkeleton.getCallingTokenId()
        }
        let text: string = data.readString()
        if (disposed) { return reply }
        port.receive(text, caller).then((admission: WidgetActionAdmission): void => {
          if (admission.outcome === 'rejected' && admission.reason !== 'UNAUTHORIZED') {
            hilog.warn(0, 'VERA', 'WIDGET_ACTION_CALL_REJECTED reason=%{public}s', admission.reason)
          }
        }).catch((): void => {
          hilog.warn(0, 'VERA', 'WIDGET_ACTION_CALL_DISPATCH_FAILED')
        })
      } catch {}
      return reply
    })
  } catch {
    cleanup()
    return null
  }
  return cleanup
}
