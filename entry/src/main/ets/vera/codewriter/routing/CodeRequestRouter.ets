import type { InferenceServer } from '../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../OperationCancellation'
import type { NeedsPlan } from '../../NeedsPlan'
import { CodeResponseMetadata } from '../CodeResponseMetadata'

/** Workflow execution policy. Concrete operations add only their own input data. */
export abstract class CodeRequest<R extends CodeResponse = CodeResponse> {
  /** Type-only request/response association, not serialized state. */
  protected responseType?: R
  scenario: string = ''
  attempt: number = 0
  maxOutputTokens: number
  thinking: boolean
  constructor(maxOutputTokens: number, thinking: boolean = false) {
    this.maxOutputTokens = maxOutputTokens
    this.thinking = thinking
  }
}

/** Operation output. Inference usage, templates and provider identities are not operation results. */
export class CodeResponse {
  text: string | null = null
  /** Workflow acceptance may need to distinguish a truncated candidate. Stages define this for their final output. */
  finishReason: string = ''
  metadata: CodeResponseMetadata = new CodeResponseMetadata()
}
/** Public operation data. Stages consume these requests and produce the paired responses. */

/** Section-specific input carried by CodeRequest.section, not a separate provider boundary. */
export class SectionWriterRequest {
  schema: string = 'vera-section-writer-v1'
  appPlan: NeedsPlan | null = null
  previous: string = ''
  prompt: string = ''
  needs: string[] = []
  inputs: string[] = []
  parts: string[] = []
  facts: string[] = []
  phone: string = ''
  /** What `previous` calls and may go on calling (SectionRules.calledTargets, the ones the phone still has). */
  kept: string[] = []
  /** What `previous` calls that the phone no longer has: the section takes those calls out. */
  gone: string[] = []
  whole: boolean = false
  ownsClock: boolean = false
  ownsList: boolean = false
  language: string = ''
  program: string = ''
}

export abstract class SectionRequest<R extends CodeResponse = CodeResponse> extends CodeRequest<R> {
  section: SectionWriterRequest = new SectionWriterRequest()
  missedNeeds: string[] = []
}

export abstract class WidgetRequest<R extends CodeResponse = CodeResponse> extends CodeRequest<R> {
  language: string = ''
  source: string = ''
  prompt: string = ''
  change: string = ''
}

/** Function-hole input carried by CodeRequest.functionHoles. No wire JSON or composition tokens. */
export class HoleTask {
  key: string
  /** Complete, instance-resolved header, including `function`, without braces. */
  signature: string
  purpose: string
  usesSdk: boolean
  constructor(key: string, signature: string, purpose: string, usesSdk: boolean) {
    this.key = key
    this.signature = signature
    this.purpose = purpose
    this.usesSdk = usesSdk
  }
}

export class HoleFeedback {
  hole: string
  message: string
  constructor(hole: string, message: string) {
    this.hole = hole
    this.message = message
  }
}

export class HoleRequest {
  requirement: string
  /** Only functions requested on this attempt; repairs exclude already-good functions. */
  holes: HoleTask[]
  sdkContext: string
  attempt: number
  /** Previous bodies and compiler diagnostics for the requested functions only. */
  previous: Map<string, string>
  errors: HoleFeedback[]
  constructor(requirement: string, holes: HoleTask[], sdkContext: string = '', attempt: number = 0,
      previous: Map<string, string> = new Map<string, string>(), errors: HoleFeedback[] = []) {
    this.requirement = requirement
    this.holes = holes
    this.sdkContext = sdkContext
    this.attempt = attempt
    this.previous = previous
    this.errors = errors
  }
}

/** Explicit per-call decoding controls. No backend selection or retry policy. */
export class ProgramSampling {
  grammar: string = ''
  temperature: number = 0.2
  /** Null leaves the configured executor's defaults unchanged; explicit values must be honored. */
  topP: number | null = null
  seed: number | null = null
}

/** Operation data needed to preserve the language/catalogue context of an edit during repair.
 * No prompt text, request execution controls or selected implementation. */
export class ProgramEditContext {
  language: string = ''
  guide: string = ''
  worldGuide: string = ''
  source: string = ''
  game: boolean = false
  world: boolean = false
  plain: boolean = false
}

// Section generation and repairs.
export class SectionInitialRequest extends SectionRequest<SectionInitialResponse> {}

/** Operation-specific result. */
export class SectionInitialResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
}

export class SectionEditRequest extends SectionRequest<SectionEditResponse> {
  previous: string = ''
  problem: string = ''
}

/** Operation-specific result. */
export class SectionEditResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
}

export class SectionRewriteRequest extends SectionRequest<SectionRewriteResponse> {
  previous: string = ''
  problem: string = ''
}

/** Operation-specific result. */
export class SectionRewriteResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
}

// Function-body generation and repairs.
export class FunctionBodiesRequest extends CodeRequest<FunctionBodiesResponse> { functionHoles: HoleRequest = new HoleRequest('', []) }

/** Operation-specific result. */
export class FunctionBodiesResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void

  /** null = unavailable; empty map = no usable bodies. Workflow validates before accepting. */
  holeBodies: Map<string, string> | null = null
}

export class FunctionBodiesRepairRequest extends CodeRequest<FunctionBodiesRepairResponse> { functionHoles: HoleRequest = new HoleRequest('', []) }

/** Operation-specific result. */
export class FunctionBodiesRepairResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void

  /** null = unavailable; empty map = no usable bodies. Workflow validates before accepting. */
  holeBodies: Map<string, string> | null = null
}

// Whole-program operations.
export class ProgramEditRequest extends CodeRequest<ProgramEditResponse> {
  language: string = ''
  guide: string = ''
  worldGuide: string = ''
  source: string = ''
  prompt: string = ''
  change: string = ''
  game: boolean = false
  world: boolean = false
  plain: boolean = false
  sampling: ProgramSampling = new ProgramSampling()
}

/** Operation-specific result. */
export class ProgramEditResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
  /** `edits-or-program` preserves historical replies; `program` is a replacement candidate. */
  format: string = 'edits-or-program'
  /** Candidate reconstruction diagnostics, when a stage applies model-relative edits. */
  applicationError: string = ''
  editsApplied: number = 0
}

export class ProgramRepairRequest extends CodeRequest<ProgramRepairResponse> {
  language: string = ''
  languageStyle: string = 'standard'
  editContext: ProgramEditContext | null = null
  guide: string = ''
  source: string = ''
  prompt: string = ''
  problem: string = ''
  sampling: ProgramSampling = new ProgramSampling()
}

/** Operation-specific result. */
export class ProgramRepairResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
  /** The prompt implementation requests edits; other implementations may return a replacement. */
  format: string = 'edits'
  /** Candidate reconstruction diagnostics, when a stage applies model-relative edits. */
  applicationError: string = ''
  editsApplied: number = 0
}

export class ProgramRewriteRequest extends CodeRequest<ProgramRewriteResponse> {
  language: string = ''
  source: string = ''
  prompt: string = ''
  change: string = ''
  phone: string = ''
}

/** Operation-specific result. */
export class ProgramRewriteResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
}

// Surface generation.
export class SurfaceRequest extends CodeRequest<SurfaceResponse> {
  language: string = ''
  guide: string = ''
  worldGuide: string = ''
  world: boolean = false
  travel: string = 'none'
  prompt: string = ''
  title: string = ''
  design: string = ''
}

/** Operation-specific result. */
export class SurfaceResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
}

// Widget operations.
export class WidgetInitialRequest extends WidgetRequest<WidgetInitialResponse> {}

/** Operation-specific result. */
export class WidgetInitialResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
}

export class WidgetRepairRequest extends WidgetRequest<WidgetRepairResponse> {
  previous: string = ''
  problem: string = ''
}

/** Operation-specific result. */
export class WidgetRepairResponse extends CodeResponse {
  /** Nominal, type-only identity: cannot substitute another operation response. */
  private operationResponse?: void
}

export type CodeRequestHandler = <R extends CodeResponse>(request: CodeRequest<R>) => Promise<R>

/** Operation contracts. Stages own rendering, inference and response decoding. */
export interface Stage<Q extends CodeRequest<R>, R extends CodeResponse> {
  handle(request: Q, inference: InferenceServer, cancellation?: OperationCancellation): Promise<R>
}

export type SectionInitialStage = Stage<SectionInitialRequest, SectionInitialResponse>
export type SectionEditStage = Stage<SectionEditRequest, SectionEditResponse>
export type SectionRewriteStage = Stage<SectionRewriteRequest, SectionRewriteResponse>
export type FunctionBodiesStage = Stage<FunctionBodiesRequest, FunctionBodiesResponse>
export type FunctionBodiesRepairStage = Stage<FunctionBodiesRepairRequest, FunctionBodiesRepairResponse>
export type ProgramEditStage = Stage<ProgramEditRequest, ProgramEditResponse>
export type ProgramRepairStage = Stage<ProgramRepairRequest, ProgramRepairResponse>
export type ProgramRewriteStage = Stage<ProgramRewriteRequest, ProgramRewriteResponse>
export type SurfaceStage = Stage<SurfaceRequest, SurfaceResponse>
export type WidgetInitialStage = Stage<WidgetInitialRequest, WidgetInitialResponse>
export type WidgetRepairStage = Stage<WidgetRepairRequest, WidgetRepairResponse>

/** Configuration selects implementations only. Null means unsupported; no implicit substitution. */
export class CodeWritingStages {
  sectionInitial: SectionInitialStage | null = null
  sectionEdit: SectionEditStage | null = null
  sectionRewrite: SectionRewriteStage | null = null
  functionBodies: FunctionBodiesStage | null = null
  functionBodiesRepair: FunctionBodiesRepairStage | null = null
  programRepair: ProgramRepairStage | null = null
  surface: SurfaceStage | null = null
  programEdit: ProgramEditStage | null = null
  programRewrite: ProgramRewriteStage | null = null
  widgetInitial: WidgetInitialStage | null = null
  widgetRepair: WidgetRepairStage | null = null
}

type OperationHandle<Q extends CodeRequest<R>, R extends CodeResponse> =
  (request: Q, inference: InferenceServer, cancellation?: OperationCancellation) => Promise<R>

/** Capture the exact implementation and receiver when the router is constructed. */
function snapshotStage<Q extends CodeRequest<R>, R extends CodeResponse>(stage: Stage<Q, R> | null): OperationHandle<Q, R> | null {
  return stage === null ? null : stage.handle.bind(stage)
}

/**
 * Concrete router composed from exact operation implementations. Bind once so
 * mutating a slot or method later cannot change an in-flight operation.
 * Dispatch never selects a provider or retries.
 */
export class CodeRequestRouter {
  readonly handleCodeRequest: CodeRequestHandler
  constructor(server: InferenceServer, stages: CodeWritingStages, cancellation?: OperationCancellation) {
    // Snapshot bindings and receivers: editing a configuration cannot change an operation in flight.
    let sectionInitialHandle = snapshotStage<SectionInitialRequest, SectionInitialResponse>(stages.sectionInitial)
    let sectionEditHandle = snapshotStage<SectionEditRequest, SectionEditResponse>(stages.sectionEdit)
    let sectionRewriteHandle = snapshotStage<SectionRewriteRequest, SectionRewriteResponse>(stages.sectionRewrite)
    let functionBodiesHandle = snapshotStage<FunctionBodiesRequest, FunctionBodiesResponse>(stages.functionBodies)
    let functionBodiesRepairHandle = snapshotStage<FunctionBodiesRepairRequest, FunctionBodiesRepairResponse>(stages.functionBodiesRepair)
    let programRepairHandle = snapshotStage<ProgramRepairRequest, ProgramRepairResponse>(stages.programRepair)
    let surfaceHandle = snapshotStage<SurfaceRequest, SurfaceResponse>(stages.surface)
    let programEditHandle = snapshotStage<ProgramEditRequest, ProgramEditResponse>(stages.programEdit)
    let programRewriteHandle = snapshotStage<ProgramRewriteRequest, ProgramRewriteResponse>(stages.programRewrite)
    let widgetInitialHandle = snapshotStage<WidgetInitialRequest, WidgetInitialResponse>(stages.widgetInitial)
    let widgetRepairHandle = snapshotStage<WidgetRepairRequest, WidgetRepairResponse>(stages.widgetRepair)
    let dispatch = async (request: CodeRequest): Promise<CodeResponse> => {
      throwIfCancelled(cancellation)
      if (!(request instanceof CodeRequest)) { throw new Error('Expected code request instance') }
      validateCodeRequest(request)
      let answer: CodeResponse
      if (request instanceof SectionInitialRequest) {
        if (sectionInitialHandle === null) { throw new Error('Unsupported code request slot: sectionInitial') }
        answer = await sectionInitialHandle(request, server, cancellation)
      } else if (request instanceof SectionEditRequest) {
        if (sectionEditHandle === null) { throw new Error('Unsupported code request slot: sectionEdit') }
        answer = await sectionEditHandle(request, server, cancellation)
      } else if (request instanceof SectionRewriteRequest) {
        if (sectionRewriteHandle === null) { throw new Error('Unsupported code request slot: sectionRewrite') }
        answer = await sectionRewriteHandle(request, server, cancellation)
      } else if (request instanceof FunctionBodiesRequest) {
        if (functionBodiesHandle === null) { throw new Error('Unsupported code request slot: functionBodies') }
        answer = await functionBodiesHandle(request, server, cancellation)
      } else if (request instanceof FunctionBodiesRepairRequest) {
        if (functionBodiesRepairHandle === null) { throw new Error('Unsupported code request slot: functionBodiesRepair') }
        answer = await functionBodiesRepairHandle(request, server, cancellation)
      } else if (request instanceof ProgramRepairRequest) {
        if (programRepairHandle === null) { throw new Error('Unsupported code request slot: programRepair') }
        answer = await programRepairHandle(request, server, cancellation)
      } else if (request instanceof SurfaceRequest) {
        if (surfaceHandle === null) { throw new Error('Unsupported code request slot: surface') }
        answer = await surfaceHandle(request, server, cancellation)
      } else if (request instanceof ProgramEditRequest) {
        if (programEditHandle === null) { throw new Error('Unsupported code request slot: programEdit') }
        answer = await programEditHandle(request, server, cancellation)
      } else if (request instanceof ProgramRewriteRequest) {
        if (programRewriteHandle === null) { throw new Error('Unsupported code request slot: programRewrite') }
        answer = await programRewriteHandle(request, server, cancellation)
      } else if (request instanceof WidgetInitialRequest) {
        if (widgetInitialHandle === null) { throw new Error('Unsupported code request slot: widgetInitial') }
        answer = await widgetInitialHandle(request, server, cancellation)
      } else if (request instanceof WidgetRepairRequest) {
        if (widgetRepairHandle === null) { throw new Error('Unsupported code request slot: widgetRepair') }
        answer = await widgetRepairHandle(request, server, cancellation)
      } else { throw new Error('Unsupported code request class') }
      throwIfCancelled(cancellation)
      return answer
    }
    // Only the concrete class branches erase the request/response association; callers retain Promise<R>.
    this.handleCodeRequest = dispatch as CodeRequestHandler
  }
}

/** Diagnostic classification belongs with request dispatch. Never selects an implementation or changes execution. */
export function codeScenario(request: CodeRequest): string {
  if (request.scenario.length > 0) { return request.scenario }
  if (request instanceof SectionRequest) {
    return request.section.previous.length > 0 ? 'section-refine' : (request.section.appPlan === null ? 'section' : 'app')
  }
  if (request instanceof FunctionBodiesRequest || request instanceof FunctionBodiesRepairRequest) { return 'function-holes' }
  if (request instanceof ProgramRepairRequest) { return 'program-repair' }
  if (request instanceof SurfaceRequest) { return request.world ? 'world' : 'surface' }
  if (request instanceof ProgramEditRequest) { return request.world ? 'world-edit' : (request.plain ? 'program-edit' : 'surface-edit') }
  if (request instanceof ProgramRewriteRequest) { return 'program-rewrite' }
  if (request instanceof WidgetRequest) { return 'widget' }
  throw new Error('Unsupported code request class')
}

/** Diagnostic identity only; never used to reconstruct or route a request. */
export function codeRequestKind(request: CodeRequest): string {
  if (request instanceof SectionInitialRequest) { return 'sectionInitial' }
  if (request instanceof SectionEditRequest) { return 'sectionEdit' }
  if (request instanceof SectionRewriteRequest) { return 'sectionRewrite' }
  if (request instanceof FunctionBodiesRequest) { return 'functionBodies' }
  if (request instanceof FunctionBodiesRepairRequest) { return 'functionBodiesRepair' }
  if (request instanceof ProgramRepairRequest) { return 'programRepair' }
  if (request instanceof SurfaceRequest) { return 'surface' }
  if (request instanceof ProgramEditRequest) { return 'programEdit' }
  if (request instanceof ProgramRewriteRequest) { return 'programRewrite' }
  if (request instanceof WidgetInitialRequest) { return 'widgetInitial' }
  if (request instanceof WidgetRepairRequest) { return 'widgetRepair' }
  throw new Error('Unsupported code request class')
}

/** Semantic checks for in-process requests, independent of logging or wire formats. */
function validateCodeRequest(request: CodeRequest): void {
  if (!Number.isInteger(request.maxOutputTokens) || request.maxOutputTokens < 1 ||
      !Number.isInteger(request.attempt) || request.attempt < 0) { throw new Error('Invalid request execution controls') }
  if (request instanceof SectionRequest && request.section === null) { throw new Error('Missing request field: section') }
  if ((request instanceof FunctionBodiesRequest || request instanceof FunctionBodiesRepairRequest) && request.functionHoles === null) {
    throw new Error('Missing request field: functionHoles')
  }
  if (request instanceof ProgramEditRequest || request instanceof ProgramRepairRequest) {
    let sampling = request.sampling
    if (sampling === null || (sampling.topP !== null && (typeof sampling.topP !== 'number' || !Number.isFinite(sampling.topP) || sampling.topP <= 0 || sampling.topP > 1)) ||
        (sampling.seed !== null && !Number.isSafeInteger(sampling.seed))) { throw new Error('Invalid program sampling controls') }
  }
}
