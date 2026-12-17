import { fileIo as fs } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { LiveFrame, CardNode, WidgetSourceVersion, WidgetActionDescriptor, cardFrameBytes, CARD_DELIVERY_RESERVE_BYTES } from '../widget/CardModel'

export interface WidgetSnapshotEntry {
  format: number
  appId: string
  versionId: string
  dimension: number
  sourceVersion: WidgetSourceVersion
  at: number
  frame: LiveFrame
}

export interface SnapshotRequest {
  operationId: string
  kind: 'read' | 'write'
  appId: string
  dimension: number
  entryJson?: string
  checkStored?: boolean
}

export interface SnapshotReply {
  operationId: string
  kind: 'read' | 'write'
  status: 'READY' | 'MISSING' | 'CORRUPT' | 'FAILED' | 'WRITTEN' | 'STALE'
  entryJson?: string
  storedRevision?: number
}

export interface SnapshotOptions {
  format: number
}

export interface SnapshotCleanupRequest {
  operationId: string
  kind: 'list' | 'delete'
  names?: string[]
}

export interface SnapshotCleanupReply {
  operationId: string
  kind: 'list' | 'delete'
  status: 'LISTED' | 'DELETED' | 'FAILED'
  names?: string[]
}

export const SNAPSHOT_CLEANUP_BATCH: number = 128

export const SNAPSHOT_MAX_BYTES: number = 24576
const FRAME_MAX_BYTES: number = 8000

function record(value: Object, keys: string[]): boolean {
  return value !== null && typeof value === 'object' && !Array.isArray(value) &&
    !(value instanceof Date) && !(value instanceof Map) && !(value instanceof Set) &&
    !(value instanceof ArrayBuffer) && !ArrayBuffer.isView(value) &&
    Object.keys(value).every((key: string): boolean => keys.indexOf(key) >= 0)
}

function text(value: string): boolean {
  return typeof value === 'string' && value.indexOf('\u0000') < 0
}

function counter(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0
}

function identity(value: string): boolean {
  return typeof value === 'string' && value.length <= 512 && value.split('/').length === 2 &&
    value.split('/').every((part: string): boolean => part.length > 0 && part !== '.' && part !== '..' &&
      !/[\\\u0000-\u001f]/.test(part))
}

export function validRoot(root: string): boolean {
  return text(root) && root.startsWith('/') && !/[\u0000-\u001f]/.test(root) &&
    !root.split('/').some((part: string): boolean => part === '.' || part === '..')
}

function dimension(value: number): boolean { return value === 2 || value === 3 || value === 4 }

function source(value: WidgetSourceVersion, versionId: string): boolean {
  return record(value, ['vmGeneration', 'revision', 'versionId', 'stamp', 'stateDigest']) &&
    counter(value.vmGeneration) && counter(value.revision) && value.versionId === versionId &&
    text(value.stamp) && typeof value.stateDigest === 'string' &&
    (/^sha256:[0-9a-f]{64}$/.test(value.stateDigest) || (value.stateDigest === '' && value.revision === 0))
}

function sameSource(a: WidgetSourceVersion, b: WidgetSourceVersion): boolean {
  return a.vmGeneration === b.vmGeneration && a.revision === b.revision && a.versionId === b.versionId &&
    a.stamp === b.stamp && a.stateDigest === b.stateDigest
}

function action(value: WidgetActionDescriptor): boolean {
  if (!record(value, ['kind', 'handler', 'value', 'width', 'height'])) { return false }
  if (value.kind === 'TOUCH_ACTION') { return record(value, ['kind']) }
  if (!text(value.handler) || value.handler.length === 0) { return false }
  if (value.kind === 'fixed') {
    return record(value, ['kind', 'handler', 'value']) && typeof value.value === 'number' && Number.isFinite(value.value)
  }
  if (value.kind === 'switch') { return record(value, ['kind', 'handler']) }
  return value.kind === 'surface' && record(value, ['kind', 'handler', 'width', 'height']) &&
    typeof value.width === 'number' && Number.isFinite(value.width) && value.width > 0 &&
    typeof value.height === 'number' && Number.isFinite(value.height) && value.height > 0
}

function nodes(list: CardNode[], depth: number, budget: number[]): boolean {
  if (!Array.isArray(list) || depth > 4 || list.length > 40) { return false }
  for (let node of list) {
    if (++budget[0] > 40 || !record(node, ['key', 'kind', 'text', 'commands', 'style', 'trigger', 'ops', 'w', 'h',
      'pointer', 'action', 'value', 'enabled', 'color', 'fill', 'size', 'slot', 'pic', 'weight', 'family', 'spacing',
      'align', 'gap', 'pad', 'panel', 'radius', 'val', 'max', 'sub', 'ink', 'links', 'px', 'py', 'parts', 'cover', 'children'])) { return false }
    if (['text', 'numbertext', 'timer', 'button', 'iconbutton', 'icon', 'badge', 'toggle', 'checkbox', 'progress',
      'ring', 'divider', 'spacer', 'column', 'row', 'layers', 'motion', 'surface', 'drift', 'path', 'apptheme'].indexOf(node.kind) < 0 ||
        (node.kind === 'apptheme' && depth !== 1)) { return false }
    let values = node as Object as Record<string, Object>
    for (let key of ['key', 'text', 'commands', 'style', 'ops', 'pointer', 'action', 'color', 'fill']) {
      if (!text(values[key] as string)) { return false }
    }
    if (node.text.length > 256 || typeof node.enabled !== 'boolean') { return false }
    for (let key of ['trigger', 'w', 'h', 'value', 'size', 'slot', 'pic']) {
      if (typeof values[key] !== 'number' || !Number.isFinite(values[key] as number)) { return false }
    }
    for (let key of ['weight', 'spacing', 'gap', 'pad', 'radius', 'val', 'max', 'px', 'py']) {
      if (values[key] !== undefined && (typeof values[key] !== 'number' || !Number.isFinite(values[key] as number))) { return false }
    }
    for (let key of ['family', 'align', 'panel', 'sub', 'ink']) {
      if (values[key] !== undefined && !text(values[key] as string)) { return false }
    }
    for (let key of ['parts', 'cover']) {
      if (values[key] !== undefined && typeof values[key] !== 'boolean') { return false }
    }
    if (node.links !== undefined && (!Array.isArray(node.links) || node.links.length > 40 ||
        !node.links.every((value: number): boolean => counter(value)))) { return false }
    if (!Array.isArray(node.children) || (node.children.length > 0 && !nodes(node.children, depth + 1, budget))) { return false }
  }
  return true
}

function frameValid(frame: LiveFrame, appId: string, size: number): boolean {
  if (!record(frame, ['formId', 'projectId', 'title', 'icon', 'versionId', 'sourceVersion', 'actions', 'token', 'seq',
    'status', 'live', 'background', 'dimension', 'preset', 'primary', 'nodes', 'veil']) ||
      frame.projectId !== appId.split('/')[0] || frame.versionId !== appId.split('/')[1] ||
      frame.dimension !== size || frame.live !== true || !source(frame.sourceVersion as WidgetSourceVersion, frame.versionId) ||
      !Array.isArray(frame.actions) || frame.actions.length > 80 || !frame.actions.every(action) ||
      typeof frame.veil !== 'number' || !Number.isFinite(frame.veil) || frame.veil < 0 || frame.veil > 1) { return false }
  let values = frame as Object as Record<string, Object>
  for (let key of ['formId', 'title', 'icon', 'token', 'seq', 'status', 'background', 'preset', 'primary']) {
    if (!text(values[key] as string)) { return false }
  }
  return nodes(frame.nodes, 1, [0]) && cardFrameBytes(frame) + CARD_DELIVERY_RESERVE_BYTES <= FRAME_MAX_BYTES
}

function encode(value: string): Uint8Array { return new util.TextEncoder().encodeInto(value) }

export function snapshotJsonBytes(json: string): number { return encode(json).byteLength }

function entryValid(entry: WidgetSnapshotEntry, appId: string, size: number): boolean {
  return record(entry, ['format', 'appId', 'versionId', 'dimension', 'sourceVersion', 'at', 'frame']) &&
    entry.format === 1 && entry.appId === appId && entry.dimension === size &&
    entry.versionId === appId.split('/')[1] && counter(entry.at) && source(entry.sourceVersion, entry.versionId) &&
    frameValid(entry.frame, appId, size) && sameSource(entry.sourceVersion, entry.frame.sourceVersion as WidgetSourceVersion)
}

export function parseEntry(json: string, appId: string, size: number): WidgetSnapshotEntry {
  if (typeof json !== 'string' || encode(json).byteLength > SNAPSHOT_MAX_BYTES) { throw new Error('cache-size') }
  let entry = JSON.parse(json) as WidgetSnapshotEntry
  if (!entryValid(entry, appId, size)) { throw new Error('cache-entry') }
  return entry
}

export function createEntry(appId: string, frame: LiveFrame): WidgetSnapshotEntry {
  if (!identity(appId) || !frameValid(frame, appId, frame.dimension) || !dimension(frame.dimension)) { throw new Error('cache-entry') }
  return { format: 1, appId: appId, versionId: frame.versionId, dimension: frame.dimension,
    sourceVersion: frame.sourceVersion as WidgetSourceVersion, at: Date.now(), frame: frame }
}

export function cachePath(root: string, appId: string, size: number): string {
  if (!validRoot(root) || !identity(appId) || !dimension(size)) { throw new Error('cache-identity') }
  return root.replace(/\/$/, '') + '/' + encodeURIComponent(appId) + '.' + size.toString() + '.widget.json'
}

function readEntry(root: string, request: SnapshotRequest): SnapshotReply {
  let reply: SnapshotReply = { operationId: request.operationId, kind: request.kind, status: 'FAILED' }
  let file: fs.File | null = null
  try {
    let path = cachePath(root, request.appId, request.dimension)
    try { file = fs.openSync(path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW) }
    catch (error) {
      if ((error as Record<string, Object>)['code'] === 13900002) { reply.status = 'MISSING' }
      return reply
    }
    let stat = fs.statSync(file.fd)
    if (!stat.isFile() || !counter(stat.size) || stat.size > SNAPSHOT_MAX_BYTES) { reply.status = 'CORRUPT'; return reply }
    let bytes = new Uint8Array(stat.size)
    let offset = 0
    while (offset < bytes.byteLength) {
      let chunk = new ArrayBuffer(bytes.byteLength - offset)
      let count = fs.readSync(file.fd, chunk, { offset: offset, length: chunk.byteLength })
      if (!Number.isInteger(count) || count <= 0 || count > chunk.byteLength) { reply.status = 'CORRUPT'; return reply }
      bytes.set(new Uint8Array(chunk, 0, count), offset)
      offset += count
    }
    if (fs.statSync(file.fd).size !== stat.size) { reply.status = 'CORRUPT'; return reply }
    try {
      let decoder = util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true })
      let json = decoder.decodeToString(bytes, { stream: false })
      let encoded = encode(json)
      if (encoded.byteLength !== bytes.byteLength || !encoded.every((value: number, index: number): boolean => value === bytes[index])) {
        throw new Error('cache-utf8')
      }
      parseEntry(json, request.appId, request.dimension)
      reply.entryJson = json
      reply.status = 'READY'
    } catch (_error) { reply.status = 'CORRUPT' }
  } catch (_error) { reply.status = 'FAILED' }
  finally { if (file !== null) { try { fs.closeSync(file) } catch (_error) { reply.status = 'FAILED'; reply.entryJson = undefined } } }
  return reply
}

function writeEntry(root: string, request: SnapshotRequest): SnapshotReply {
  let reply: SnapshotReply = { operationId: request.operationId, kind: request.kind, status: 'FAILED' }
  let fd: number | null = null
  let temp = ''
  let owned = false
  try {
    let path = cachePath(root, request.appId, request.dimension)
    let incoming = parseEntry(request.entryJson as string, request.appId, request.dimension)
    if (request.checkStored === true) {
      let stored = readEntry(root, request)
      if (stored.status === 'FAILED') { return reply }
      if (stored.status === 'READY') {
        let storedRevision = parseEntry(stored.entryJson as string, request.appId, request.dimension).sourceVersion.revision
        if (storedRevision > incoming.sourceVersion.revision) {
          reply.status = 'STALE'
          reply.storedRevision = storedRevision
          return reply
        }
      }
    }
    let bytes = encode(request.entryJson as string)
    temp = path + '.' + util.generateRandomUUID() + '.tmp'
    fd = fs.openSync(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW).fd
    owned = true
    let offset = 0
    while (offset < bytes.byteLength) {
      let chunk = bytes.slice(offset)
      let count = fs.writeSync(fd, chunk.buffer as ArrayBuffer, { offset: offset, length: chunk.byteLength })
      if (!Number.isInteger(count) || count <= 0 || count > chunk.byteLength) { throw new Error('cache-write-count') }
      offset += count
    }
    fs.closeSync(fd)
    fd = null
    fs.renameSync(temp, path)
    owned = false
    reply.status = 'WRITTEN'
  } catch (_error) { reply.status = 'FAILED' }
  finally {
    if (fd !== null) { try { fs.closeSync(fd) } catch (_error) {} }
    if (owned) { try { fs.unlinkSync(temp) } catch (_error) {} }
  }
  return reply
}

export function runWidgetSnapshotIoTask(root: string, options: SnapshotOptions, request: SnapshotRequest): SnapshotReply {
  if (options.format !== 1) { return { operationId: request.operationId, kind: request.kind, status: 'FAILED' } }
  return request.kind === 'write' ? writeEntry(root, request) : readEntry(root, request)
}

function snapshotBase(root: string): string {
  return root.replace(/\/+$/, '') || '/'
}

function snapshotPath(root: string, name: string) : string {
  let base = snapshotBase(root)
  return base === '/' ? '/' + name : base + '/' + name
}

export function snapshotAppId(name: string): string | null {
  if (typeof name !== 'string' || /[/\\\u0000-\u001f]/.test(name)) { return null }
  let match = /^(.+)\.([234])\.widget\.json(?:\..+\.tmp)?$/.exec(name)
  if (match === null) { return null }
  try {
    let appId = decodeURIComponent(match[1])
    return identity(appId) && encodeURIComponent(appId) === match[1] ? appId : null
  } catch (_error) { return null }
}

export function runWidgetSnapshotCleanupTask(root: string, options: SnapshotOptions,
  request: SnapshotCleanupRequest): SnapshotCleanupReply {
  let reply: SnapshotCleanupReply = { operationId: request.operationId, kind: request.kind, status: 'FAILED' }
  if (!validRoot(root) || options.format !== 1) { return reply }
  try {
    if (request.kind === 'list') {
      reply.names = fs.listFileSync(snapshotBase(root)).filter((name: string): boolean => snapshotAppId(name) !== null)
      reply.status = 'LISTED'
    } else if (request.kind === 'delete' && Array.isArray(request.names) && request.names.length <= SNAPSHOT_CLEANUP_BATCH &&
        request.names.every((name: string): boolean => snapshotAppId(name) !== null)) {
      reply.status = 'DELETED'
      for (let name of request.names) {
        try { fs.unlinkSync(snapshotPath(root, name)) }
        catch (error) { if ((error as Record<string, Object>)['code'] !== 13900002) { reply.status = 'FAILED' } }
      }
    }
  } catch (_error) { reply.status = 'FAILED'; reply.names = undefined }
  return reply
}
