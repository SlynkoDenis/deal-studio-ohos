import type { AppActorCallbacks, AppActorCheckpoint } from './AppActor'
import type { ProjectStateRecoveryOwner } from '../vera/ProjectStateMigration'
import type { AcquireOptions, ActorHandle, AppSubscriber, DrawRequest, InputEvent,
  ProgramRef, SurfaceFrameEvent, TickEvent } from './shared/Messages'
import type { RuntimeValue } from '../vera/VeraInterpreter'
import type { VeraUiNode } from '../vera/VeraUi'
import type { GfxOp } from '../vera/VeraGfx'
import type { WorldSpec } from '../vera/VeraScene'
import type { StateSnapshot } from './shared/StatePort'
import type { WidgetEventChain, WidgetTurnActor } from './HostWidgetEvents'
import type { HostPublicationFence } from './HostPublication'

export interface HostActor extends WidgetTurnActor {
  initialize(program: ProgramRef, options: AcquireOptions, refresh?: boolean, validate?: () => void): void | Promise<void>
  promote(options: AcquireOptions): void | Promise<void>
  reconcileState(): void | Promise<void>
  resume(refresh?: boolean): boolean | void | Promise<boolean | void>
  snapshot(): string | Promise<string>
  committedState?(): StateSnapshot | null
  notifyStateSnapshot(): void | Promise<void>
  runWidgetRefresh(): boolean | void | Promise<boolean | void>
  saveNow(): boolean | Promise<boolean>
  dispatch(action: string, payload: RuntimeValue, persist?: boolean, kind?: string,
    skipIfSame?: boolean): void | Promise<void>
  frameHandlers(actions: string[], elapsed: number): void | Promise<void>
  move(action: string, payload: RuntimeValue): void | Promise<void>
  view(): VeraUiNode | null | Promise<VeraUiNode | null>
  draw(entry: string): GfxOp[] | Promise<GfxOp[]>
  buildScene(entry: string): WorldSpec | Promise<WorldSpec>
  checkpointBackground?(now: number): AppActorCheckpoint | Promise<AppActorCheckpoint>
  surfaceSave(now: number, editsPending: boolean): string | Promise<string>
  worldSave(now: number, editsPending: boolean, stopping: boolean): string | Promise<string>
  viewDue(now: number): boolean
  worldDirty(): boolean
  beginSurfaceLoop(now: number): void
  clearEffects(): void
  cancel(): void
  quiesce?(): void | Promise<void>
  closureConfirmed?(): boolean
  dispose(): void | Promise<void>
}

export type HostActorFactory = (callbacks: AppActorCallbacks, traceOwner: Object) => HostActor

export class PendingEffect {
  handler: string = ''
  leaseId: string = ''
  admitted: boolean = false
}

export class HostLease {
  handle: ActorHandle
  record: ActorRecord | null
  state: string = 'PENDING'
  pending: number = 0
  editsPending: boolean = false
  releasePromise: Promise<void> | null = null
  widget: WidgetEventChain | null = null
  ui: boolean = false

  constructor(handle: ActorHandle, record: ActorRecord) {
    this.handle = handle
    this.record = record
  }
}

export class MailboxEntry {
  kind: string
  lease: HostLease
  handle: ActorHandle
  event: boolean = false
  critical: boolean = false
  coalescing: boolean = false
  key: string = ''
  segment: number = 0
  admissions: number = 0
  inputSeq: number | undefined = undefined
  input: InputEvent | null = null
  tick: TickEvent | null = null
  surface: SurfaceFrameEvent | null = null
  draws: DrawRequest[] = []
  effectId: number = 0
  afterRevision: number = 0
  text: string = ''
  program: ProgramRef | null = null
  options: AcquireOptions | null = null
  saveState: boolean = false
  reopen: boolean = false
  appRefresh: boolean = false
  checkpointOwner: HostPublicationFence | null = null
  resolveHandle: ((handle: ActorHandle) => void) | null = null
  resolveSnapshot: ((encoded: string) => void) | null = null
  resolveVoid: (() => void) | null = null
  reject: ((error: Error) => void) | null = null

  constructor(kind: string, lease: HostLease) {
    this.kind = kind
    this.lease = lease
    this.handle = lease.handle
  }
}

export class ActorRecord {
  appId: string
  program: ProgramRef
  options: AcquireOptions
  actor: HostActor | null = null
  retiring: HostActor | null = null
  frames: Promise<void>[] = []
  checkpoints: number = 0
  closing: boolean = false
  starting: boolean = false
  subscriber: AppSubscriber | null
  leases: Map<string, HostLease> = new Map<string, HostLease>()
  mailbox: MailboxEntry[] = []
  current: MailboxEntry | null = null
  effects: Map<number, PendingEffect> = new Map<number, PendingEffect>()
  vmGeneration: number = 1
  inputSeq: number = 0
  appliedSeq: number = 0
  frameSeq: number = 0
  snapshotSeq: number = 0
  effectSeq: number = 0
  segment: number = 0
  eventSlots: number = 0
  noncriticalSlots: number = 0
  blockedCritical: boolean = false
  blockedNoncritical: boolean = false
  scheduled: boolean = false
  initialized: boolean = false
  transitioning: boolean = false
  destroyed: boolean = false
  destruction: Promise<void> | null = null
  idleTimer: number = -1
  idleSince: number = 0
  turnFailed: boolean = false
  reportedErrors: Set<string> = new Set<string>()
  readKind: string = ''
  firstFrameFailed: boolean = false
  requiringFirstFrame: boolean = false
  deliveries: (() => void)[] | null = null
  stateRevision: number = 0
  durable: boolean = false
  fenced: boolean = false
  recoveryOwner: ProjectStateRecoveryOwner | null = null
  settlementWaiters: (() => void)[] = []

  constructor(appId: string, program: ProgramRef, options: AcquireOptions, subscriber: AppSubscriber | null) {
    this.appId = appId
    this.program = program
    this.options = options
    this.subscriber = subscriber
  }
}
