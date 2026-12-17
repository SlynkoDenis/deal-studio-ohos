import { taskpool, util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { LiveFrame } from '../widget/CardModel'
import {
  WidgetSnapshotEntry, SnapshotRequest, SnapshotReply, SnapshotOptions,
  SNAPSHOT_MAX_BYTES, validRoot, cachePath, createEntry, parseEntry, snapshotJsonBytes, runWidgetSnapshotIoTask,
  SnapshotCleanupRequest, SnapshotCleanupReply, SNAPSHOT_CLEANUP_BATCH, snapshotAppId, runWidgetSnapshotCleanupTask
} from './WidgetSnapshotIo'

export { WidgetSnapshotEntry } from './WidgetSnapshotIo'

export type WidgetSnapshotWriteResult = 'WRITTEN' | 'STALE' | 'INELIGIBLE' | 'INVALID' | 'FAILED'

interface SnapshotPending {
  revision: number
  cancelled: boolean
}

interface SnapshotLane {
  tail: Promise<void>
  pending: Map<number, SnapshotPending[]>
  count: number
  blocked: boolean
}

interface SnapshotRoot {
  barrier: Promise<void>
  workers: Set<Promise<void>>
  writes: number
  cleanups: number
}

const lanes: Map<string, SnapshotLane> = new Map<string, SnapshotLane>()
const roots: Map<string, SnapshotRoot> = new Map<string, SnapshotRoot>()

function rootState(root: string): SnapshotRoot {
  let state: SnapshotRoot | undefined = roots.get(root)
  if (state === undefined) {
    state = { barrier: Promise.resolve(), workers: new Set<Promise<void>>(), writes: 0, cleanups: 0 }
    roots.set(root, state)
  }
  return state
}

function releaseRoot(root: string, state: SnapshotRoot): void {
  if (state.writes === 0 && state.cleanups === 0 && state.workers.size === 0 && roots.get(root) === state) { roots.delete(root) }
}

function record(value: Object, keys: string[]): boolean {
  return value !== null && typeof value === 'object' && !Array.isArray(value) &&
    !(value instanceof Date) && !(value instanceof Map) && !(value instanceof Set) &&
    !(value instanceof ArrayBuffer) && !ArrayBuffer.isView(value) &&
    Object.keys(value).every((key: string): boolean => keys.indexOf(key) >= 0)
}

function counter(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0
}

interface SnapshotDiagnostic {
  event: string
  result: string
  appId: string
  dimension: number
  durationMs: number
  snapshotAgeMs?: number
}

function snapshotDiagnosticNow(): number {
  try {
    let now = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)
    return Number.isFinite(now) && now >= 0 ? now : -1
  } catch (_error) { return -1 }
}

function snapshotDiagnostic(event: string, result: string, appId: string, size: number, started: number,
    entry?: WidgetSnapshotEntry): void {
  try {
    let ended = snapshotDiagnosticNow()
    let diagnostic: SnapshotDiagnostic = { event: event, result: result,
      appId: typeof appId === 'string' && appId.length <= 512 && /^[^\/\\\u0000-\u001f]+\/[^\/\\\u0000-\u001f]+$/.test(appId) ? appId : '',
      dimension: size === 2 || size === 3 || size === 4 ? size : 0,
      durationMs: started >= 0 && ended >= started ? ended - started : 0,
      snapshotAgeMs: entry === undefined ? undefined : Math.max(0, Date.now() - entry.at) }
    let message = JSON.stringify(diagnostic)
    if (event !== 'WIDGET_SNAPSHOT_READ') { console.info(message) }
    else if (result === 'READY' || result === 'MISSING') { console.debug(message) }
    else { console.warn(message) }
  } catch (_error) {}
}

@Concurrent
function snapshotTask(root: string, options: SnapshotOptions, request: SnapshotRequest): SnapshotReply {
  return runWidgetSnapshotIoTask(root, options, request)
}

@Concurrent
function cleanupTask(root: string, options: SnapshotOptions, request: SnapshotCleanupRequest): SnapshotCleanupReply {
  return runWidgetSnapshotCleanupTask(root, options, request)
}

export class WidgetSnapshotReader {
  private root: string

  constructor(el1CacheRoot: string) {
    if (!validRoot(el1CacheRoot)) { throw new Error('cache-root') }
    this.root = el1CacheRoot
  }

  read(appId: string, size: number): WidgetSnapshotEntry | null {
    let started = snapshotDiagnosticNow()
    let result: string = 'FAILED'
    let entry: WidgetSnapshotEntry | undefined
    try {
      let options: SnapshotOptions = { format: 1 }
      let request: SnapshotRequest = { operationId: '', kind: 'read', appId: appId, dimension: size }
      let reply = runWidgetSnapshotIoTask(this.root, options, request)
      if (reply.status === 'READY') { entry = parseEntry(reply.entryJson as string, appId, size) }
      result = reply.status
      return entry ?? null
    } catch (_error) { return null }
    finally { snapshotDiagnostic('WIDGET_SNAPSHOT_READ', result, appId, size, started, entry) }
  }
}

export class WidgetSnapshotStore {
  private root: string

  constructor(el1CacheRoot: string) {
    if (!validRoot(el1CacheRoot)) { throw new Error('cache-root') }
    this.root = el1CacheRoot.replace(/\/+/g, '/').replace(/\/$/, '') || '/'
  }

  private async execute(request: SnapshotRequest, lane?: SnapshotLane): Promise<SnapshotReply | null> {
    let timeout: number = -1
    try {
      let completed: () => void = (): void => {}
      let terminal = new Promise<void>((resolve: () => void): void => { completed = resolve })
      let options: SnapshotOptions = { format: 1 }
      let task = new taskpool.Task(snapshotTask, this.root, options, request)
      task.setTransferList([])
      let state: SnapshotRoot | undefined = lane === undefined ? undefined : rootState(this.root)
      let finished: boolean = false
      let finish = (): void => {
        if (finished) { return }
        finished = true
        if (lane !== undefined) {
          lane.blocked = false
          let key: string = this.root + '\u0000' + request.appId
          if (lane.count === 0 && lanes.get(key) === lane) { lanes.delete(key) }
        }
        if (state !== undefined) { state.workers.delete(terminal); releaseRoot(this.root, state) }
        completed()
      }
      task.onExecutionSucceeded(finish)
      task.onExecutionFailed(finish)
      if (state !== undefined) { state.workers.add(terminal) }
      let execution: Promise<Object>
      try { execution = taskpool.execute(task, taskpool.Priority.MEDIUM) }
      catch (error) { finish(); throw error as Error }
      let result: Promise<SnapshotReply | null> = execution.then(async (value: Object): Promise<SnapshotReply | null> => {
        await terminal
        return value as SnapshotReply
      }, (): null => null)
      let reply: SnapshotReply | null = await Promise.race([
        result,
        new Promise<null>((resolve): void => { timeout = setTimeout((): void => { resolve(null) }, 6000) })
      ])
      if (lane !== undefined && !finished) { lane.blocked = true }
      if (reply === null || !record(reply, ['operationId', 'kind', 'status', 'entryJson', 'storedRevision']) ||
          reply.operationId !== request.operationId || reply.kind !== request.kind) { return null }
      if (request.kind === 'write') {
        return reply.entryJson === undefined && (reply.storedRevision === undefined || counter(reply.storedRevision)) &&
          ['WRITTEN', 'STALE', 'FAILED'].indexOf(reply.status) >= 0 ? reply : null
      }
      if (reply.status === 'READY') { parseEntry(reply.entryJson as string, request.appId, request.dimension); return reply }
      return reply.entryJson === undefined && ['MISSING', 'CORRUPT', 'FAILED'].indexOf(reply.status) >= 0 ? reply : null
    } catch (_error) { return null }
    finally { if (timeout >= 0) { clearTimeout(timeout) } }
  }

  private async executeCleanup(request: SnapshotCleanupRequest): Promise<SnapshotCleanupReply | null> {
    try {
      let completed: () => void = (): void => {}
      let terminal = new Promise<void>((resolve: () => void): void => { completed = resolve })
      let options: SnapshotOptions = { format: 1 }
      let task = new taskpool.Task(cleanupTask, this.root, options, request)
      task.setTransferList([])
      task.onExecutionSucceeded(completed)
      task.onExecutionFailed(completed)
      let execution = taskpool.execute(task, taskpool.Priority.MEDIUM)
      let reply: SnapshotCleanupReply | null = await execution.then((value: Object): SnapshotCleanupReply => value as SnapshotCleanupReply,
        (): null => null)
      await terminal
      if (reply === null || !record(reply, ['operationId', 'kind', 'status', 'names']) ||
          reply.operationId !== request.operationId || reply.kind !== request.kind) { return null }
      if (request.kind === 'list') {
        return reply.status === 'LISTED' && Array.isArray(reply.names) &&
          reply.names.every((name: string): boolean => snapshotAppId(name) !== null) ? reply : null
      }
      return reply.status === 'DELETED' && reply.names === undefined ? reply : null
    } catch (_error) { return null }
  }

  private cleanup(remove: (name: string, appId: string) => boolean, scope?: string, exact: boolean = false): Promise<void> {
    let state = rootState(this.root)
    let drains: Promise<void>[] = [state.barrier]
    let prefix = this.root + '\u0000'
    for (let key of Array.from(lanes.keys())) {
      if (!key.startsWith(prefix)) { continue }
      let lane = lanes.get(key) as SnapshotLane
      drains.push(lane.tail)
      let appId = key.substring(prefix.length)
      if (scope !== undefined && (exact ? appId === scope : appId.startsWith(scope))) {
        for (let pending of Array.from(lane.pending.values())) {
          for (let write of pending) { write.cancelled = true }
        }
      }
    }
    state.cleanups++
    let pending = Promise.all(drains).then(async (): Promise<void> => {
      await Promise.all(Array.from(state.workers))
      let request: SnapshotCleanupRequest = { operationId: util.generateRandomUUID(), kind: 'list' }
      let reply = await this.executeCleanup(request)
      if (reply === null) { return }
      let names = (reply.names as string[]).filter((name: string): boolean => remove(name, snapshotAppId(name) as string))
      for (let offset = 0; offset < names.length; offset += SNAPSHOT_CLEANUP_BATCH) {
        let deletion: SnapshotCleanupRequest = {
          operationId: util.generateRandomUUID(), kind: 'delete', names: names.slice(offset, offset + SNAPSHOT_CLEANUP_BATCH)
        }
        if (await this.executeCleanup(deletion) === null) { return }
      }
    }).then((): void => {}, (): void => {}).finally((): void => {
      state.cleanups--
      releaseRoot(this.root, state)
    })
    state.barrier = pending
    return pending
  }

  purge(scope: string, exact: boolean): Promise<void> {
    return this.cleanup((_name: string, appId: string): boolean => exact ? appId === scope : appId.startsWith(scope), scope, exact)
  }

  sweep(keep: (appId: string) => boolean): Promise<void> {
    return this.cleanup((name: string, appId: string): boolean => name.endsWith('.tmp') || !keep(appId))
  }

  async read(appId: string, size: number): Promise<WidgetSnapshotEntry | null> {
    let started = snapshotDiagnosticNow()
    let result: string = 'FAILED'
    let entry: WidgetSnapshotEntry | undefined
    try {
      cachePath(this.root, appId, size)
      let request: SnapshotRequest = { operationId: util.generateRandomUUID(), kind: 'read', appId: appId, dimension: size }
      let reply = await this.execute(request)
      if (reply?.status === 'READY') { entry = parseEntry(reply.entryJson as string, appId, size) }
      result = reply?.status ?? 'FAILED'
      return entry ?? null
    } catch (_error) { return null }
    finally { snapshotDiagnostic('WIDGET_SNAPSHOT_READ', result, appId, size, started, entry) }
  }

  async writeAfterDelivery(appId: string, frame: LiveFrame, successfulDeliveries: number): Promise<WidgetSnapshotWriteResult> {
    let started = snapshotDiagnosticNow()
    let diagnosticEntry: WidgetSnapshotEntry | undefined
    let finish = (result: WidgetSnapshotWriteResult): WidgetSnapshotWriteResult => {
      snapshotDiagnostic('WIDGET_SNAPSHOT_WRITE', result, appId, diagnosticEntry?.dimension ?? 0, started,
        result === 'WRITTEN' ? diagnosticEntry : undefined)
      return result
    }
    if (!counter(successfulDeliveries) || successfulDeliveries === 0) { return finish('INELIGIBLE') }
    let entry: WidgetSnapshotEntry
    let json: string
    let lane: SnapshotLane
    let key: string
    let size: number
    let revision: number
    let operationId: string
    let state: SnapshotRoot
    let barrier: Promise<void>
    let admitted: SnapshotPending
    try {
      operationId = util.generateRandomUUID()
      entry = createEntry(appId, frame)
      diagnosticEntry = entry
      size = entry.dimension
      revision = entry.sourceVersion.revision
      json = JSON.stringify(entry)
      if (snapshotJsonBytes(json) > SNAPSHOT_MAX_BYTES) { return finish('INVALID') }
      key = this.root + '\u0000' + appId
      let existing = lanes.get(key)
      lane = existing === undefined ? { tail: Promise.resolve(), pending: new Map<number, SnapshotPending[]>(), count: 0, blocked: false } : existing
      let current = roots.get(this.root)
      if (lane.blocked && (current === undefined || current.cleanups === 0)) { return finish('FAILED') }
      let revisions = lane.pending.get(size) || []
      if (revisions.some((value: SnapshotPending): boolean => !value.cancelled && value.revision > revision)) { return finish('STALE') }
      admitted = { revision: revision, cancelled: false }
      revisions.push(admitted)
      lane.pending.set(size, revisions)
      lane.count++
      lanes.set(key, lane)
      state = rootState(this.root)
      state.writes++
      barrier = state.barrier
    } catch (_error) { return finish('INVALID') }
    let request: SnapshotRequest = {
      operationId: operationId, kind: 'write', appId: appId, dimension: size, entryJson: json, checkStored: true
    }
    let pending = lane.tail.then(async (): Promise<WidgetSnapshotWriteResult> => {
      await barrier
      if (admitted.cancelled || lane.blocked) { return 'FAILED' }
      let reply = await this.execute(request, lane)
      return reply !== null && (reply.status === 'WRITTEN' || reply.status === 'STALE') ? reply.status : 'FAILED'
    })
    lane.tail = pending.then((): void => {}, (): void => {})
    try { return finish(await pending) } catch (_error) { return finish('FAILED') }
    finally {
      let revisions = lane.pending.get(size) as SnapshotPending[]
      revisions.splice(revisions.indexOf(admitted), 1)
      if (revisions.length === 0) { lane.pending.delete(size) }
      if (--lane.count === 0 && !lane.blocked && lanes.get(key) === lane) { lanes.delete(key) }
      state.writes--
      releaseRoot(this.root, state)
    }
  }
}
