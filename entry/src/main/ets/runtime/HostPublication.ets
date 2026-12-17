import type { AppActorTurnVersion } from './AppActor'
import type { AppSubscriber, DrawRequest, EffectRequest, FrameEnvelope, HostStateVersion,
  RevisionedEffectRequest, RevisionedFrameEnvelope, RuntimeMode, SceneDraw, StateSnapshotEnvelope } from './shared/Messages'
import type { VeraUiNode } from '../vera/VeraUi'
import type { GfxOp } from '../vera/VeraGfx'
import type { WorldSpec } from '../vera/VeraScene'
import { StageTrace } from './trace/StageTrace'
import type { StageTraceAttributes } from './trace/StageTrace'
import type { WidgetEventChain } from './HostWidgetEvents'
import type { ActorRecord, HostLease, MailboxEntry } from './HostRecords'
import { attempt, chain, safe } from './HostTurnResult'

interface SurfaceGfx {
  nodeId: number
  surfaceRevision: number
  ops: GfxOp[]
}

export interface HostPublicationFence {
  readonly incarnation: Object
  readonly appId: string
  readonly runtimeMode: RuntimeMode
  readonly vmGeneration: number
}

interface HostDeliveryOwner {
  fence: HostPublicationFence
  subscriber: AppSubscriber | null
  lease: HostLease | null
}

export interface HostPublicationPort {
  disposed: () => boolean
  now: () => number
  initializingUiLease: (record: ActorRecord, entry: MailboxEntry) => HostLease | null
  startupAlive: (record: ActorRecord, entry: MailboxEntry) => boolean
  widgetActive: (widget: WidgetEventChain, checkDeadline: boolean) => boolean
  report: (record: ActorRecord, kind: string, message: string) => void
}

export function publicationCounter(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0 && value < Number.MAX_SAFE_INTEGER
}

function publicationMode(mode: RuntimeMode): boolean {
  return mode === 'PREVIEW' || mode === 'LIVE_EPHEMERAL' || mode === 'LIVE_PERSISTENT'
}

function validateHostVersion(version: HostStateVersion): void {
  if (!publicationMode(version.runtimeMode) || !publicationCounter(version.vmGeneration) ||
      !publicationCounter(version.stateRevision) ||
      (version.runtimeMode !== 'LIVE_PERSISTENT' && version.stateRevision !== 0)) {
    throw new Error('Invalid host state version')
  }
}

function validatePublicationIdentity(appId: string, generation: number, version: HostStateVersion): void {
  validateHostVersion(version)
  if (typeof appId !== 'string' || appId.length === 0 || generation !== version.vmGeneration) {
    throw new Error('Invalid host publication identity')
  }
}

export function makeRevisionedFrame(frame: FrameEnvelope, version: HostStateVersion): RevisionedFrameEnvelope {
  validatePublicationIdentity(frame.appId, frame.vmGeneration, version)
  if (!publicationCounter(frame.frameSeq) || !publicationCounter(frame.appliedSeq)) {
    throw new Error('Invalid frame counters')
  }
  let result: RevisionedFrameEnvelope = {
    appId: frame.appId, vmGeneration: version.vmGeneration, runtimeMode: version.runtimeMode,
    stateRevision: version.stateRevision, frameSeq: frame.frameSeq, appliedSeq: frame.appliedSeq,
    reveal: frame.reveal, view: frame.view === null ? null : JSON.parse(JSON.stringify(frame.view)) as Object,
    gfx: JSON.parse(JSON.stringify(frame.gfx)) as Object[], timing: frame.timing.slice()
  }
  if (frame.scenes !== undefined) {
    result.scenes = frame.scenes.map((scene: SceneDraw): SceneDraw => {
      let copy: SceneDraw = { nodeId: scene.nodeId, spec: JSON.parse(JSON.stringify(scene.spec)) as WorldSpec }
      return copy
    })
  }
  return result
}

export function makeRevisionedEffect(effect: EffectRequest,
    version: HostStateVersion): RevisionedEffectRequest | null {
  validatePublicationIdentity(effect.appId, effect.vmGeneration, version)
  if (!publicationCounter(effect.effectId)) { throw new Error('Invalid effect counter') }
  if (version.runtimeMode === 'PREVIEW') { return null }
  let result: RevisionedEffectRequest = {
    appId: effect.appId, vmGeneration: version.vmGeneration, runtimeMode: version.runtimeMode,
    stateRevision: version.stateRevision, effectId: effect.effectId, kind: effect.kind,
    rawTarget: effect.rawTarget, params: effect.params.slice(), resultHandler: effect.resultHandler,
    mode: effect.mode
  }
  return result
}

export function makeStateSnapshot(appId: string, encoded: string,
    version: HostStateVersion): StateSnapshotEnvelope | null {
  validatePublicationIdentity(appId, version.vmGeneration, version)
  if (typeof encoded !== 'string' || encoded.length === 0) { throw new Error('Invalid snapshot encoding') }
  if (version.runtimeMode === 'PREVIEW') { return null }
  let result: StateSnapshotEnvelope = { appId: appId, encoded: encoded, runtimeMode: version.runtimeMode,
    vmGeneration: version.vmGeneration, stateRevision: version.stateRevision }
  return result
}

export function sameHostPublication(captured: HostPublicationFence, current: HostPublicationFence): boolean {
  return typeof captured.incarnation === 'object' && captured.incarnation !== null &&
    captured.incarnation === current.incarnation && typeof captured.appId === 'string' &&
    captured.appId.length > 0 && captured.appId === current.appId &&
    publicationMode(captured.runtimeMode) && captured.runtimeMode === current.runtimeMode &&
    publicationCounter(captured.vmGeneration) && captured.vmGeneration === current.vmGeneration
}

export class HostPublication {
  private readonly port: HostPublicationPort

  constructor(port: HostPublicationPort) { this.port = port }

  hostVersion(record: ActorRecord, version?: AppActorTurnVersion): HostStateVersion {
    let result: HostStateVersion = version === undefined ?
      { runtimeMode: record.options.mode, vmGeneration: record.vmGeneration, stateRevision: record.stateRevision } :
      { runtimeMode: version.mode, vmGeneration: version.vmGeneration, stateRevision: version.stateRevision }
    validateHostVersion(result)
    return result
  }

  publicationFence(record: ActorRecord): HostPublicationFence {
    let fence: HostPublicationFence = { incarnation: record.actor!, appId: record.appId, runtimeMode: record.options.mode,
      vmGeneration: record.vmGeneration }
    return fence
  }

  private read<T>(record: ActorRecord, kind: string, run: () => T | Promise<T>): T | Promise<T> {
    let previous = record.readKind
    record.readKind = kind
    return attempt<T>(() => chain(run(), (value: T): T => {
      record.readKind = previous
      return value
    }), (error: Error): T => {
      record.readKind = previous
      throw error
    })
  }

  render(record: ActorRecord, reveal: boolean,
      version: HostStateVersion = this.hostVersion(record)): void | Promise<void> {
    if (this.port.disposed() || record.destroyed) { return }
    if (record.current !== null && record.current!.lease.widget !== null &&
        !this.port.startupAlive(record, record.current!)) { return }
    let turnKind = record.current?.kind
    let owner = this.deliveryOwner(record)
    if (owner.subscriber === null && record.initialized && !record.requiringFirstFrame &&
        (turnKind === 'APP_REFRESH' || turnKind === 'WIDGET_ACTION' || turnKind === 'WIDGET_EFFECT' || turnKind === 'WIDGET_SETTLE')) {
      if (this.ownsDelivery(record, owner, true)) { record.frameSeq++ }
      return
    }
    let started = this.port.now()
    let actor = record.actor!
    let current = (): boolean => {
      let entry = record.current
      if (owner.subscriber === null && entry !== null && owner.lease === entry.lease) {
        let ui = this.port.initializingUiLease(record, entry)
        if (ui !== null) {
          owner.subscriber = record.subscriber
          owner.lease = ui
        }
      }
      return this.ownsDelivery(record, owner, true)
    }
    return attempt<void>(() => chain(this.read(record, 'view', () => actor.view()), (view: VeraUiNode | null) => {
      if (!current()) { return }
      if (view === null && record.requiringFirstFrame) {
        this.failFirstFrame(record)
        return
      }
      if (owner.subscriber === null) { record.frameSeq++; return }
      return this.deliverFrame(record, view, [], reveal, [0, 0, this.port.now() - started], version, owner)
    }), (error: Error): void => {
      if (!current()) { return }
      this.failFirstFrame(record)
      let kind = record.current?.kind
      if (kind !== 'WIDGET_ACTION' && kind !== 'WIDGET_EFFECT') { this.port.report(record, 'view', error.message) }
    })
  }

  private failFirstFrame(record: ActorRecord): void {
    if (!record.requiringFirstFrame) { return }
    record.firstFrameFailed = true
    if (record.current !== null &&
        (record.current!.kind === 'INITIALIZE' || record.current!.kind === 'REPLACE')) {
      record.actor!.cancel()
    }
  }

  surfaceRender(record: ActorRecord, draws: DrawRequest[], withView: boolean,
      handlersMs: number): void | Promise<void> {
    if (this.port.disposed() || record.destroyed) { return }
    let gfx: Object[] = []
    let actor = record.actor!
    let owner = this.deliveryOwner(record)
    let version = this.hostVersion(record)
    let started = this.port.now()
    let current: DrawRequest | null = null
    let drawNext = (index: number): void | Promise<void> => {
      for (let i = index; i < draws.length; i++) {
        if (this.port.disposed() || record.destroyed || record.actor !== actor) { return }
        let draw = draws[i]
        current = draw
        let ops = this.read(record, 'draw', () => actor.draw(draw.entry))
        let append = (value: GfxOp[]): void => {
          let item: SurfaceGfx = { nodeId: draw.nodeId, surfaceRevision: draw.surfaceRevision, ops: value }
          gfx.push(item)
          let trace: StageTraceAttributes = { nodeId: draw.nodeId, result: 'OK' }
          StageTrace.emit(record, 'DRAW', trace)
        }
        if (ops instanceof Promise) { return chain(ops, (value: GfxOp[]) => {
          append(value)
          return drawNext(i + 1)
        }) }
        append(ops)
      }
    }
    let failed = false
    return chain(attempt<void>(() => drawNext(0), (error: Error): void => {
      failed = true
      if (!this.ownsDelivery(record, owner)) { return }
      if (current !== null) {
        let trace: StageTraceAttributes = { nodeId: current.nodeId, result: 'ERROR' }
        StageTrace.emit(record, 'DRAW', trace)
      }
      actor.clearEffects()
      this.port.report(record, 'draw', error.message)
    }), () => {
      if (failed || !this.ownsDelivery(record, owner)) { return }
      let drawMs = this.port.now() - started
      started = this.port.now()
      let view = withView ? attempt<VeraUiNode | null>(() => this.read(record, 'view', () => actor.view()), (error: Error): null => {
        if (this.ownsDelivery(record, owner)) { this.port.report(record, 'view', error.message) }
        return null
      }) : null
      return chain(view, (node: VeraUiNode | null) => {
        if (!this.ownsDelivery(record, owner) || withView && node === null && gfx.length === 0) { return }
        return this.deliverFrame(record, node, gfx, false, [handlersMs, drawMs, this.port.now() - started], version, owner)
      })
    })
  }

  private deliverFrame(record: ActorRecord, view: Object | null, gfx: Object[], reveal: boolean,
      timing: number[], version: HostStateVersion = this.hostVersion(record),
      owner: HostDeliveryOwner = this.deliveryOwner(record)): void | Promise<void> {
    if (!this.ownsDelivery(record, owner)) { return }
    let fence = owner.fence
    let subscriber = owner.subscriber!
    let appliedSeq = record.appliedSeq
    let actor = record.actor!
    let scenes: SceneDraw[] = []
    let nodes: VeraUiNode[] = view === null ? [] : [view as VeraUiNode]
    let nextId = 1
    let buildNext = (): void | Promise<void> => {
      while (nodes.length > 0) {
        if (this.port.disposed() || record.destroyed || record.actor !== actor || !this.ownsDelivery(record, owner, false, false)) { return }
        let node = nodes.pop()!
        node.id = nextId++
        for (let index = node.children.length - 1; index >= 0; index--) { nodes.push(node.children[index]) }
        if (node.kind === 'world') {
          if (!this.ownsDelivery(record, owner)) { return }
          let spec = this.read(record, 'world', () => actor.buildScene(node.label))
          let nodeId = node.id
          if (spec instanceof Promise) {
            return chain(spec, (value: WorldSpec) => {
              if (!this.ownsDelivery(record, owner)) { return }
              let scene: SceneDraw = { nodeId: nodeId, spec: value }
              scenes.push(scene)
              return buildNext()
            })
          }
          let scene: SceneDraw = { nodeId: nodeId, spec: spec }
          scenes.push(scene)
        }
      }
    }
    return attempt<void>(() => chain(buildNext(), () => {
      if (this.port.disposed() || record.destroyed || record.actor !== actor) { return }
      if (!this.ownsDelivery(record, owner)) { return }
      let envelope: FrameEnvelope = { appId: fence.appId, vmGeneration: version.vmGeneration,
        frameSeq: ++record.frameSeq, appliedSeq: appliedSeq, reveal: reveal,
        view: view, gfx: gfx, timing: timing, scenes: view === null ? undefined : scenes }
      let frame = makeRevisionedFrame(envelope, version)
      StageTrace.frame(record, view, reveal)
      this.deliver(record, () => subscriber.onViewFrame(frame), owner)
    }), (error: Error): void => {
      if (!this.ownsDelivery(record, owner)) { return }
      actor.clearEffects()
      this.failFirstFrame(record)
      this.port.report(record, 'WORLD', 'World error: ' + error.message)
    })
  }

  deliveryOwner(record: ActorRecord): HostDeliveryOwner {
    let current = record.current
    let lease = current === null ? null : this.port.initializingUiLease(record, current) ?? current.lease
    let owner: HostDeliveryOwner = { fence: this.publicationFence(record), subscriber: record.subscriber, lease: lease }
    return owner
  }

  ownsDelivery(record: ActorRecord, owner: HostDeliveryOwner, headless: boolean = false,
      checkDeadline: boolean = true): boolean {
    return !this.port.disposed() && !record.destroyed && !record.fenced && (headless || owner.subscriber !== null) &&
      record.subscriber === owner.subscriber && sameHostPublication(owner.fence, this.publicationFence(record)) &&
      (owner.lease === null || owner.lease!.record === record && owner.lease!.state !== 'RELEASED' &&
        (owner.lease!.widget === null || this.port.widgetActive(owner.lease!.widget!, checkDeadline)))
  }

  deliver(record: ActorRecord, callback: () => void,
      owner: HostDeliveryOwner = this.deliveryOwner(record)): void {
    let delivery = (): void => {
      if (this.ownsDelivery(record, owner)) { safe(callback) }
    }
    if (record.deliveries !== null) { record.deliveries!.push(delivery) }
    else { delivery() }
  }
}
