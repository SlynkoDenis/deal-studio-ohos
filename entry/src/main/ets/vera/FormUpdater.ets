import { application, common, contextConstant } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { formBindingData, formProvider } from '@kit.FormKit'
import { store } from './ProjectStore'
import { LiveFrame, compactFrame, cardJsonBytes } from '../widget/CardModel'
import { buildWidgetFrame, prepareWidgetFrame, createWidgetFrameBudget, placeholderFrame,
  PreparedWidgetFrame, WidgetFrameBudget, WidgetFrameProgram, WidgetFrameError, LIVE_MAX_JSON } from '../runtime/WidgetFrameBuilder'
import type { StateSnapshot } from '../runtime/shared/StatePort'
import { stateDigestOf } from '../runtime/WidgetFrameDigest'
import { WidgetStateReader } from '../runtime/WidgetStateReader'
import { WidgetSnapshotStore } from '../runtime/WidgetSnapshotStore'
import { veraStateStamp } from './VeraStateStamp'
import { formBindings, refreshFormBindings, setFormRegistryChanged, setFormRemoved } from './FormBindings'
import { liveBinding, liveFormRefresh, formRenderNow, STRICT_FORM_RENDER_ENABLED,
  FORM_RENDER_BUDGET_MS } from './LiveFormService'
import { AbilityContext } from './VeraPermissions'

export type CardRefreshCommittedReader = (appId: string) => StateSnapshot | null | undefined

let committedReader: CardRefreshCommittedReader | null = null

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
    chargedFrameMs = 0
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
      finally { chargedFrameMs += Math.max(0, frameNow() - started) }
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

interface CardBatch {
  reads: Map<string, Promise<CardSource | null>>
  cached: Set<string>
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
  for (let appId of knownSources.keys()) { if (matches(appId)) { knownSources.delete(appId) } }
  for (let appId of preparedSources.keys()) { if (matches(appId)) { preparedSources.delete(appId) } }
  for (let appId of residentSources.keys()) { if (matches(appId)) { residentSources.delete(appId) } }
  let pending = pendingLivePrograms.get(projectId)
  if (pending !== undefined && matches(pending.appId)) { pendingLivePrograms.delete(projectId) }
  unavailableRetries.delete(projectId)
}

function purgeWidgetSnapshots(projectId: string, versionId?: string): void {
  let scope = versionId === undefined ? projectId + '/' : projectId + '/' + versionId
  deliveryCache().then((cache: WidgetSnapshotStore): void => {
    cache.purge(scope, versionId !== undefined)
  }).catch((error: Error): void => {
    console.warn('VERA-FORM snapshot purge: ' + error.message)
  })
}

export function sweepWidgetSnapshots(): Promise<void> {
  return deliveryCache().then((cache: WidgetSnapshotStore): void => {
    let projects = new Map<string, boolean>()
    let versions = new Map<string, boolean>()
    cache.sweep((appId: string): boolean => {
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
  })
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
    immediate: boolean): Promise<CardSource | null> {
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
  if (snapshot === null) { throw new CardSourceUnavailableError() }
  let source: CardSource
  if (snapshot !== undefined) {
    source = snapshotSource(snapshot)
  } else {
    let load = await new WidgetStateReader(store.stateRoot()).readCommitted(program.appId, stamp)
    if (!current()) { throw new Error('Widget refresh superseded') }
    snapshot = actorSnapshot(program.appId)
    if (snapshot === null) { throw new CardSourceUnavailableError() }
    unavailableRetries.delete(program.projectId)
    if (snapshot !== undefined) {
      source = snapshotSource(snapshot)
    } else {
      if (load.kind === 'ABSENT') {
        if (knownSources.has(program.appId)) { throw new Error('Widget committed state became absent') }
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
    if (latest === null) { throw new CardSourceUnavailableError() }
    let committed = latest !== undefined ? snapshotSource(latest) : source
    if (committed.appId !== program.appId || committed.stamp !== stamp) {
      throw new Error('Widget committed identity mismatch')
    }
    return rememberSource(committed, latest !== undefined)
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

function newBatch(): CardBatch { return { reads: new Map<string, Promise<CardSource | null>>(), cached: new Set<string>() } }

function compactCard(frame: LiveFrame): CompactCardFrame {
  let compact = compactFrame(frame) as Object as Record<string, Object>
  let formId = compact['formId'] as string
  let seq = compact['seq'] as string
  return { compact: compact, bytes: cardJsonBytes(JSON.stringify(compact)),
    formIdBytes: cardJsonBytes(JSON.stringify(formId)), seqBytes: cardJsonBytes(JSON.stringify(seq)) }
}

function cardBinding(base: CompactCardFrame, formId: string): formBindingData.FormBindingData {
  let compact: Record<string, Object> = {}
  let source = base.compact
  for (let key of Object.keys(source)) { compact[key] = source[key] }
  let seq = util.generateRandomUUID()
  compact['formId'] = formId
  compact['seq'] = seq
  let bytes = base.bytes - base.formIdBytes - base.seqBytes +
    cardJsonBytes(JSON.stringify(formId)) + cardJsonBytes(JSON.stringify(seq))
  if (bytes > LIVE_MAX_JSON) { throw new WidgetFrameError('CARD_LIMIT') }
  return formBindingData.createFormBindingData(compact)
}

async function prepareMainBinding(identity: CardReadIdentity, current: () => boolean, batch: CardBatch,
    immediate: boolean, initial: boolean): Promise<MainCardBinding> {
  let program = identity.program
  let reading = batch.reads.get(program.appId)
  if (reading === undefined) {
    reading = readCardSource(identity, (): boolean => identity.current(false), immediate)
    batch.reads.set(program.appId, reading)
  }
  let source = await reading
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
    if (resident.prepared === null) {
      try {
        resident.prepared = prepareWidgetFrame(program, source.encoded, { vmGeneration: source.generation,
          revision: source.revision, stamp: source.stamp, stateDigest: source.format2 ? undefined : '' }, { budget: budget })
      } catch (error) {
        prepared.failure = error as Error
        throw error as Error
      }
    }
    built = resident
    let frame = resident.frames.get(identity.dimension)
    try {
      if (frame === undefined) {
        frame = buildWidgetFrame(resident.prepared!, identity.dimension, { budget: budget })
      }
      let compact = resident.compacts.get(identity.dimension)
      if (compact === undefined) {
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
  allowed: Set<string> | null
  removed: Set<string>
}

const activeRequests: Set<CardRequest> = new Set<CardRequest>()

function beginCardRequest(): CardRequest {
  setFormRemoved(retirePublication)
  let request: CardRequest = { number: ++cardRefreshRequest, allowed: null, removed: new Set<string>() }
  activeRequests.add(request)
  return request
}

interface CardPublication {
  request: number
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

function retirePublication(formId: string): void {
  for (let request of activeRequests) { request.removed.add(formId) }
  const publication = cardPublications.get(formId)
  if (publication === undefined) { return }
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
  let publication: CardPublication = { request: request.number, tail: previous === undefined ? Promise.resolve() : previous.tail,
    retired: false }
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
    batch: CardBatch): void {
  if (data.source === null || data.frame.sourceVersion === undefined) { return }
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
  track(write, activeCacheWrites)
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

async function updateCardById(formId: string, live: boolean, projectId: string, mainProcess: boolean,
    request: CardRequest, batch: CardBatch): Promise<void> {
  let publication = reservePublication(formId, request)
  if (publication === null) { return }
  let identity = new CardReadIdentity(projectId, formId)
  let current = (): boolean => cardPublications.get(formId) === publication && !publication.retired && identity.current()
  if (!current()) { return }
  identity.retain()
  try {
    await publicationWork(publication, async (ready: Promise<void>): Promise<void> => {
      let data: MainCardBinding | null = null
      let formStarted = !mainProcess && live && STRICT_FORM_RENDER_ENABLED ? formRenderNow() : 0
      let binding: formBindingData.FormBindingData
      if (live && mainProcess) {
        const pending = pendingLivePrograms.get(projectId)
        let allowAbsent = pending !== undefined && pending.appId === identity.program.appId &&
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
      if (!mainProcess && live && STRICT_FORM_RENDER_ENABLED && formRenderNow() - formStarted >= FORM_RENDER_BUDGET_MS) { return }
      await formProvider.updateForm(formId, binding)
      if (data !== null) { cacheDelivered(identity, data, current, batch) }
    })
  } finally { identity.release() }
}

function refreshRunningForms(excludeFormId: string, includeLive: boolean): Promise<void> {
  let request = beginCardRequest()
  return track((async (): Promise<void> => {
    try {
      await refreshMainBindings()
      let live = new Set<string>(formBindings.liveIds())
      let batch = newBatch()

      await Promise.all(formBindings.runningIds().filter((formId: string): boolean => formId !== excludeFormId &&
        (live.has(formId) ? includeLive : true)).map(async (formId: string): Promise<void> => {
        let projectId = formBindings.projectFor(formId)
        try {
          await updateCardById(formId, live.has(formId), projectId, true, request, batch)
        } catch (error) {
          console.warn('VERA-FORM refresh: ' + (error as Error).message)
          if (error instanceof CardSourceUnavailableError) { retryUnavailableCard(projectId) }
        }
      }))
    } catch (error) {
      console.warn('VERA-FORM list: ' + (error as Error).message)
    } finally { activeRequests.delete(request) }
  })(), activeUpdates)
}

export function refreshForms(excludeFormId: string = ''): Promise<void> {
  return refreshRunningForms(excludeFormId, true)
}

export function refreshProjectListForms(): Promise<void> {
  return refreshRunningForms('', false)
}

function refreshBoundProject(projectId: string, excludeFormId: string, mainProcess: boolean,
    reconciliation: boolean, pendingIdentity?: CardReadIdentity): Promise<void> {
  let request = beginCardRequest()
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
      let batch = newBatch()
      await Promise.all(formBindings.formsFor(projectId).filter((id: string): boolean => id !== excludeFormId)
        .map(async (formId: string): Promise<void> => {
          try {
            await updateCardById(formId, true, projectId, mainProcess, request, batch)
          } catch (error) {
            console.warn('VERA-FORM refresh ' + formId + ': ' + (error as Error).message)
            if (error instanceof CardSourceUnavailableError) { retryUnavailableCard(projectId) }
          }
        }))
    } finally {
      activeRequests.delete(request)
      pendingIdentity?.release()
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

function retryUnavailableCard(projectId: string): void {
  if (projectId.length === 0) { return }
  let attempts = unavailableRetries.get(projectId)
  if (attempts === undefined) { attempts = 0 }
  if (attempts >= CARD_UNAVAILABLE_RETRY_LIMIT) { return }
  unavailableRetries.set(projectId, attempts + 1)
  scheduleCardRefresh(projectId)
}

let refreshTimer: number = -1
const pendingProjects: Set<string> = new Set<string>()
let flushing: boolean = false
let flushPromise: Promise<void> | null = null

function refreshPendingProjects(): void {
  let projects = Array.from(pendingProjects)
  pendingProjects.clear()
  for (let id of projects) {
    refreshProjectCards(id, '', true).catch((error: Error): void => {
      console.warn('VERA-FORM scheduled refresh: ' + error.message)
    })
  }
}

export function scheduleCardRefresh(projectId: string): void {
  if (projectId.length === 0) { return }
  pendingProjects.add(projectId)
  if (refreshTimer >= 0 || flushing) { return }
  refreshTimer = setTimeout((): void => {
    refreshTimer = -1
    refreshPendingProjects()
  }, CARD_REFRESH_MS)
}

export const BACKGROUND_FLUSH_MS: number = 3000

function waitForFlush(active: Promise<void>[], remainingMs: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    let timer: number = -1
    let done = (): void => {
      if (timer >= 0) { clearTimeout(timer); timer = -1 }
      resolve()
    }
    timer = setTimeout(done, Math.max(0, remainingMs))
    Promise.all(active).then((): void => done(), (): void => done())
  })
}

export function flushCardRefreshes(budgetMs?: number): Promise<void> {
  if (flushPromise !== null) { return flushPromise }
  let budget = budgetMs === undefined ? BACKGROUND_FLUSH_MS : budgetMs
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
          await waitForFlush(active, remaining)
        }
      } while (!expired() && (pendingProjects.size > 0 || activeUpdates.size > 0 || activeCacheWrites.size > 0))
    } finally {
      flushing = false
      flushPromise = null
      if (pendingProjects.size > 0 && refreshTimer < 0) {
        refreshTimer = setTimeout((): void => {
          refreshTimer = -1
          refreshPendingProjects()
        }, CARD_REFRESH_MS)
      }
    }
  })
  return flushPromise
}
