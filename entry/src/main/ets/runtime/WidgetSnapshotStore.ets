import { taskpool, util } from '@kit.ArkTS'
import { LiveFrame } from '../widget/CardModel'
import {
  WidgetSnapshotEntry, SnapshotRequest, SnapshotReply, SnapshotOptions,
  validRoot, cachePath, createEntry, parseEntry, runWidgetSnapshotIoTask
} from './WidgetSnapshotIo'

export { WidgetSnapshotEntry } from './WidgetSnapshotIo'

export type WidgetSnapshotWriteResult = 'WRITTEN' | 'STALE' | 'INELIGIBLE' | 'INVALID' | 'FAILED'

interface SnapshotLane {
  tail: Promise<void>
  pending: Map<number, number[]>
  count: number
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

  constructor(el1CacheRoot: string) {
    if (!validRoot(el1CacheRoot)) { throw new Error('cache-root') }
    this.root = el1CacheRoot.replace(/\/+/g, '/').replace(/\/$/, '') || '/'
  }

  private async execute(request: SnapshotRequest): Promise<SnapshotReply | null> {
    try {
      let completed: () => void = (): void => {}
      let terminal = new Promise<void>((resolve: () => void): void => { completed = resolve })
      let options: SnapshotOptions = { format: 1 }
      let task = new taskpool.Task(snapshotTask, this.root, options, request)
      task.setTransferList([])
      task.onExecutionSucceeded((): void => { completed() })
      task.onExecutionFailed((): void => { completed() })
      let execution = taskpool.execute(task, taskpool.Priority.MEDIUM)
      let reply: SnapshotReply | null = null
      try { reply = await execution as SnapshotReply } catch (_error) {}
      await terminal
      if (reply === null || !record(reply, ['operationId', 'kind', 'status', 'entryJson']) ||
          reply.operationId !== request.operationId || reply.kind !== request.kind) { return null }
      if (request.kind === 'write') {
        return reply.entryJson === undefined && ['WRITTEN', 'STALE', 'FAILED'].indexOf(reply.status) >= 0 ? reply : null
      }
      if (reply.status === 'READY') { parseEntry(reply.entryJson as string, request.appId, request.dimension); return reply }
      return reply.entryJson === undefined && ['MISSING', 'CORRUPT', 'FAILED'].indexOf(reply.status) >= 0 ? reply : null
    } catch (_error) { return null }
  }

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
    try {
      operationId = util.generateRandomUUID()
      entry = createEntry(appId, frame)
      size = entry.dimension
      revision = entry.sourceVersion.revision
      json = JSON.stringify(entry)
      parseEntry(json, appId, size)
      key = this.root + '\u0000' + appId
      let existing = lanes.get(key)
      lane = existing === undefined ? { tail: Promise.resolve(), pending: new Map<number, number[]>(), count: 0 } : existing
      let revisions = lane.pending.get(size) || []
      if (revisions.some((value: number): boolean => value > revision)) { return 'STALE' }
      revisions.push(revision)
      lane.pending.set(size, revisions)
      lane.count++
      lanes.set(key, lane)
    } catch (_error) { return 'INVALID' }
    let request: SnapshotRequest = { operationId: operationId, kind: 'write', appId: appId, dimension: size, entryJson: json }
    let pending = lane.tail.then(async (): Promise<WidgetSnapshotWriteResult> => {
      let reply = await this.execute(request)
      return reply !== null && (reply.status === 'WRITTEN' || reply.status === 'STALE') ? reply.status : 'FAILED'
    })
    lane.tail = pending.then((): void => {}, (): void => {})
    try { return await pending } catch (_error) { return 'FAILED' }
    finally {
      let revisions = lane.pending.get(size) as number[]
      revisions.splice(revisions.indexOf(revision), 1)
      if (revisions.length === 0) { lane.pending.delete(size) }
      if (--lane.count === 0) { lanes.delete(key) }
    }
  }
}
