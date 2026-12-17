import { common } from '@kit.AbilityKit'
import { formBindingData, formProvider } from '@kit.FormKit'
import { store } from './ProjectStore'
import { LiveFrame } from '../widget/CardModel'
import { WidgetAction, WidgetSourceDeliveryResult } from '../widget/WidgetAction'
import type { AcquireOptions, ProgramRef } from '../runtime/shared/Messages'
import { deserializeVbc2 } from './VeraInterpreter'
import { WidgetActionValidationError } from '../runtime/WidgetActionValidation'
import { veraStateStamp } from './VeraStateStamp'
import { formBindings, refreshFormBindings, setFormRegistryChanged } from './FormBindings'
import { strictFormRefresh, formRenderNow, FORM_RENDER_BUDGET_MS } from './LiveFormService'
import { AbilityContext } from './VeraPermissions'
import { CardReadIdentity, CardSourceUnavailableError, setCardFrameCommittedReader, frameNow,
  invalidateCardReads, forgetCardSources, trimPreparedSources, purgeWidgetSnapshots, prepareMainBinding, removedAppBinding, sourceCurrent,
  cacheDelivered, markPendingCardProgram, matchPendingCardProgram, clearPendingCardProgram, newBatch,
  cardRefreshDiagnostic, track, pendingSnapshotWrites, hasPendingSnapshotWrites } from './FormCardFrames'
import type { CardRefreshCommittedReader, CardBatch, MainCardBinding } from './FormCardFrames'
import { beginCardRequest, endCardRequest, reservePublication, publicationCurrent, publicationWork,
  holdSourceCardForPublication, sourceCardAllowed, requestAllowsCard, alreadyDelivered, rememberDelivered,
  forgetDeliveredCards, pruneCardPublications } from './FormCardPublication'
import type { CardRequest, SourceCardHold } from './FormCardPublication'

export { sweepWidgetSnapshots } from './FormCardFrames'
export type { CardRefreshCommittedReader } from './FormCardFrames'
export type { SourceCardHold } from './FormCardPublication'

export type CardRefreshAppBarrier = (projectId: string) => Promise<void> | null | undefined

let waitForAppRefresh: CardRefreshAppBarrier | null = null

export function configureCardRefreshAppBarrier(reader: CardRefreshAppBarrier): void {
  waitForAppRefresh = reader
}

export function configureCardRefreshCommittedReader(reader: CardRefreshCommittedReader): void {
  setCardFrameCommittedReader(reader)
  setFormRegistryChanged(pruneWidgetCaches)
}

async function refreshMainBindings(): Promise<void> {
  let context: common.UIAbilityContext | null = AbilityContext.value
  if (context === null) { throw new Error('Main ability context is unavailable') }
  await refreshFormBindings(context)
}

export function buildFormBinding(): formBindingData.FormBindingData {
  let projects = store.listProjects()
  let arr: Record<string, string>[] = []
  for (let p of projects) {
    let item: Record<string, string> = {}
    item['id'] = p.id
    item['name'] = p.name
    item['icon'] = p.icon
    arr.push(item)
  }
  let obj: Record<string, Object> = {}
  obj['count'] = arr.length
  obj['hasProjects'] = arr.length > 0
  obj['projects'] = arr
  return formBindingData.createFormBindingData(obj)
}

const activeUpdates: Set<Promise<void>> = new Set<Promise<void>>()
const CARD_UNAVAILABLE_RETRY_LIMIT: number = 3
const unavailableRetries: Map<string, number> = new Map<string, number>()

function forgetWidgetSources(projectId: string, versionId?: string, keepAppId: string = ''): void {
  let matches = (appId: string): boolean => appId !== keepAppId &&
    (versionId === undefined ? appId.startsWith(projectId + '/') : appId === projectId + '/' + versionId)
  invalidateCardReads(matches)
  forgetDeliveredCards(matches)
  forgetCardSources(projectId, matches)
  resetUnavailableCard(projectId)
}

export function removeWidgetState(projectId: string, versionId?: string): void {
  forgetWidgetSources(projectId, versionId)
  if (versionId === undefined) { pendingProjects.delete(projectId) }
  trimPreparedSources()
  purgeWidgetSnapshots(projectId, versionId)
  if (versionId === undefined && store.getProject(projectId) === null) {
    refreshBoundProject(projectId, '', true, false, undefined, 'delete').catch((error: Error): void => {
      console.warn('VERA-FORM project removal refresh: ' + error.message)
    })
  }
}

function pruneWidgetCaches(): void {
  pruneCardPublications(new Set<string>(formBindings.runningIds()))
  trimPreparedSources()
}

export function prepareInitialLiveBinding(projectId: string): Promise<formBindingData.FormBindingData> {
  let identity = new CardReadIdentity(projectId, '')
  let current = (): boolean => identity.current()
  identity.retain()
  return track((async (): Promise<formBindingData.FormBindingData> => {
    try {
      let data = await prepareMainBinding(identity, current, newBatch(), resetUnavailableCard, true, true)
      if (!current() || !sourceCurrent(identity, data.source)) { throw new Error('Widget refresh superseded') }
      return data.binding
    } finally { identity.release() }
  })(), activeUpdates)
}

export function holdSourceCard(formId: string): SourceCardHold {
  return holdSourceCardForPublication(formId, (releasedFormId: string): void => {
    pendingSourceCards.add(releasedFormId)
    armRefreshTimer()
  })
}

export interface WidgetActionTarget {
  appId: string
  program: ProgramRef
  options: AcquireOptions
  current: () => boolean
}

interface AppRefreshCapability {
  vbc2: string
  declared: boolean
}

const APP_REFRESH_CAPABILITY_LIMIT: number = 8
const appRefreshCapabilities: Map<string, AppRefreshCapability> = new Map<string, AppRefreshCapability>()

/**
 * Whether the program declares both widget and widgetRefresh. The answer depends only on the bytecode, so it is
 * computed once per (appId, vbc2) instead of deserializing the whole program on every open or foreground; the
 * negative answer, the common one, is cached too. Small LRU: an entry holds a reference to the program text.
 */
function declaresWidgetRefresh(appId: string, vbc2: string): boolean {
  const known = appRefreshCapabilities.get(appId)
  if (known !== undefined && known.vbc2 === vbc2) {
    appRefreshCapabilities.delete(appId)
    appRefreshCapabilities.set(appId, known)
    return known.declared
  }
  const functions = deserializeVbc2(vbc2).functions
  const declared = functions.some((fn): boolean => fn.name === 'widget') &&
    functions.some((fn): boolean => fn.name === 'widgetRefresh')
  appRefreshCapabilities.delete(appId)
  appRefreshCapabilities.set(appId, { vbc2: vbc2, declared: declared })
  if (appRefreshCapabilities.size > APP_REFRESH_CAPABILITY_LIMIT) {
    for (let oldest of appRefreshCapabilities.keys()) {
      appRefreshCapabilities.delete(oldest)
      break
    }
  }
  return declared
}

/**
 * The actor the APP or headless refresh would refresh, or null when no card is bound to this project's latest
 * version or the program has nothing for a refresh to run: the decision both the refresh itself and a resuming UI
 * lease make, so they agree on whether the resume is already covered.
 */
async function appRefreshTargetAppId(projectId: string): Promise<string | null> {
  if (projectId.length === 0) { return null }
  await refreshMainBindings()
  if (formBindings.formsFor(projectId).length === 0) { return null }
  const project = store.getProject(projectId)
  if (project === null) { return null }
  const version = store.getLatestVersion(projectId)
  if (version === null || version.vbc2.length === 0) { return null }
  const appId = projectId + '/' + version.id
  return declaresWidgetRefresh(appId, version.vbc2) ? appId : null
}

/**
 * Whether the APP or headless refresh covers this exact actor. A resuming UI lease may then leave the refresh to
 * it; when this is false (no card, an older version open, no widgetRefresh) the actor has to refresh itself.
 */
export async function appRefreshCovers(appId: string): Promise<boolean> {
  const slash = appId.lastIndexOf('/')
  if (slash <= 0) { return false }
  return (await appRefreshTargetAppId(appId.slice(0, slash))) === appId
}

export async function resolveAppRefreshTarget(projectId: string, isCurrent: () => boolean): Promise<WidgetActionTarget | null> {
  if (projectId.length === 0 || !isCurrent()) { return null }
  try {
    const targetId = await appRefreshTargetAppId(projectId)
    if (!isCurrent() || targetId === null) { return null }
    const project = store.getProject(projectId)
    if (project === null) { return null }
    const version = store.getLatestVersion(projectId)
    if (version === null || version.vbc2.length === 0) { return null }
    const createdAt = project.createdAt
    const versionId = version.id
    const vbc2 = version.vbc2
    const appId = projectId + '/' + versionId
    if (appId !== targetId || !declaresWidgetRefresh(appId, vbc2)) { return null }
    const program: ProgramRef = { vbc2: vbc2, stamp: veraStateStamp(vbc2) }
    const options: AcquireOptions = { mode: 'LIVE_PERSISTENT', persistKey: appId, seedState: '' }
    const current = (): boolean => {
      if (!isCurrent()) { return false }
      try {
        if (formBindings.formsFor(projectId).length === 0 || store.getProject(projectId)?.createdAt !== createdAt) {
          return false
        }
        const live = store.getLatestVersion(projectId)
        return live !== null && live.id === versionId && live.vbc2 === vbc2
      } catch { return false }
    }
    const target: WidgetActionTarget = { appId: appId, program: program, options: options, current: current }
    return target
  } catch (error) {
    if (isCurrent()) { console.warn('VERA-FORM APP refresh target: ' + (error as Error).message) }
    return null
  }
}

/**
 * The registries behind an action cannot be read: the action is rejected without running anything, with the same
 * reason the Port gives when it cannot resolve the form (otherwise the host reports a generic failure).
 */
async function refreshActionBindings(): Promise<void> {
  try { await refreshMainBindings() }
  catch (_) { throw new WidgetActionValidationError('BINDING_UNAVAILABLE') }
}

/**
 * One registry read per action: the read that refreshWidgetActionTarget has just made serves prepareWidgetActionFrame too
 * (a Task Pool round trip and a form-manager call each). Only one widget action chain runs at a time, so one slot is enough.
 */
let bindingsFreshFor: WidgetAction | null = null

export async function refreshWidgetActionTarget(action: WidgetAction): Promise<boolean> {
  bindingsFreshFor = null
  await refreshActionBindings()
  const current = widgetActionTargetCurrent(action)
  bindingsFreshFor = current ? action : null
  return current
}

export function widgetActionTargetCurrent(action: WidgetAction): boolean {
  let projectId = formBindings.projectFor(action.formId)
  if (projectId.length === 0 || formBindings.dimensionFor(action.formId) !== action.subtype) { return false }
  let project = store.getProject(projectId)
  let version = project !== null ? store.getLatestVersion(projectId) : null
  return version !== null && version.id === action.versionId && projectId + '/' + version.id === action.appId &&
    version.vbc2.length > 0 && action.sourceVersion.versionId === version.id &&
    action.sourceVersion.stamp === veraStateStamp(version.vbc2)
}

export async function prepareWidgetActionFrame(action: WidgetAction): Promise<LiveFrame | null> {
  if (bindingsFreshFor === action) { bindingsFreshFor = null }
  else { await refreshActionBindings() }
  if (!widgetActionTargetCurrent(action)) { return null }
  let identity = new CardReadIdentity(formBindings.projectFor(action.formId), action.formId)
  let current = (): boolean => identity.current() && widgetActionTargetCurrent(action)
  identity.retain()
  try {
    let data = await prepareMainBinding(identity, current, newBatch(), resetUnavailableCard, true, false, false)
    if (!current()) { return null }
    if (!sourceCurrent(identity, data.source)) { throw new Error('Widget refresh superseded') }
    if (!data.frame.live || data.frame.sourceVersion === undefined) { return null }
    // Read-only for the caller: the frame is shared with the resident frame cache, which is copy-on-write.
    return data.frame
  } catch (error) {
    if (!current()) { return null }
    throw error as Error
  } finally { identity.release() }
}

export function respondToSourceCard(formId: string, response: 'touch' | 'committed' | 'stale',
    alive: () => boolean, hold?: SourceCardHold,
    expected?: WidgetAction): Promise<WidgetSourceDeliveryResult> {
  let sourceHold = hold === undefined && sourceCardAllowed(formId) ? holdSourceCard(formId) : hold
  let request = beginCardRequest(true)
  let batch = newBatch()
  batch.cards = 1
  return track((async (): Promise<WidgetSourceDeliveryResult> => {
    let identity: CardReadIdentity | null = null
    let current = (): boolean => alive() && sourceCardAllowed(formId, sourceHold)
    try {
      if (!current()) { return 'superseded' }
      if (response !== 'stale' && (expected === undefined || expected.formId !== formId)) { return 'failed' }
      await refreshMainBindings()
      if (!current()) { return 'superseded' }
      let projectId = formBindings.projectFor(formId)
      if (projectId.length === 0) { return 'unbound' }
      if (response !== 'stale' && !widgetActionTargetCurrent(expected!)) { return 'superseded' }
      const publication = reservePublication(formId, request)
      if (publication === null) { return 'superseded' }
      identity = new CardReadIdentity(projectId, formId)
      let target = identity
      current = (): boolean => alive() && sourceCardAllowed(formId, sourceHold) &&
        publicationCurrent(formId, publication) && target.current() &&
        (response === 'stale' || widgetActionTargetCurrent(expected!))
      identity.retain()
      return await publicationWork(publication, async (ready: Promise<void>): Promise<'delivered' | 'superseded' | 'failed'> => {
        let data = await prepareMainBinding(target, current, batch, resetUnavailableCard, true, false, false)
        if (!current()) { return 'superseded' }
        await ready
        if (!current()) { return 'superseded' }
        await refreshMainBindings()
        if (!current() || !sourceCurrent(target, data.source)) { return 'superseded' }
        if (response !== 'stale' && (!data.frame.live || data.frame.sourceVersion === undefined)) { return 'failed' }
        if (response === 'touch') {
          let source = data.frame.sourceVersion!
          let validated = expected!.sourceVersion
          if (source.versionId !== validated.versionId || source.stamp !== validated.stamp ||
              source.revision !== validated.revision || source.stateDigest !== validated.stateDigest) { return 'superseded' }
        }
        try { await formProvider.updateForm(formId, data.binding) }
        catch (error) { batch.updateFormErrors++; throw error as Error }
        if (!current() || !sourceCurrent(target, data.source)) { return 'superseded' }
        rememberDelivered(target, data.frame)
        if (response !== 'touch') { await cacheDelivered(target, data, current, batch) }
        return current() ? 'delivered' : 'superseded'
      })
    } catch (_error) {
      return current() ? 'failed' : 'superseded'
    } finally {
      identity?.release()
      endCardRequest(request)
      if (hold === undefined) { sourceHold?.release() }
      cardRefreshDiagnostic(batch, 'action')
    }
  })(), activeUpdates)
}

async function updateCardById(formId: string, live: boolean, projectId: string, mainProcess: boolean,
    request: CardRequest, batch: CardBatch, forceDelivery: boolean = false): Promise<void> {
  if (!sourceCardAllowed(formId)) { batch.skipped++; return }
  const publication = reservePublication(formId, request)
  if (publication === null) { batch.skipped++; return }
  let identity = new CardReadIdentity(projectId, formId)
  let current = (): boolean => sourceCardAllowed(formId) &&
    publicationCurrent(formId, publication) && identity.current()
  if (!current()) { batch.skipped++; return }
  batch.cards++
  identity.retain()
  try {
    await publicationWork(publication, async (ready: Promise<void>): Promise<void> => {
      let data: MainCardBinding | null = null
      let formStarted = !mainProcess && live ? formRenderNow() : 0
      let binding: formBindingData.FormBindingData
      if (live && mainProcess && projectId.length > 0 && !identity.projectExists) {
        binding = removedAppBinding(identity)
      } else if (live && mainProcess) {
        const pending = batch.reconcile ? null : matchPendingCardProgram(projectId, identity, current)
        let allowAbsent = pending !== null && await pending
        data = await prepareMainBinding(identity, current, batch, resetUnavailableCard, false, allowAbsent)
        binding = data.binding
      } else if (live) {
        let refreshed = await strictFormRefresh(formId, formStarted)
        if (!refreshed.publish) { return }
        binding = refreshed.binding
      } else { binding = buildFormBinding() }
      await ready
      if (mainProcess && live && current()) { await refreshMainBindings() }
      if (!current() || data !== null && !sourceCurrent(identity, data.source)) { return }
      if (!forceDelivery && data !== null && alreadyDelivered(identity, data.frame)) { return }
      if (!mainProcess && live && formRenderNow() - formStarted >= FORM_RENDER_BUDGET_MS) { return }
      try { await formProvider.updateForm(formId, binding) }
      catch (error) { batch.updateFormErrors++; throw error as Error }
      let deliveredCurrent = (): boolean => sourceCardAllowed(formId) && requestAllowsCard(formId, request) && identity.current()
      if (data !== null && deliveredCurrent() && sourceCurrent(identity, data.source)) {
        rememberDelivered(identity, data.frame)
        cacheDelivered(identity, data, deliveredCurrent, batch)
      }
    })
  } finally { identity.release() }
}

function refreshRunningForms(excludeFormId: string, includeLive: boolean, sourceCatchups?: Set<string>,
    reason: string = sourceCatchups === undefined ? 'reconcile' : 'action'): Promise<void> {
  let request = beginCardRequest()
  let batch = newBatch()
  return (async (): Promise<void> => {
    let work: Promise<void>[] = []
    try {
      await track((async (): Promise<void> => {
        await refreshMainBindings()
        let live = new Set<string>(formBindings.liveIds())

        let update = async (formId: string, projectId: string, cardRequest: CardRequest, cardBatch: CardBatch): Promise<void> => {
          try {
            await updateCardById(formId, live.has(formId) || cardBatch.reconcile, projectId, true, cardRequest, cardBatch,
              sourceCatchups === undefined)
          } catch (error) {
            console.warn('VERA-FORM refresh: ' + (error as Error).message)
            if (error instanceof CardSourceUnavailableError) { retryUnavailableCard(projectId, cardBatch) }
          }
        }
        let projects = new Set<string>()
        for (let formId of formBindings.runningIds()) {
          if (formId === excludeFormId || (sourceCatchups !== undefined ? !sourceCatchups.has(formId) || !live.has(formId) :
              live.has(formId) && !includeLive)) { continue }
          let projectId = formBindings.projectFor(formId)
          if (sourceCatchups !== undefined && projectId.length === 0) { continue }
          if (includeLive && sourceCatchups === undefined && live.has(formId) && projectId.length > 0) {
            projects.add(projectId)
          } else { work.push(track(update(formId, projectId, request, batch), activeUpdates)) }
        }
        for (let projectId of projects) {
          work.push((async (): Promise<void> => {
            let waiting: Promise<void> | null | undefined
            try { waiting = waitForAppRefresh?.(projectId) }
            catch (_error) { waiting = undefined }
            let deferred = waiting !== undefined && waiting !== null
            if (waiting !== undefined && waiting !== null) { await waiting.catch((): void => {}) }
            await track((async (): Promise<void> => {
              let cardRequest = deferred ? beginCardRequest() : request
              try {
                if (deferred) { await refreshMainBindings() }
                let cardBatch = newBatch(true)
                try {
                  await Promise.all(formBindings.formsFor(projectId).filter((id: string): boolean => id !== excludeFormId)
                    .map((id: string): Promise<void> => update(id, projectId, cardRequest, cardBatch)))
                } finally {
                  batch.cards += cardBatch.cards
                  batch.skipped += cardBatch.skipped
                  batch.framesBuilt += cardBatch.framesBuilt
                  batch.updateFormErrors += cardBatch.updateFormErrors
                }
              } catch (error) {
                console.warn('VERA-FORM reconcile: ' + (error as Error).message)
              } finally {
                if (deferred) { endCardRequest(cardRequest) }
              }
            })(), activeUpdates)
          })())
        }
      })(), activeUpdates)
      await Promise.all(work)
    } catch (error) {
      console.warn('VERA-FORM list: ' + (error as Error).message)
    } finally {
      endCardRequest(request)
      cardRefreshDiagnostic(batch, reason)
    }
  })()
}

/**
 * Startup reconciliation is requested twice in quick succession on a normal launch (runtime init in onCreate, then
 * onForeground) and each request re-sends every bound card. A request that arrives while a full run is in flight
 * joins it, and one that arrives right after a successful run is dropped: the run already sent the committed
 * state, and later commits schedule their own pushes. Runs with an excluded form are never merged.
 */
const FULL_RECONCILE_COALESCE_MS: number = 2000
let fullReconcile: Promise<void> | null = null
let fullReconcileDoneAt: number = -1

export function refreshForms(excludeFormId: string = ''): Promise<void> {
  if (excludeFormId.length > 0) { return refreshRunningForms(excludeFormId, true) }
  if (fullReconcile !== null) { return fullReconcile }
  if (fullReconcileDoneAt >= 0 && frameNow() - fullReconcileDoneAt < FULL_RECONCILE_COALESCE_MS) {
    return Promise.resolve()
  }
  const run = refreshRunningForms('', true)
  fullReconcile = run
  const finish = (succeeded: boolean): void => {
    if (fullReconcile === run) { fullReconcile = null }
    fullReconcileDoneAt = succeeded ? frameNow() : -1
  }
  run.then((): void => { finish(true) }, (): void => { finish(false) })
  return run
}

export function refreshProjectListForms(): Promise<void> {
  return refreshRunningForms('', false, undefined, 'list')
}

function refreshBoundProject(projectId: string, excludeFormId: string, mainProcess: boolean,
    reconciliation: boolean, pendingIdentity?: CardReadIdentity,
    reason: string = reconciliation ? 'version' : 'save'): Promise<void> {
  let request = beginCardRequest()
  let batch = newBatch(false, reconciliation)
  pendingIdentity?.retain()
  return track((async (): Promise<void> => {
    try {
      if (pendingIdentity !== undefined) {
        await markPendingCardProgram(projectId, pendingIdentity)
      }
      if (mainProcess) { await refreshMainBindings() }
      if (reconciliation && (store.getProject(projectId) === null || store.getLatestVersion(projectId) === null)) { return }
      await Promise.all(formBindings.formsFor(projectId).filter((id: string): boolean => id !== excludeFormId)
        .map(async (formId: string): Promise<void> => {
          try {
            await updateCardById(formId, true, projectId, mainProcess, request, batch, reconciliation)
          } catch (error) {
            console.warn('VERA-FORM refresh ' + formId + ': ' + (error as Error).message)
            if (error instanceof CardSourceUnavailableError) { retryUnavailableCard(projectId, batch) }
          }
        }))
    } finally {
      endCardRequest(request)
      pendingIdentity?.release()
      cardRefreshDiagnostic(batch, reason)
    }
  })(), activeUpdates)
}

export function refreshProjectCards(projectId: string, excludeFormId: string = '', mainProcess: boolean = false): Promise<void> {
  return refreshBoundProject(projectId, excludeFormId, mainProcess, false)
}

export function reconcileProject(projectId: string): Promise<void> {
  let identity = new CardReadIdentity(projectId, '')
  forgetWidgetSources(projectId, undefined, identity.program.appId)
  if (identity.program.versionId.length === 0) { clearPendingCardProgram(projectId); return Promise.resolve() }
  return refreshBoundProject(projectId, '', true, true, identity)
}

export const CARD_REFRESH_MS: number = 5000

function resetUnavailableCard(projectId: string): void {
  unavailableRetries.delete(projectId)
  retryProjects.delete(projectId)
  if (pendingProjects.size === 0 && retryProjects.size === 0 && pendingSourceCards.size === 0 && refreshTimer >= 0) {
    clearTimeout(refreshTimer)
    refreshTimer = -1
  }
}

function retryUnavailableCard(projectId: string, batch: CardBatch): void {
  if (projectId.length === 0 || batch.unavailable.has(projectId)) { return }
  batch.unavailable.add(projectId)
  let attempts = unavailableRetries.get(projectId)
  if (attempts === undefined) { attempts = 0 }
  if (attempts >= CARD_UNAVAILABLE_RETRY_LIMIT) { return }
  unavailableRetries.set(projectId, attempts + 1)
  retryProjects.add(projectId)
  armRefreshTimer()
}

let refreshTimer: number = -1
export type CardRefreshSaveReason = 'save' | 'app' | 'action'
const pendingProjects: Map<string, CardRefreshSaveReason> = new Map<string, CardRefreshSaveReason>()
const retryProjects: Set<string> = new Set<string>()
const pendingSourceCards: Set<string> = new Set<string>()
let flushing: boolean = false
let flushPromise: Promise<void> | null = null

function refreshPendingProjects(includeRetries: boolean = false): void {
  let projects = new Map<string, CardRefreshSaveReason>(pendingProjects)
  pendingProjects.clear()
  if (includeRetries) {
    for (let id of retryProjects) { if (!projects.has(id)) { projects.set(id, 'save') } }
    retryProjects.clear()
  }
  projects.forEach((reason: CardRefreshSaveReason, id: string): void => {
    refreshBoundProject(id, '', true, false, undefined, includeRetries ? reason : 'flush').catch((error: Error): void => {
      console.warn('VERA-FORM scheduled refresh: ' + error.message)
    })
  })
  if (pendingSourceCards.size > 0) {
    let sourceCatchups = new Set<string>(pendingSourceCards)
    pendingSourceCards.clear()
    refreshRunningForms('', true, sourceCatchups)
  }
}

function armRefreshTimer(): void {
  if (refreshTimer >= 0 || flushing ||
      pendingProjects.size === 0 && retryProjects.size === 0 && pendingSourceCards.size === 0) { return }
  refreshTimer = setTimeout((): void => {
    refreshTimer = -1
    refreshPendingProjects(true)
  }, CARD_REFRESH_MS)
}

export function scheduleCardRefresh(projectId: string, reason: CardRefreshSaveReason = 'save'): void {
  if (projectId.length === 0) { return }
  if (reason === 'action') {
    pendingProjects.delete(projectId)
    refreshBoundProject(projectId, '', true, false, undefined, reason).catch((error: Error): void => {
      console.warn('VERA-FORM scheduled refresh: ' + error.message)
    })
    return
  }
  pendingProjects.set(projectId, pendingProjects.get(projectId) === 'app' ? 'app' : reason)
  armRefreshTimer()
}

export const BACKGROUND_FLUSH_MS: number = 3000

function waitForFlush(active: Promise<void>[], remainingMs: number): Promise<boolean> {
  return new Promise<boolean>((resolve): void => {
    let timer: number = -1
    let done = (completed: boolean): void => {
      if (timer >= 0) { clearTimeout(timer); timer = -1 }
      resolve(completed)
    }
    timer = setTimeout((): void => done(false), remainingMs)
    Promise.all(active).then((): void => done(true), (): void => done(true))
  })
}

export function flushCardRefreshes(budgetMs?: number): Promise<void> {
  if (flushPromise !== null) { return flushPromise }
  let budget = budgetMs === undefined || !Number.isFinite(budgetMs) ? BACKGROUND_FLUSH_MS :
    Math.min(BACKGROUND_FLUSH_MS, Math.max(0, budgetMs))
  flushing = true
  if (refreshTimer >= 0) { clearTimeout(refreshTimer); refreshTimer = -1 }
  let started = frameNow()
  let expired = (): boolean => budget <= 0 || frameNow() - started >= budget
  flushPromise = Promise.resolve().then(async (): Promise<void> => {
    try {
      do {
        if (expired()) { break }
        refreshPendingProjects()
        let active = Array.from(activeUpdates).concat(pendingSnapshotWrites())
        if (active.length > 0) {
          let remaining = budget - (frameNow() - started)
          if (remaining <= 0) { break }
          if (!await waitForFlush(active, remaining)) { break }
        }
      } while (!expired() && (pendingProjects.size > 0 || pendingSourceCards.size > 0 ||
        activeUpdates.size > 0 || hasPendingSnapshotWrites()))
    } finally {
      flushing = false
      flushPromise = null
      armRefreshTimer()
    }
  })
  return flushPromise
}
