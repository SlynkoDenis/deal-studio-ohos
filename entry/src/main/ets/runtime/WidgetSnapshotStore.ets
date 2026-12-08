import { taskpool, util } from '@kit.ArkTS'
import { LiveFrame } from '../widget/CardModel'
import {
  WidgetSnapshotEntry, SnapshotRequest, SnapshotReply, SnapshotOptions,
  SNAPSHOT_MAX_BYTES, validRoot, cachePath, createEntry, parseEntry, snapshotJsonBytes, runWidgetSnapshotIoTask,
  purgeSnapshots, sweepSnapshots
} from './WidgetSnapshotIo'

export { WidgetSnapshotEntry } from './WidgetSnapshotIo'

export type WidgetSnapshotWriteResult = 'WRITTEN' | 'STALE' | 'INELIGIBLE' | 'INVALID' | 'FAILED'

interface SnapshotLane {
  tail: Promise<void>
  pending: Map<number, number[]>
  count: number
  blocked: boolean
}

const lanes: Map<string, SnapshotLane> = new Map<string, SnapshotLane>()

function record(value: Object, keys: string[]): boolean {
  return value !== null && typeof value === 'object' && !Array.isArray(value) &&
    !(value instanceof Date) && !(value instanceof Map) && !(value instanceof Set) &&
    !(value instanceof ArrayBuffer) && !ArrayBuffer.isView(value) &&
    Object.keys(value).every((key: string): boolean => keys.indexOf(key) >= 0)
}

function counter(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0
}

@Concurrent
function snapshotTask(root: string, options: SnapshotOptions, request: SnapshotRequest): SnapshotReply {
  return runWidgetSnapshotIoTask(root, options, request)
}

export class WidgetSnapshotReader {
  private root: string

  constructor(el1CacheRoot: string) {
    if (!validRoot(el1CacheRoot)) { throw new Error('cache-root') }
    this.root = el1CacheRoot
  }

  read(appId: string, size: number): WidgetSnapshotEntry | null {
    try {
      let reply = runWidgetSnapshotIoTask(this.root, { format: 1 }, { operationId: '', kind: 'read', appId: appId, dimension: size })
      return reply.status === 'READY' ? parseEntry(reply.entryJson as string, appId, size) : null
    } catch (_error) { return null }
  }
}

export class WidgetSnapshotStore {
  private root: string
  private lastWritten: Map<string, Map<number, number>> = new Map<string, Map<number, number>>()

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
      let finished: boolean = false
      let finish = (): void => {
        if (finished) { return }
        finished = true
        if (lane !== undefined) {
          lane.blocked = false
          let key: string = this.root + '\u0000' + request.appId
          if (lane.count === 0 && lanes.get(key) === lane) { lanes.delete(key) }
        }
        completed()
      }
      task.onExecutionSucceeded(finish)
      task.onExecutionFailed(finish)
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
      if (reply === null || !record(reply, ['operationId', 'kind', 'status', 'entryJson', 'storeRevision']) ||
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

  purge(scope: string, exact: boolean): void {
    purgeSnapshots(this.root, scope, exact)
    let prefix = this.root + '\u0000' + scope
    for (let key of Array.from(this.lastWritten.keys())) {
      if (exact ? key === prefix : key.startsWith(prefix)) { this.lastWritten.delete(key) }
    }
  }

  sweep(keep: (appid: string) => boolean): void { sweepSnapshots(this.root, keep) }

  async read(appId: string, size: number): Promise<WidgetSnapshotEntry | null> {
    try {
      cachePath(this.root, appId, size)
      let reply = await this.execute({ operationId: util.generateRandomUUID(), kind: 'read', appId: appId, dimension: size })
      return reply !== null && reply.status === 'READY' ? parseEntry(reply.entryJson as string, appId, size) : null
    } catch (_error) { return null }
  }

  async writeAfterDelivery(appId: string, frame: LiveFrame, successfulDeliveries: number): Promise<WidgetSnapshotWriteResult> {
    if (!counter(successfulDeliveries) || successfulDeliveries === 0) { return 'INELIGIBLE' }
    let entry: WidgetSnapshotEntry
    let json: string
    let lane: SnapshotLane
    let key: string
    let size: number
    let revision: number
    let operationId: string
    let checkStored: boolean = true
    try {
      operationId = util.generateRandomUUID()
      entry = createEntry(appId, frame)
      size = entry.dimension
      revision = entry.sourceVersion.revision
      json = JSON.stringify(entry)
      if (snapshotJsonBytes(json) > SNAPSHOT_MAX_BYTES) { return 'INVALID' }
      key = this.root + '\u0000' + appId
      let knownBySize = this.lastWritten.get(key)
      let known = knownBySize === undefined ? undefined : knownBySize.get(size)
      if (known !== undefined && revision < known) { return 'STALE' }
      checkStored = known === undefined
      let existing = lanes.get(key)
      lane = existing === undefined ? { tail: Promise.resolve(), pending: new Map<number, number[]>(), count: 0, blocked: false } : existing
      if (lane.blocked) { return 'FAILED' }
      let revisions = lane.pending.get(size) || []
      if (revisions.some((value: number): boolean => value > revision)) { return 'STALE' }
      revisions.push(revision)
      lane.pending.set(size, revisions)
      lane.count++
      lanes.set(key, lane)
    } catch (_error) { return 'INVALID' }
    let request: SnapshotRequest = {
      operationId: operationId, kind: 'write', appId: appId, dimension: size, entryJson: json, checkStored: checkStored
    }
    let pending = lane.tail.then(async (): Promise<WidgetSnapshotWriteResult> => {
      if (lane.blocked) { return 'FAILED' }
      let reply = await this.execute(request, lane)
      if (reply !== null && reply.status === 'WRITTEN') {
        let bySize = this.lastWritten.get(key)
        if (bySize === undefined) { bySize = new Map<number, number>(); this.lastWritten.set(key, bySize) }
        bySize.set(size, revision)
        return 'WRITTEN'
      }
      if (reply !== null && reply.status === 'STALE') {
        if (reply.storedRevision !== undefined) {
          let bySize = this.lastWritten.get(key)
          if (bySize === undefined) { bySize = new Map<number, number>(); this.lastWritten.set(key, bySize) }
          bySize.set(size, reply.storedRevision)
        }
        return 'STALE'
      }
      return 'FAILED'
    })
    lane.tail = pending.then((): void => {}, (): void => {})
    try { return await pending } catch (_error) { return 'FAILED' }
    finally {
      let revisions = lane.pending.get(size) as number[]
      revisions.splice(revisions.indexOf(revision), 1)
      if (revisions.length === 0) { lane.pending.delete(size) }
      if (--lane.count === 0 && !lane.blocked) { lanes.delete(key) }
    }
  }
}
