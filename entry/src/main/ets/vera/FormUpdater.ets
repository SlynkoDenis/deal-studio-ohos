import { application, common, contextConstant } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { formBindingData, formProvider } from '@kit.FormKit'
import { store } from './ProjectStore'
import { LiveFrame, WidgetSourceVersion, cardJsonBytes } from '../widget/CardModel'
import { WidgetAction, WidgetSourceDeliveryResult, compactWidgetDelivery } from '../widget/WidgetAction'
import { buildWidgetFrame, prepareWidgetFrame, createWidgetFrameBudget, placeholderFrame,
  PreparedWidgetFrame, WidgetFrameBudget, WidgetFrameProgram, WidgetFrameError, LIVE_MAX_JSON } from '../runtime/WidgetFrameBuilder'
import type { StateSnapshot } from '../runtime/shared/StatePort'
import type { AcquireOptions, ProgramRef } from '../runtime/shared/Messages'
import { deserializeVbc2 } from './VeraInterpreter'
import { stateDigestOf } from '../runtime/WidgetFrameDigest'
import { WidgetStateReader } from '../runtime/WidgetStateReader'
import { WidgetSnapshotEntry, WidgetSnapshotStore } from '../runtime/WidgetSnapshotStore'
import { veraStateStamp } from './VeraStateStamp'
import { formBindings, refreshFormBindings, setFormRegistryChanged, setFormRemoved } from './FormBindings'
import { liveBinding, liveFormRefresh, formRenderNow, STRICT_FORM_RENDER_ENABLED,
  FORM_RENDER_BUDGET_MS } from './LiveFormService'
import { AbilityContext } from './VeraPermissions'

export type CardRefreshCommittedReader = (appId: string) => StateSnapshot | null | undefined

export type CardRefreshAppBarrier = (projectId: string) => Promise<void> | null | undefined

let committedReader: CardRefreshCommittedReader | null = null
let waitForAppRefresh: CardRefreshAppBarrier | null = null

export function configureCardRefreshAppBarrier(reader: CardRefreshAppBarrier): void {
  waitForAppRefresh = reader
}

export function configureCardRefreshCommittedReader(reader: CardRefreshCommittedReader): void {
  committedReader = reader
  setFormRegistryChanged(pruneWidgetCaches)
}

function actorSnapshot(appId: string): StateSnapshot | null | undefined {
  if (committedReader === null) { throw new Error('Card refresh committed reader is not configured') }
  return committedReader(appId)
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

class CardSourceUnavailableError extends Error {
  constructor() {
    super('Widget committed actor unavailable')
    this.name = 'CardSourceUnavailableError'
  }
}

class CardReadIdentity {
  projectId: string
  formId: string
  dimension: number
  program: WidgetFrameProgram
  private exists: boolean
  private createdAt: number
  private valid: boolean = true
  private users: number = 0

  retain(): void { this.users++; activeIdentities.add(this) }
  release(): void {
    if (--this.users === 0) { activeIdentities.delete(this); trimPreparedSources() }
  }
  invalidate(): void { this.valid = false }

  constructor(projectId: string, formId: string) {
    this.projectId = projectId
    this.formId = formId
    this.dimension = formId.length > 0 ? formBindings.dimensionFor(formId) : 2
    let project = projectId.length > 0 ? store.getProject(projectId) : null
    let version = project !== null ? store.getLatestVersion(projectId) : null
    this.exists = project !== null
    this.createdAt = project !== null ? project.createdAt : 0
    let versionId = version !== null ? version.id : ''
    this.program = { appId: projectId + '/' + versionId, projectId: projectId, versionId: versionId,
      title: project !== null ? project.name : '', icon: project !== null ? project.icon : '',
      vbc2: version !== null ? version.vbc2 : '' }
  }

  current(checkBinding: boolean = true): boolean {
    if (!this.valid) { return false }
    if (checkBinding && this.formId.length > 0 && (formBindings.projectFor(this.formId) !== this.projectId ||
        formBindings.dimensionFor(this.formId) !== this.dimension)) { return false }
    let project = this.projectId.length > 0 ? store.getProject(this.projectId) : null
    if ((project !== null) !== this.exists) { return false }
    if (project === null) { return true }
    let version = store.getLatestVersion(this.projectId)
    return project.createdAt === this.createdAt && project.name === this.program.title && project.icon === this.program.icon &&
      (version !== null ? version.id : '') === this.program.versionId &&
      (version !== null ? version.vbc2 : '') === this.program.vbc2
  }
}

interface FrameTask {
  immediate: boolean
  run: () => void
}

const frameTasks: FrameTask[] = []
let frameTasksRunning: boolean = false
let chargedFrameMs: number = 0
let frameChargeTimer: number = -1
const WIDGET_REFRESH_DEADLINE_MS: number = 100
const WIDGET_UI_SLICE_MS: number = 8

function frameNow(): number { return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) }

async function drainFrameTasks(): Promise<void> {
  try {
    while (frameTasks.length > 0) {
      if (chargedFrameMs >= WIDGET_UI_SLICE_MS) {
        await new Promise<void>((resolve): void => { setTimeout(resolve, 0) })
        chargedFrameMs = 0
      }
      let priority = frameTasks.findIndex((task: FrameTask): boolean => task.immediate)
      let task = frameTasks.splice(priority >= 0 ? priority : 0, 1)[0]
      task.run()
    }
  } finally {
    frameTasksRunning = false
  }
}

function frameTask<T>(work: (budget: WidgetFrameBudget, started: number) => T, current: () => boolean,
    immediate: boolean, accepted?: (result: T) => void, failed?: (error: Error) => void): Promise<T> {
  return new Promise<T>((resolve, reject): void => {
    frameTasks.push({ immediate: immediate, run: (): void => {
      let started = frameNow()
      try {
        if (!current()) { throw new Error('Widget refresh superseded') }
        let budget = createWidgetFrameBudget({ deadlineMs: WIDGET_REFRESH_DEADLINE_MS, now: frameNow })
        let result = work(budget, started)
        if (!current()) { throw new Error('Widget refresh superseded') }
        if (frameNow() - started >= WIDGET_REFRESH_DEADLINE_MS) { throw new WidgetFrameError('OVERRUN') }
        if (accepted !== undefined) { accepted(result) }
        resolve(result)
      } catch (error) {
        if (failed !== undefined) { failed(error as Error) }
        reject(error as Error)
      }
      finally {
        chargedFrameMs += Math.max(0, frameNow() - started)
        if (chargedFrameMs > 0 && frameChargeTimer < 0) {
          frameChargeTimer = setTimeout((): void => {
            frameChargeTimer = -1
            chargedFrameMs = 0
          }, 0)
        }
      }
    } })
    if (!frameTasksRunning) {
      frameTasksRunning = true
      Promise.resolve().then(drainFrameTasks)
    }
  })
}

interface CardSource {
  appId: string
  stamp: string
  generation: number
  revision: number
  encoded: string
  format2: boolean
}

interface CardSourceMetadata {
  appId: string
  stamp: string
  revision: number
  format2: boolean
  digest: string
}

interface PreparedCardSource {
  source: CardSourceMetadata
  programKey: string
  failure: Error | null
  failures: Map<number, Error>
}

interface CompactCardFrame {
  compact: Record<string, Object>
  generation: number
  bytes: number
  formIdBytes: number
  seqBytes: number
}

interface ResidentCardSource {
  program: WidgetFrameProgram
  programKey: string
  stamp: string
  source: CardSource | null
  prepared: PreparedWidgetFrame | null
  frames: Map<number, LiveFrame>
  compacts: Map<number, CompactCardFrame>
  bytes: number
}

interface PendingCardProgram {
  appId: string
  programKey: string
}

interface MainCardBinding {
  source: CardSource | null
  frame: LiveFrame
  binding: formBindingData.FormBindingData
}

interface CardRefreshDiagnostic {
  event: string
  reason: string
  cards: number
  framesBuilt: number
  durationMs: number
  updateFormErrors: number
}

interface CardBatch {
  started: number
  cards: number
  framesBuilt: number
  updateFormErrors: number
  reads: Map<string, Promise<CardSource | null>>
  cached: Set<string>
  unavailable: Set<string>
  reconcile: boolean
  diagnoseReconcile: boolean
  reconcileSelections: Set<string>
  cacheReads: Map<string, Promise<WidgetSnapshotEntry | null>>
  cacheDigestSource: CardSource | null
  cacheDigest: string
}

interface DeliveredCardVersion {
  projectId: string
  dimension: number
  createdAt: number
  title: string
  icon: string
  sourceVersion: WidgetSourceVersion
}

const deliveredCardVersions: Map<string, DeliveredCardVersion> = new Map<string, DeliveredCardVersion>()

function deliveredTargetCurrent(formId: string, delivered: DeliveredCardVersion): boolean {
  if (formBindings.projectFor(formId) !== delivered.projectId ||
      formBindings.dimensionFor(formId) !== delivered.dimension) { return false }
  let project = store.getProject(delivered.projectId)
  let version = project !== null ? store.getLatestVersion(delivered.projectId) : null
  return project !== null && project.createdAt === delivered.createdAt && project.name === delivered.title &&
    project.icon === delivered.icon && version !== null && version.id === delivered.sourceVersion.versionId &&
    veraStateStamp(version.vbc2) === delivered.sourceVersion.stamp
}

function alreadyDelivered(identity: CardReadIdentity, frame: LiveFrame): boolean {
  let delivered = deliveredCardVersions.get(identity.formId)
  let source = frame.sourceVersion
  if (delivered === undefined || source === undefined || !deliveredTargetCurrent(identity.formId, delivered)) { return false }
  let previous = delivered.sourceVersion
  return previous.vmGeneration === source.vmGeneration && previous.revision === source.revision &&
    previous.versionId === source.versionId && previous.stamp === source.stamp && previous.stateDigest === source.stateDigest
}

function rememberDelivered(identity: CardReadIdentity, frame: LiveFrame): void {
  let source = frame.sourceVersion
  let project = store.getProject(identity.projectId)
  if (source === undefined || project === null) { deliveredCardVersions.delete(identity.formId); return }
  let version: WidgetSourceVersion = { vmGeneration: source.vmGeneration, revision: source.revision,
    versionId: source.versionId, stamp: source.stamp, stateDigest: source.stateDigest }
  let delivered: DeliveredCardVersion = { projectId: identity.projectId, dimension: identity.dimension,
    createdAt: project.createdAt, title: identity.program.title, icon: identity.program.icon, sourceVersion: version }
  deliveredCardVersions.set(identity.formId, delivered)
}

const activeIdentities: Set<CardReadIdentity> = new Set<CardReadIdentity>()
const INACTIVE_WIDGET_CACHE_LIMIT: number = 8
const INACTIVE_WIDGET_CACHE_BYTES: number = 2 * 1024 * 1024
const pendingLivePrograms: Map<string, PendingCardProgram> = new Map<string, PendingCardProgram>()
const knownSources: Map<string, CardSourceMetadata> = new Map<string, CardSourceMetadata>()
const preparedSources: Map<string, PreparedCardSource> = new Map<string, PreparedCardSource>()
const residentSources: Map<string, ResidentCardSource> = new Map<string, ResidentCardSource>()
const CARD_UNAVAILABLE_RETRY_LIMIT: number = 3
const unavailableRetries: Map<string, number> = new Map<string, number>()

function residentIfCurrent(program: WidgetFrameProgram): ResidentCardSource | null {
  let resident = residentSources.get(program.appId)
  if (resident === undefined || resident.program.vbc2 !== program.vbc2 ||
      resident.program.title !== program.title || resident.program.icon !== program.icon) {
    return null
  }
  residentSources.delete(program.appId)
  residentSources.set(program.appId, resident)
  return resident
}

function residentProgram(program: WidgetFrameProgram): ResidentCardSource {
  let resident = residentIfCurrent(program)
  if (resident !== null) { return resident }
  resident = { program: program, programKey: stateDigestOf(JSON.stringify([program.vbc2, program.title, program.icon])),
    stamp: veraStateStamp(program.vbc2), source: null, prepared: null, frames: new Map<number, LiveFrame>(),
    compacts: new Map<number, CompactCardFrame>(),
    bytes: 2 * (program.vbc2.length + program.title.length + program.icon.length) }
  residentSources.delete(program.appId)
  residentSources.set(program.appId, resident)
  return resident
}

function trimPreparedSources(): void {
  let inactive: string[] = []
  let bytes = 0
  for (let appId of residentSources.keys()) {
    let resident = residentSources.get(appId)!
    let pinned = Array.from(activeIdentities).some((identity: CardReadIdentity): boolean =>
      identity.program.appId === appId)
    let program = resident.program
    let bound = formBindings.formsFor(program.projectId).length > 0 &&
      store.getLatestVersion(program.projectId)?.id === program.versionId
    if (!pinned && !bound) { inactive.push(appId); bytes += resident.bytes }
  }
  let remaining = inactive.length
  for (let appId of inactive) {
    if (remaining <= INACTIVE_WIDGET_CACHE_LIMIT && bytes <= INACTIVE_WIDGET_CACHE_BYTES) { break }
    bytes -= residentSources.get(appId)!.bytes
    residentSources.delete(appId)
    remaining--
  }
}

function forgetWidgetSources(projectId: string, versionId?: string, keepAppId: string = ''): void {
  let matches = (appId: string): boolean => appId !== keepAppId &&
    (versionId === undefined ? appId.startsWith(projectId + '/') : appId === projectId + '/' + versionId)
  for (let identity of activeIdentities) {
    if (matches(identity.program.appId)) { identity.invalidate() }
  }
  for (let formId of deliveredCardVersions.keys()) {
    let delivered = deliveredCardVersions.get(formId)!
    if (matches(delivered.projectId + '/' + delivered.sourceVersion.versionId)) { deliveredCardVersions.delete(formId) }
  }
  for (let appId of knownSources.keys()) { if (matches(appId)) { knownSources.delete(appId) } }
  for (let appId of preparedSources.keys()) { if (matches(appId)) { preparedSources.delete(appId) } }
  for (let appId of residentSources.keys()) { if (matches(appId)) { residentSources.delete(appId) } }
  let pending = pendingLivePrograms.get(projectId)
  if (pending !== undefined && matches(pending.appId)) { pendingLivePrograms.delete(projectId) }
  resetUnavailableCard(projectId)
}

function purgeWidgetSnapshots(projectId: string, versionId?: string): void {
  let scope = versionId === undefined ? projectId + '/' : projectId + '/' + versionId
  track(deliveryCache().then((cache: WidgetSnapshotStore): Promise<void> => {
    return cache.purge(scope, versionId !== undefined)
  }).catch((error: Error): void => {
    console.warn('VERA-FORM snapshot purge: ' + error.message)
  }), activeCacheWrites)
}

export function sweepWidgetSnapshots(): Promise<void> {
  return track(deliveryCache().then((cache: WidgetSnapshotStore): Promise<void> => {
    let projects = new Map<string, boolean>()
    let versions = new Map<string, boolean>()
    return cache.sweep((appId: string): boolean => {
      let parts = appId.split('/')
      if (parts.length !== 2 || parts[0].length === 0 || parts[1].length === 0) { return false }
      let projectId = parts[0]
      let known = projects.get(projectId)
      if (known === undefined) {
        try { known = store.getProject(projectId) !== null } catch (_error) { return true }
        projects.set(projectId, known)
      }
      if (!known) { return false }
      let key = projectId + '/' + parts[1]
      let versionKnown = versions.get(key)
      if (versionKnown === undefined) {
        try { versionKnown = store.getVersion(projectId, parts[1]) !== null } catch (_error) { return true }
        versions.set(key, versionKnown)
      }
      return versionKnown
    })
  }).catch((error: Error): void => {
    console.warn('VERA-FORM snapshot sweep: ' + error.message)
  }), activeCacheWrites)
}

export function removeWidgetState(projectId: string, versionId?: string): void {
  forgetWidgetSources(projectId, versionId)
  if (versionId === undefined) { pendingProjects.delete(projectId) }
  trimPreparedSources()
  purgeWidgetSnapshots(projectId, versionId)
}

function pruneWidgetCaches(): void {
  let running = new Set<string>(formBindings.runningIds())
  for (let request of activeRequests) {
    if (request.allowed === null) { request.allowed = new Set<string>(running) }
    else {
      for (let formId of request.allowed) { if (!running.has(formId)) { request.allowed.delete(formId) } }
    }
  }
  for (let formId of cardPublications.keys()) {
    if (!running.has(formId)) { retirePublication(formId) }
  }
  for (let formId of deliveredCardVersions.keys()) {
    if (!running.has(formId) || !deliveredTargetCurrent(formId, deliveredCardVersions.get(formId)!)) {
      deliveredCardVersions.delete(formId)
    }
  }
  trimPreparedSources()
}

function sameContent(a: CardSource, b: CardSource): boolean {
  return a.appId === b.appId && a.stamp === b.stamp && a.revision === b.revision &&
    a.encoded === b.encoded && a.format2 === b.format2
}

function snapshotSource(snapshot: StateSnapshot): CardSource {
  return { appId: snapshot.identity.appId, stamp: snapshot.identity.stamp,
    generation: snapshot.version.vmGeneration, revision: snapshot.version.revision,
    encoded: snapshot.encoded, format2: snapshot.format === 'FORMAT2' }
}

function sameMetadata(a: CardSourceMetadata, b: CardSourceMetadata): boolean {
  return a.appId === b.appId && a.stamp === b.stamp && a.revision === b.revision &&
    a.format2 === b.format2 && a.digest === b.digest
}

function rememberSource(source: CardSource, authoritative: boolean = false): CardSource {
  let previous = knownSources.get(source.appId)
  let resident = residentSources.get(source.appId)!
  let unchanged = resident.source !== null && sameContent(resident.source, source)
  let digest = unchanged && previous !== undefined ? previous.digest : stateDigestOf(JSON.stringify(source.encoded))
  if (!authoritative && previous !== undefined && (source.revision < previous.revision ||
      (source.revision === previous.revision && (source.stamp !== previous.stamp ||
        digest !== previous.digest)))) { throw new Error('Widget committed snapshot superseded') }
  knownSources.set(source.appId, { appId: source.appId, stamp: source.stamp, revision: source.revision,
    format2: source.format2, digest: digest })
  if (!unchanged) {
    resident.prepared = null
    resident.frames.clear()
    resident.compacts.clear()
    resident.bytes = 2 * (resident.program.vbc2.length + resident.program.title.length + resident.program.icon.length +
      source.encoded.length)
  }
  resident.source = source
  let projectId = source.appId.slice(0, source.appId.lastIndexOf('/'))
  if (pendingLivePrograms.get(projectId)?.appId === source.appId) { pendingLivePrograms.delete(projectId) }
  return source
}

async function readCardSource(identity: CardReadIdentity, current: () => boolean,
    immediate: boolean, reconcile: boolean = false): Promise<CardSource | null> {
  let program = identity.program
  if (program.versionId.length === 0 || program.vbc2.length === 0) { return null }
  let resident = residentIfCurrent(program)
  let stamp: string
  if (resident !== null) {
    stamp = resident.stamp
  } else {
    stamp = await frameTask((): string => residentProgram(program).stamp, current, immediate)
  }
  if (!current()) { throw new Error('Widget refresh superseded') }
  let snapshot = actorSnapshot(program.appId)
  if (snapshot === null) {
    if (reconcile) { reconcileDiagnostic(program.appId, 'UNAVAILABLE') }
    throw new CardSourceUnavailableError()
  }
  let source: CardSource
  if (snapshot !== undefined) {
    source = snapshotSource(snapshot)
  } else {
    let load = await new WidgetStateReader(store.stateRoot()).readCommitted(program.appId, stamp)
    if (!current()) { throw new Error('Widget refresh superseded') }
    snapshot = actorSnapshot(program.appId)
    if (snapshot === null) {
      if (reconcile) { reconcileDiagnostic(program.appId, 'UNAVAILABLE') }
      throw new CardSourceUnavailableError()
    }
    if (snapshot !== undefined) {
      source = snapshotSource(snapshot)
    } else {
      if (reconcile && load.kind !== 'READY') { reconcileDiagnostic(program.appId, load.kind) }
      if (load.kind === 'ABSENT') {
        if (knownSources.has(program.appId)) { throw new Error('Widget committed state became absent') }
        resetUnavailableCard(program.projectId)
        return null
      }
      if (load.kind !== 'READY' || load.matchingStamp !== true || load.encodedState === undefined) {
        throw new Error('Widget committed state: ' + load.kind)
      }
      source = { appId: program.appId, stamp: load.stamp as string, generation: load.header?.vmGeneration || 0,
        revision: load.header?.revision || 0, encoded: load.encodedState, format2: load.format === 'FORMAT2' }
    }
  }
  if (source.appId !== program.appId || source.stamp !== stamp) { throw new Error('Widget committed identity mismatch') }
  return frameTask((): CardSource => {
    let latest = actorSnapshot(program.appId)
    if (latest === null) {
      if (reconcile) { reconcileDiagnostic(program.appId, 'UNAVAILABLE') }
      throw new CardSourceUnavailableError()
    }
    let committed = latest !== undefined ? snapshotSource(latest) : source
    if (committed.appId !== program.appId || committed.stamp !== stamp) {
      throw new Error('Widget committed identity mismatch')
    }
    let remembered = rememberSource(committed, latest !== undefined)
    resetUnavailableCard(program.projectId)
    return remembered
  }, current, immediate)
}

function sourceCurrent(identity: CardReadIdentity, source: CardSource | null): boolean {
  if (!identity.current()) { return false }
  if (identity.program.versionId.length === 0 || identity.program.vbc2.length === 0) { return source === null }
  let latest = actorSnapshot(identity.program.appId)
  if (latest === null) { return false }
  if (source === null) { return latest === undefined && !knownSources.has(identity.program.appId) }
  if (latest !== undefined) {
    let actor = snapshotSource(latest)
    if (actor.appId !== identity.program.appId || actor.stamp !== source.stamp) { return false }
    rememberSource(actor, true)
    return sameContent(source, actor)
  }
  let known = residentSources.get(source.appId)?.source
  return known !== undefined && known !== null && sameContent(source, known)
}

function newBatch(reconcile: boolean = false, diagnoseReconcile: boolean = reconcile): CardBatch {
  return { started: Date.now(), cards: 0, framesBuilt: 0, updateFormErrors: 0,
    reads: new Map<string, Promise<CardSource | null>>(), cached: new Set<string>(), unavailable: new Set<string>(),
    reconcile: reconcile, diagnoseReconcile: diagnoseReconcile, reconcileSelections: new Set<string>(),
    cacheReads: new Map<string, Promise<WidgetSnapshotEntry | null>>(), cacheDigestSource: null,
    cacheDigest: '' }
}

function cardRefreshDiagnostic(batch: CardBatch, reason: string): void {
  try {
    let diagnostic: CardRefreshDiagnostic = { event: 'CARD_REFRESH', reason: reason, cards: batch.cards,
      framesBuilt: batch.framesBuilt, durationMs: Math.max(0, Date.now() - batch.started),
      updateFormErrors: batch.updateFormErrors }
    console.info(JSON.stringify(diagnostic))
  } catch (_error) {}
}

interface WidgetReconcileDiagnostic {
  event: string
  appId: string
  dimension: number
  cachedRevision: number
  committedRevision: number
  result: string
}

function reconcileDiagnostic(appId: string, result: string, dimension: number = 0,
    cachedRevision: number = -1, committedRevision: number = -1): void {
  try {
    let diagnostic: WidgetReconcileDiagnostic = { event: 'WIDGET_RECONCILE', appId: appId, dimension: dimension,
      cachedRevision: cachedRevision, committedRevision: committedRevision, result: result }
    console.info(JSON.stringify(diagnostic))
  } catch (_error) {}
}

function readReconcileCache(identity: CardReadIdentity, batch: CardBatch): Promise<WidgetSnapshotEntry | null> {
  let key = identity.program.appId + ':' + identity.dimension.toString()
  let reading = batch.cacheReads.get(key)
  if (reading === undefined) {
    reading = deliveryCache().then((cache: WidgetSnapshotStore): Promise<WidgetSnapshotEntry | null> =>
      cache.read(identity.program.appId, identity.dimension)).catch((): null => null)
    batch.cacheReads.set(key, reading)
  }
  return reading
}

function matchingCacheFrame(entry: WidgetSnapshotEntry | null, identity: CardReadIdentity, source: CardSource,
    batch: CardBatch): LiveFrame | undefined {
  let program = identity.program
  if (entry === null || !source.format2 || entry.appId !== program.appId || entry.dimension !== identity.dimension ||
      entry.versionId !== program.versionId || entry.sourceVersion.versionId !== program.versionId ||
      entry.sourceVersion.revision !== source.revision || entry.sourceVersion.stamp !== source.stamp ||
      entry.sourceVersion.stateDigest.length === 0 || entry.frame.title !== program.title || entry.frame.icon !== program.icon) {
    return undefined
  }
  if (batch.cacheDigestSource === null || !sameContent(batch.cacheDigestSource, source)) {
    batch.cacheDigest = stateDigestOf(source.encoded)
    batch.cacheDigestSource = source
  }
  return entry.sourceVersion.stateDigest === batch.cacheDigest ? entry.frame : undefined
}

function compactCard(frame: LiveFrame): CompactCardFrame {
  let compact = compactWidgetDelivery(frame, frame.formId, frame.seq, '') as Record<string, Object>
  return { compact: compact, generation: frame.sourceVersion?.vmGeneration || 0,
    bytes: cardJsonBytes(JSON.stringify(compact)),
    formIdBytes: cardJsonBytes(JSON.stringify(frame.formId)), seqBytes: cardJsonBytes(JSON.stringify(frame.seq)) }
}

function cardBinding(base: CompactCardFrame, formId: string): formBindingData.FormBindingData {
  let compact: Record<string, Object> = {}
  let source = base.compact
  for (let key of Object.keys(source)) { compact[key] = source[key] }
  let seq = util.generateRandomUUID()
  let widgetActionId = source['sourceVersion'] !== undefined ? util.generateRandomUUID() : ''
  compact['formId'] = formId
  compact['seq'] = seq
  compact['widgetActionId'] = widgetActionId
  let bytes = base.bytes - base.formIdBytes - base.seqBytes - 2 +
    cardJsonBytes(JSON.stringify(formId)) + cardJsonBytes(JSON.stringify(seq)) +
    cardJsonBytes(JSON.stringify(widgetActionId))
  if (bytes > LIVE_MAX_JSON) { throw new WidgetFrameError('CARD_LIMIT') }
  return formBindingData.createFormBindingData(compact)
}

async function prepareMainBinding(identity: CardReadIdentity, current: () => boolean, batch: CardBatch,
    immediate: boolean, initial: boolean, sharedRead: boolean = true): Promise<MainCardBinding> {
  let program = identity.program
  let reading = batch.reads.get(program.appId)
  if (reading === undefined) {
    reading = readCardSource(identity, sharedRead ? (): boolean => identity.current(false) : current, immediate, batch.diagnoseReconcile)
    batch.reads.set(program.appId, reading)
  }
  let source = await reading
  let entry: WidgetSnapshotEntry | null = null
  if (batch.reconcile && source !== null && source.format2 && current()) {
    entry = await readReconcileCache(identity, batch)
  }
  let built: ResidentCardSource | null = null
  return frameTask((budget: WidgetFrameBudget, buildStarted: number): MainCardBinding => {
    if (program.versionId.length > 0 && program.vbc2.length > 0) {
      let latest = actorSnapshot(program.appId)
      if (latest === null) { throw new CardSourceUnavailableError() }
      if (latest !== undefined) {
        let committed = snapshotSource(latest)
        if (source !== null && committed.stamp !== source.stamp) { throw new Error('Widget committed identity mismatch') }
        source = rememberSource(committed, true)
      }
    }
    if (!sourceCurrent(identity, source)) { throw new Error('Widget refresh superseded') }
    if (source === null) {
      if (!initial) { throw new Error('Widget committed state absent; preserving previous frame') }
      let frame = placeholderFrame(identity.dimension, program.versionId)
      frame.projectId = identity.projectId
      if (program.title.length > 0) { frame.title = program.title; frame.icon = program.icon }
      return { source: null, frame: frame, binding: cardBinding(compactCard(frame), identity.formId) }
    }
    let resident = residentSources.get(program.appId)!
    let metadata = knownSources.get(program.appId)!
    let prepared = preparedSources.get(program.appId)
    if (prepared === undefined || !sameMetadata(prepared.source, metadata) || prepared.programKey !== resident.programKey) {
      prepared = { source: metadata, programKey: resident.programKey, failure: null, failures: new Map<number, Error>() }
      preparedSources.set(program.appId, prepared)
    }
    if (prepared.failure !== null) { throw prepared.failure }
    let failure = prepared.failures.get(identity.dimension)
    if (failure !== undefined) { throw failure }
    let frame = resident.frames.get(identity.dimension)
    let selection = frame === undefined ? 'REBUILD' : 'REUSE_MEMORY'
    if (frame === undefined && batch.reconcile) {
      frame = matchingCacheFrame(entry, identity, source, batch)
      if (frame !== undefined) { selection = 'REUSE' }
    }
    if (batch.diagnoseReconcile) {
      let key = program.appId + ':' + identity.dimension.toString() + ':' + source.revision.toString()
      if (!batch.reconcileSelections.has(key)) {
        batch.reconcileSelections.add(key)
        reconcileDiagnostic(program.appId, selection, identity.dimension, entry?.sourceVersion.revision ?? -1, source.revision)
      }
    }
    if (frame === undefined && resident.prepared === null) {
      try {
        resident.prepared = prepareWidgetFrame(program, source.encoded, { vmGeneration: source.generation,
          revision: source.revision, stamp: source.stamp, stateDigest: source.format2 ? undefined : '' }, { budget: budget })
      } catch (error) {
        prepared.failure = error as Error
        throw error as Error
      }
    }
    built = resident
    try {
      if (frame === undefined) {
        frame = buildWidgetFrame(resident.prepared!, identity.dimension, { budget: budget })
        batch.framesBuilt++
      }
      if (frame.sourceVersion !== undefined && frame.sourceVersion.vmGeneration !== source.generation) {
        frame = JSON.parse(JSON.stringify(frame)) as LiveFrame
        let version = frame.sourceVersion!
        frame.sourceVersion = { vmGeneration: source.generation, revision: version.revision,
          versionId: version.versionId, stamp: version.stamp, stateDigest: version.stateDigest }
      }
      let compact = resident.compacts.get(identity.dimension)
      if (compact === undefined || compact.generation !== source.generation) {
        compact = compactCard(frame)
        resident.compacts.set(identity.dimension, compact)
      }
      let binding = cardBinding(compact, identity.formId)
      if (frameNow() - buildStarted >= budget.deadlineMs) { throw new WidgetFrameError('OVERRUN') }
      return { source: source, frame: frame, binding: binding }
    } catch (error) {
      prepared.failures.set(identity.dimension, error as Error)
      throw error as Error
    }
  }, (): boolean => current(), immediate, (data: MainCardBinding): void => {
    if (built !== null && !built.frames.has(identity.dimension)) {
      built.frames.set(identity.dimension, data.frame)
      built.bytes += 2 * JSON.stringify(data.frame).length
    }
  }, (error: Error): void => {
    if (built !== null && error instanceof WidgetFrameError) {
      preparedSources.get(program.appId)?.failures.set(identity.dimension, error as Error)
    }
  })
}

interface CardRequest {
  number: number
  source: boolean
  allowed: Set<string> | null
  removed: Set<string>
}

const activeRequests: Set<CardRequest> = new Set<CardRequest>()

function beginCardRequest(source: boolean = false): CardRequest {
  setFormRemoved(retirePublication)
  let request: CardRequest = { number: ++cardRefreshRequest, source: source, allowed: null,
    removed: source ? new Set<string>() : new Set<string>(sourceCardHolds.keys()) }
  activeRequests.add(request)
  return request
}

interface CardPublication {
  request: number
  source: boolean
  tail: Promise<void>
  retired: boolean
}

const cardPublications: Map<string, CardPublication> = new Map<string, CardPublication>()
let cardRefreshRequest: number = 0
const activeUpdates: Set<Promise<void>> = new Set<Promise<void>>()
const activeCacheWrites: Set<Promise<void>> = new Set<Promise<void>>()

function track<T>(work: Promise<T>, active: Set<Promise<void>>): Promise<T> {
  let settled = work.then((): void => {}, (): void => {})
  active.add(settled)
  settled.then((): void => { active.delete(settled) })
  return work
}

function retirePublication(formId: string, ordinaryOnly: boolean = false): void {
  if (!ordinaryOnly) { deliveredCardVersions.delete(formId) }
  for (let request of activeRequests) {
    if (!ordinaryOnly || !request.source) { request.removed.add(formId) }
  }
  const publication = cardPublications.get(formId)
  if (publication === undefined || ordinaryOnly && publication.source) { return }
  publication.retired = true
  let tail = publication.tail
  tail.then((): void => {
    if (cardPublications.get(formId) === publication && publication.tail === tail && publication.retired) {
      cardPublications.delete(formId)
    }
  })
}

function reservePublication(formId: string, request: CardRequest): CardPublication | null {
  if (request.removed.has(formId) || request.allowed !== null && !request.allowed.has(formId)) { return null }
  let previous = cardPublications.get(formId)
  if (previous !== undefined && previous.request > request.number) { return null }
  let publication: CardPublication = { request: request.number, source: request.source,
    tail: previous === undefined ? Promise.resolve() : previous.tail, retired: false }
  cardPublications.set(formId, publication)
  return publication
}

async function publicationWork<T>(publication: CardPublication | null,
    work: (ready: Promise<void>) => Promise<T>): Promise<T> {
  if (publication === null) { return work(Promise.resolve()) }
  let ready = publication.tail
  let release: () => void = (): void => {}
  let completed = new Promise<void>((resolve): void => { release = resolve })
  publication.tail = ready.then((): Promise<void> => completed)
  try { return await work(ready) }
  finally { release() }
}

let cacheContext: common.Context | null = null
let cacheStore: Promise<WidgetSnapshotStore> | null = null

function deliveryCache(): Promise<WidgetSnapshotStore> {
  if (cacheStore === null) {
    cacheStore = (async (): Promise<WidgetSnapshotStore> => {
      let context: common.UIAbilityContext | null = AbilityContext.value
      if (context === null) { throw new Error('Main ability context is unavailable') }
      let dedicated = await application.createModuleContext(context, 'entry')
      if (dedicated === context) { throw new Error('EL1 cache requires a dedicated context') }
      dedicated.area = contextConstant.AreaMode.EL1
      cacheContext = dedicated
      return new WidgetSnapshotStore(cacheContext.cacheDir)
    })().catch((error: Error): never => {
      cacheStore = null
      throw error as Error
    })
  }
  return cacheStore
}

function cacheDelivered(identity: CardReadIdentity, data: MainCardBinding, current: () => boolean,
    batch: CardBatch): Promise<void> {
  if (data.source === null || data.frame.sourceVersion === undefined) { return Promise.resolve() }
  let source = data.source
  let key = JSON.stringify([source.appId, identity.dimension, source.stamp, source.revision, source.format2,
    data.frame.sourceVersion.stateDigest])
  identity.retain()
  let write = (async (): Promise<void> => {
    let cache = await deliveryCache()
    if (!current() || !sourceCurrent(identity, source) || batch.cached.has(key)) { return }
    batch.cached.add(key)
    let result = await cache.writeAfterDelivery(source.appId, data.frame, 1)
    if (result !== 'WRITTEN' && result !== 'STALE') {
      batch.cached.delete(key)
      console.warn('VERA-FORM cache: ' + result)
    }
  })().catch((error: Error): void => {
    batch.cached.delete(key)
    console.warn('VERA-FORM cache: ' + error.message)
  }).finally((): void => { identity.release() })
  return track(write, activeCacheWrites)
}

export function prepareInitialLiveBinding(projectId: string): Promise<formBindingData.FormBindingData> {
  let identity = new CardReadIdentity(projectId, '')
  let current = (): boolean => identity.current()
  identity.retain()
  return track((async (): Promise<formBindingData.FormBindingData> => {
    try {
      let data = await prepareMainBinding(identity, current, newBatch(), true, true)
      if (!current() || !sourceCurrent(identity, data.source)) { throw new Error('Widget refresh superseded') }
      return data.binding
    } finally { identity.release() }
  })(), activeUpdates)
}

export interface SourceCardHold {
  release: () => void
}

const sourceCardHolds: Map<string, Set<SourceCardHold>> = new Map<string, Set<SourceCardHold>>()

export function holdSourceCard(formId: string): SourceCardHold {
  retirePublication(formId, true)
  let holds = sourceCardHolds.get(formId)
  if (holds === undefined) { holds = new Set<SourceCardHold>(); sourceCardHolds.set(formId, holds) }
  let released = false
  let hold: SourceCardHold = { release: (): void => {
    if (released) { return }
    released = true
    holds!.delete(hold)
    if (holds!.size === 0 && sourceCardHolds.get(formId) === holds) {
      sourceCardHolds.delete(formId)
      pendingSourceCards.add(formId)
      armRefreshTimer()
    }
  } }
  holds.add(hold)
  return hold
}

function sourceCardAllowed(formId: string, hold?: SourceCardHold): boolean {
  let holds = sourceCardHolds.get(formId)
  return hold === undefined ? holds === undefined : holds !== undefined && holds.has(hold)
}

export interface WidgetActionTarget {
  appId: string
  program: ProgramRef
  options: AcquireOptions
  current: () => boolean
}

export async function resolveAppRefreshTarget(projectId: string, isCurrent: () => boolean): Promise<WidgetActionTarget | null> {
  if (projectId.length === 0 || !isCurrent()) { return null }
  try {
    await refreshMainBindings()
    if (!isCurrent() || formBindings.formsFor(projectId).length === 0) { return null }
    const project = store.getProject(projectId)
    if (project === null) { return null }
    const version = store.getLatestVersion(projectId)
    if (version === null || version.vbc2.length === 0) { return null }
    const createdAt = project.createdAt
    const versionId = version.id
    const vbc2 = version.vbc2
    const functions = deserializeVbc2(vbc2).functions
    if (!functions.some((fn): boolean => fn.name === 'widget') ||
        !functions.some((fn): boolean => fn.name === 'widgetRefresh')) { return null }
    const appId = projectId + '/' + versionId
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

export async function refreshWidgetActionTarget(action: WidgetAction): Promise<boolean> {
  await refreshMainBindings()
  return widgetActionTargetCurrent(action)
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
  await refreshMainBindings()
  if (!widgetActionTargetCurrent(action)) { return null }
  let identity = new CardReadIdentity(formBindings.projectFor(action.formId), action.formId)
  let current = (): boolean => identity.current() && widgetActionTargetCurrent(action)
  identity.retain()
  try {
    let data = await prepareMainBinding(identity, current, newBatch(), true, false, false)
    if (!current()) { return null }
    if (!sourceCurrent(identity, data.source)) { throw new Error('Widget refresh superseded') }
    if (!data.frame.live || data.frame.sourceVersion === undefined) { return null }
    return JSON.parse(JSON.stringify(data.frame)) as LiveFrame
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
      let publication = reservePublication(formId, request)
      if (publication === null) { return 'superseded' }
      identity = new CardReadIdentity(projectId, formId)
      let target = identity
      current = (): boolean => alive() && sourceCardAllowed(formId, sourceHold) &&
        cardPublications.get(formId) === publication && !publication.retired && target.current() &&
        (response === 'stale' || widgetActionTargetCurrent(expected!))
      identity.retain()
      return await publicationWork(publication, async (ready: Promise<void>): Promise<'delivered' | 'superseded' | 'failed'> => {
        let data = await prepareMainBinding(target, current, batch, true, false, false)
        if (!current()) { return 'superseded' }
        await ready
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
      activeRequests.delete(request)
      if (hold === undefined) { sourceHold?.release() }
      cardRefreshDiagnostic(batch, 'action')
    }
  })(), activeUpdates)
}

async function updateCardById(formId: string, live: boolean, projectId: string, mainProcess: boolean,
    request: CardRequest, batch: CardBatch, forceDelivery: boolean = false): Promise<void> {
  batch.cards++
  if (!sourceCardAllowed(formId)) { return }
  let publication = reservePublication(formId, request)
  if (publication === null) { return }
  let identity = new CardReadIdentity(projectId, formId)
  let current = (): boolean => sourceCardAllowed(formId) &&
    cardPublications.get(formId) === publication && !publication.retired && identity.current()
  if (!current()) { return }
  identity.retain()
  try {
    await publicationWork(publication, async (ready: Promise<void>): Promise<void> => {
      let data: MainCardBinding | null = null
      let formStarted = !mainProcess && live && STRICT_FORM_RENDER_ENABLED ? formRenderNow() : 0
      let binding: formBindingData.FormBindingData
      if (live && mainProcess) {
        const pending = pendingLivePrograms.get(projectId)
        let allowAbsent = !batch.reconcile && pending !== undefined && pending.appId === identity.program.appId &&
          identity.program.vbc2.length > 0 && await frameTask((): boolean =>
            pending.programKey === residentProgram(identity.program).programKey, current, false)
        data = await prepareMainBinding(identity, current, batch, false, allowAbsent)
        binding = data.binding
      } else if (live && STRICT_FORM_RENDER_ENABLED) {
        let refreshed = await liveFormRefresh(formId, formStarted)
        if (!refreshed.publish) { return }
        binding = refreshed.binding
      } else { binding = live ? liveBinding(projectId, formId) : buildFormBinding() }
      await ready
      if (!current() || data !== null && !sourceCurrent(identity, data.source)) { return }
      if (!forceDelivery && data !== null && alreadyDelivered(identity, data.frame)) { return }
      if (!mainProcess && live && STRICT_FORM_RENDER_ENABLED && formRenderNow() - formStarted >= FORM_RENDER_BUDGET_MS) { return }
      try { await formProvider.updateForm(formId, binding) }
      catch (error) { batch.updateFormErrors++; throw error as Error }
      let deliveredCurrent = (): boolean => sourceCardAllowed(formId) && !request.removed.has(formId) &&
        (request.allowed === null || request.allowed.has(formId)) && identity.current()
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
                  batch.framesBuilt += cardBatch.framesBuilt
                  batch.updateFormErrors += cardBatch.updateFormErrors
                }
              } catch (error) {
                console.warn('VERA-FORM reconcile: ' + (error as Error).message)
              } finally {
                if (deferred) { activeRequests.delete(cardRequest) }
              }
            })(), activeUpdates)
          })())
        }
      })(), activeUpdates)
      await Promise.all(work)
    } catch (error) {
      console.warn('VERA-FORM list: ' + (error as Error).message)
    } finally {
      activeRequests.delete(request)
      cardRefreshDiagnostic(batch, reason)
    }
  })()
}

export function refreshForms(excludeFormId: string = ''): Promise<void> {
  return refreshRunningForms(excludeFormId, true)
}

export function refreshProjectListForms(): Promise<void> {
  return refreshRunningForms('', false)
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
        await frameTask((): void => {
          let resident = residentProgram(pendingIdentity.program)
          pendingLivePrograms.set(projectId, { appId: pendingIdentity.program.appId, programKey: resident.programKey })
        }, (): boolean => pendingIdentity.current(), false)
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
      activeRequests.delete(request)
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
  if (identity.program.versionId.length === 0) { pendingLivePrograms.delete(projectId); return Promise.resolve() }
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
  pendingProjects.set(projectId, reason)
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
        let active = Array.from(activeUpdates).concat(Array.from(activeCacheWrites))
        if (active.length > 0) {
          let remaining = budget - (frameNow() - started)
          if (remaining <= 0) { break }
          if (!await waitForFlush(active, remaining)) { break }
        }
      } while (!expired() && (pendingProjects.size > 0 || pendingSourceCards.size > 0 ||
        activeUpdates.size > 0 || activeCacheWrites.size > 0))
    } finally {
      flushing = false
      flushPromise = null
      armRefreshTimer()
    }
  })
  return flushPromise
}
