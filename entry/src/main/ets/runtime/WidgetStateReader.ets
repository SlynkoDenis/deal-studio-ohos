import { taskpool } from '@kit.ArkTS'
import { StateIo, StateIoOptions, StateErrorCode, StateHeader, LoadResult, LoadKind } from './StateIo'

export interface WidgetStateHeader {
  readonly format: number
  readonly appId: string
  readonly schemaVersion: number
  readonly vmGeneration: number
  readonly revision: number
  readonly payloadLength: number
  readonly payloadHash: string
}

export interface WidgetLoadResult {
  readonly kind: LoadKind
  readonly format?: 'FORMAT2' | 'LEGACY'
  readonly source?: 'MAIN'
  readonly header?: WidgetStateHeader
  readonly stamp?: string
  readonly encodedState?: string
  readonly matchingStamp?: boolean
  readonly code?: StateErrorCode
  readonly stage?: string
  readonly recovered?: false
}

interface WidgetReadRequest {
  operationId: string
  kind: 'readCommitted'
  appId: string
  expectedStamp: string
}

interface WidgetReadReply {
  operationId: string
  kind: 'readCommitted'
  load: LoadResult
}

@Concurrent
function widgetStateReadTask(root: string, options: StateIoOptions, request: WidgetReadRequest): WidgetReadReply {
  let load: LoadResult
  try {
    let io = new StateIo(root, options)
    load = io.readCommittedReadOnly(request.appId, request.expectedStamp)
  } catch (_error) { load = { kind: 'UNAVAILABLE', code: 'STATE_READ_FAILED', stage: 'widget-read-worker' } }
  return { operationId: request.operationId, kind: request.kind, load: load }
}

function record(value: Object, keys: string[]): boolean {
  if (value === null || typeof value !== 'object' || Array.isArray(value) ||
      value instanceof Date || value instanceof Map || value instanceof Set ||
      value instanceof ArrayBuffer || ArrayBuffer.isView(value)) { return false }
  return Object.keys(value).every((key: string) => keys.indexOf(key) >= 0)
}

function counter(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0 && value < Number.MAX_SAFE_INTEGER
}

function stamp(value: string): boolean {
  return typeof value === 'string' && value.indexOf('\u0000') < 0
}

function identity(value: string): boolean {
  return typeof value === 'string' && value.split('/').length === 2 &&
    value.split('/').every((part: string) => part.length > 0 && part !== '.' && part !== '..' && !/[\u0000-\u001f\\]/.test(part))
}

function validHeader(header: StateHeader, appId: string): boolean {
  return record(header, ['format', 'appId', 'schemaVersion', 'vmGeneration', 'revision', 'payloadLength', 'payloadHash']) &&
    header.format === 2 && header.appId === appId && header.schemaVersion === 1 &&
    counter(header.vmGeneration) && counter(header.revision) && counter(header.payloadLength) &&
    typeof header.payloadHash === 'string' && /^sha256:[0-9a-f]{64}$/.test(header.payloadHash)
}

function validCode(code: StateErrorCode): boolean {
  return ['STATE_VALIDATION_FAILED', 'STATE_CORRUPTED', 'STATE_UNAVAILABLE', 'STATE_LOST',
    'STATE_READ_FAILED', 'STATE_HASH_FAILED', 'STATE_SERIALIZATION_FAILED', 'STATE_TASK_SUBMIT_FAILED'].indexOf(code) >= 0
}

function validLoad(value: LoadResult, appId: string, expectedStamp: string): boolean {
  if (!record(value, ['kind', 'format', 'source', 'header', 'stamp', 'encodedState', 'matchingStamp', 'code', 'stage', 'recovered'])) {
    return false
  }
  if (value.kind === 'READY') {
    return record(value, ['kind', 'format', 'source', 'header', 'stamp', 'encodedState', 'matchingStamp', 'recovered']) &&
      (value.format === 'FORMAT2' ? validHeader(value.header as StateHeader, appId) :
      value.format === 'LEGACY' && value.header === undefined) && value.source === 'MAIN' &&
      stamp(value.stamp as string) && value.matchingStamp === (value.stamp === expectedStamp) &&
      (value.matchingStamp ? typeof value.encodedState === 'string' : value.encodedState === undefined) &&
      value.recovered === false
  }
  return record(value, value.kind === 'ABSENT' ? ['kind'] : ['kind', 'code', 'stage']) &&
    ['ABSENT', 'LOST', 'UNAVAILABLE'].indexOf(value.kind) >= 0 &&
    (value.kind === 'ABSENT' || (validCode(value.code as StateErrorCode) && typeof value.stage === 'string' && value.stage.length > 0))
}

function unavailable(code: StateErrorCode, stage: string): WidgetLoadResult {
  return { kind: 'UNAVAILABLE', code: code, stage: stage }
}

function ownedLoad(value: LoadResult): WidgetLoadResult {
  if (value.kind === 'ABSENT') { return { kind: 'ABSENT' } }
  if (value.kind !== 'READY') { return { kind: value.kind, code: value.code, stage: value.stage } }
  let header: WidgetStateHeader | undefined = undefined
  if (value.header) {
    header = { format: value.header.format, appId: value.header.appId, schemaVersion: value.header.schemaVersion,
      vmGeneration: value.header.vmGeneration, revision: value.header.revision,
      payloadLength: value.header.payloadLength, payloadHash: value.header.payloadHash }
  }
  return { kind: 'READY', format: value.format, source: 'MAIN', header: header, stamp: value.stamp,
    encodedState: value.encodedState, matchingStamp: value.matchingStamp, recovered: false }
}

export class WidgetStateReader {
  private readonly root: string
  private sequence: number = 0

  constructor(root: string) { this.root = root }

  async readCommitted(appId: string, expectedStamp: string): Promise<WidgetLoadResult> {
    if (typeof this.root !== 'string' || !this.root.startsWith('/') || !stamp(this.root) ||
        this.root.split('/').some((part: string) => part === '.' || part === '..') ||
        !identity(appId) || !stamp(expectedStamp) || !counter(this.sequence + 1)) {
      return unavailable('STATE_VALIDATION_FAILED', 'widget-read-input')
    }
    let request: WidgetReadRequest = {
      operationId: '@widget-read:' + (++this.sequence), kind: 'readCommitted', appId: appId, expectedStamp: expectedStamp
    }
    let options: StateIoOptions = { directoryFsync: 'REQUIRED', lockTimeoutMs: 0, tmpOrphanAgeMs: 60000 }
    let execution: Promise<Object>
    try {
      let task = new taskpool.Task(widgetStateReadTask, this.root, options, request)
      task.setTransferList([])
      execution = taskpool.execute(task, taskpool.Priority.MEDIUM)
    } catch (_error) { return unavailable('STATE_TASK_SUBMIT_FAILED', 'widget-read-submit') }
    let reply: WidgetReadReply
    try { reply = await execution as WidgetReadReply }
    catch (_error) { return unavailable('STATE_READ_FAILED', 'widget-read-execute') }
    try {
      if (!record(reply, ['operationId', 'kind', 'load']) ||
          reply.operationId !== request.operationId || reply.kind !== request.kind) {
        return unavailable('STATE_READ_FAILED', 'widget-read-correlation')
      }
      if (!validLoad(reply.load, appId, expectedStamp)) { return unavailable('STATE_READ_FAILED', 'widget-read-result') }
      return ownedLoad(reply.load)
    } catch (_error) { return unavailable('STATE_READ_FAILED', 'widget-read-result') }
  }
}
