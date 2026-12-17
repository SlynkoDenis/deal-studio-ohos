import { application, common, contextConstant } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { formBindingData } from '@kit.FormKit'
import { store } from './ProjectStore'
import { LiveFrame, cardJsonBytes } from '../widget/CardModel'
import { compactWidgetDelivery } from '../widget/WidgetAction'
import { buildWidgetFrame, prepareWidgetFrame, createWidgetFrameBudget, placeholderFrame, removedAppFrame,
  clockWidgetFrame, isClockWidgetError, PreparedWidgetFrame, WidgetFrameBudget, WidgetFrameProgram, WidgetFrameError,
  LIVE_MAX_JSON } from '../runtime/WidgetFrameBuilder'
import type { StateSnapshot } from '../runtime/shared/StatePort'
import { stateDigestOf } from '../runtime/WidgetFrameDigest'
import { WidgetStateReader } from '../runtime/WidgetStateReader'
import { WidgetSnapshotEntry, WidgetSnapshotStore } from '../runtime/WidgetSnapshotStore'
import { veraStateStamp } from './VeraStateStamp'
import { formBindings } from './FormBindings'
import { AbilityContext } from './VeraPermissions'

export type CardRefreshCommittedReader = (appId: string) => StateSnapshot | null | undefined

type ResetUnavailableCard = (projectId: string) => void

let committedReader: CardRefreshCommittedReader | null = null

export function setCardFrameCommittedReader(reader: CardRefreshCommittedReader): void {
  committedReader = reader
}

function actorSnapshot(appId: string): StateSnapshot | null | undefined {
  if (committedReader === null) { throw new Error('Card refresh committed reader is not configured') }
  return committedReader(appId)
}

export class CardSourceUnavailableError extends Error {
  constructor() {
    super('Widget committed actor unavailable')
    this.name = 'CardSourceUnavailableError'
  }
}

export class CardReadIdentity {
  projectId: string
  formId: string
  dimension: number
  program: WidgetFrameProgram
  readonly projectExists: boolean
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
    this.projectExists = project !== null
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
    if ((project !== null) !== this.projectExists) { return false }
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

export function frameNow(): number { return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) }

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
  /** Internal content identity of CardSource.encoded; not the frame's stateDigest. */
  contentDigest: string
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

export interface MainCardBinding {
  source: CardSource | null
  frame: LiveFrame
  binding: formBindingData.FormBindingData
}

interface CardRefreshDiagnostic {
  event: string
  reason: string
  cards: number
  skipped: number
  framesBuilt: number
  durationMs: number
  updateFormErrors: number
}

export interface CardBatch {
  started: number
  /** Cards that went through the update (hold and publication gates passed). */
  cards: number
  /** Cards not touched because their source card was held or a newer publication superseded this one. */
  skipped: number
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

const activeIdentities: Set<CardReadIdentity> = new Set<CardReadIdentity>()
const INACTIVE_WIDGET_CACHE_LIMIT: number = 8
const INACTIVE_WIDGET_CACHE_BYTES: number = 2 * 1024 * 1024
const pendingLivePrograms: Map<string, PendingCardProgram> = new Map<string, PendingCardProgram>()
const knownSources: Map<string, CardSourceMetadata> = new Map<string, CardSourceMetadata>()
const preparedSources: Map<string, PreparedCardSource> = new Map<string, PreparedCardSource>()
const residentSources: Map<string, ResidentCardSource> = new Map<string, ResidentCardSource>()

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

export function trimPreparedSources(): void {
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

export function invalidateCardReads(matches: (appId: string) => boolean): void {
  for (let identity of activeIdentities) {
    if (matches(identity.program.appId)) { identity.invalidate() }
  }
}

export function forgetCardSources(projectId: string, matches: (appId: string) => boolean): void {
  for (let appId of knownSources.keys()) { if (matches(appId)) { knownSources.delete(appId) } }
  for (let appId of preparedSources.keys()) { if (matches(appId)) { preparedSources.delete(appId) } }
  for (let appId of residentSources.keys()) { if (matches(appId)) { residentSources.delete(appId) } }
  let pending = pendingLivePrograms.get(projectId)
  if (pending !== undefined && matches(pending.appId)) { pendingLivePrograms.delete(projectId) }
}

export function markPendingCardProgram(projectId: string, identity: CardReadIdentity): Promise<void> {
  return frameTask((): void => {
    let resident = residentProgram(identity.program)
    pendingLivePrograms.set(projectId, { appId: identity.program.appId, programKey: resident.programKey })
  }, (): boolean => identity.current(), false)
}

export function clearPendingCardProgram(projectId: string): void { pendingLivePrograms.delete(projectId) }

export function matchPendingCardProgram(projectId: string, identity: CardReadIdentity,
    current: () => boolean): Promise<boolean> | null {
  const pending = pendingLivePrograms.get(projectId)
  if (pending === undefined || pending.appId !== identity.program.appId || identity.program.vbc2.length === 0) { return null }
  return frameTask((): boolean => pending.programKey === residentProgram(identity.program).programKey, current, false)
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

function sourceContentDigest(source: CardSource): string {
  return stateDigestOf(source.encoded)
}

function sameMetadata(a: CardSourceMetadata, b: CardSourceMetadata): boolean {
  return a.appId === b.appId && a.stamp === b.stamp && a.revision === b.revision &&
    a.format2 === b.format2 && a.contentDigest === b.contentDigest
}

function rememberSource(source: CardSource, authoritative: boolean = false): CardSource {
  let previous = knownSources.get(source.appId)
  let resident = residentSources.get(source.appId)!
  let unchanged = resident.source !== null && sameContent(resident.source, source)
  let contentDigest = unchanged && previous !== undefined ? previous.contentDigest : sourceContentDigest(source)
  if (!authoritative && previous !== undefined && (source.revision < previous.revision ||
      (source.revision === previous.revision && (source.stamp !== previous.stamp ||
        contentDigest !== previous.contentDigest)))) { throw new Error('Widget committed snapshot superseded') }
  knownSources.set(source.appId, { appId: source.appId, stamp: source.stamp, revision: source.revision,
    format2: source.format2, contentDigest: contentDigest })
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

async function readCardSource(identity: CardReadIdentity, current: () => boolean, resetUnavailableCard: ResetUnavailableCard,
    immediate: boolean, reconcile: boolean): Promise<CardSource | null> {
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

export function sourceCurrent(identity: CardReadIdentity, source: CardSource | null): boolean {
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

export function newBatch(reconcile: boolean = false, diagnoseReconcile: boolean = reconcile): CardBatch {
  return { started: Date.now(), cards: 0, skipped: 0, framesBuilt: 0, updateFormErrors: 0,
    reads: new Map<string, Promise<CardSource | null>>(), cached: new Set<string>(), unavailable: new Set<string>(),
    reconcile: reconcile, diagnoseReconcile: diagnoseReconcile, reconcileSelections: new Set<string>(),
    cacheReads: new Map<string, Promise<WidgetSnapshotEntry | null>>(), cacheDigestSource: null,
    cacheDigest: '' }
}

export function cardRefreshDiagnostic(batch: CardBatch, reason: string): void {
  try {
    let diagnostic: CardRefreshDiagnostic = { event: 'CARD_REFRESH', reason: reason, cards: batch.cards,
      skipped: batch.skipped, framesBuilt: batch.framesBuilt, durationMs: Math.max(0, Date.now() - batch.started),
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
    batch.cacheDigest = sourceContentDigest(source)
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

export function removedAppBinding(identity: CardReadIdentity): formBindingData.FormBindingData {
  return cardBinding(compactCard(removedAppFrame(identity.dimension)), identity.formId)
}

function retryableFrameFailure(error: Error): boolean {
  return error instanceof WidgetFrameError && error.result === 'OVERRUN'
}

export async function prepareMainBinding(identity: CardReadIdentity, current: () => boolean, batch: CardBatch,
    resetUnavailableCard: ResetUnavailableCard, immediate: boolean, initial: boolean,
    sharedRead: boolean = true): Promise<MainCardBinding> {
  let program = identity.program
  let reading = batch.reads.get(program.appId)
  if (reading === undefined) {
    reading = readCardSource(identity, sharedRead ? (): boolean => identity.current(false) : current,
      resetUnavailableCard, immediate, batch.diagnoseReconcile)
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
          revision: source.revision, stamp: source.stamp, stateDigest: source.format2 ? undefined : '' },
          stateDigestOf, { budget: budget })
      } catch (error) {
        if (!retryableFrameFailure(error as Error)) { prepared.failure = error as Error }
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
      if (isClockWidgetError(error as Error)) {
        let frame = clockWidgetFrame(identity.dimension, program.versionId, identity.projectId, program.title, program.icon)
        return { source: source, frame: frame, binding: cardBinding(compactCard(frame), identity.formId) }
      }
      if (!retryableFrameFailure(error as Error)) {
        prepared.failures.set(identity.dimension, error as Error)
      }
      throw error as Error
    }
  }, (): boolean => current(), immediate, (data: MainCardBinding): void => {
    if (built !== null && !built.frames.has(identity.dimension)) {
      built.frames.set(identity.dimension, data.frame)
      built.bytes += 2 * JSON.stringify(data.frame).length
    }
  }, (error: Error): void => {
    if (built !== null && error instanceof WidgetFrameError && !retryableFrameFailure(error as Error)) {
      preparedSources.get(program.appId)?.failures.set(identity.dimension, error as Error)
    }
  })
}

const activeCacheWrites: Set<Promise<void>> = new Set<Promise<void>>()
let cacheContext: common.Context | null = null
let cacheStore: Promise<WidgetSnapshotStore> | null = null

export function track<T>(work: Promise<T>, active: Set<Promise<void>>): Promise<T> {
  let settled = work.then((): void => {}, (): void => {})
  active.add(settled)
  settled.then((): void => { active.delete(settled) })
  return work
}

export function pendingSnapshotWrites(): Promise<void>[] { return Array.from(activeCacheWrites) }
export function hasPendingSnapshotWrites(): boolean { return activeCacheWrites.size > 0 }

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

export function cacheDelivered(identity: CardReadIdentity, data: MainCardBinding, current: () => boolean,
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

export function purgeWidgetSnapshots(projectId: string, versionId?: string): void {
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
