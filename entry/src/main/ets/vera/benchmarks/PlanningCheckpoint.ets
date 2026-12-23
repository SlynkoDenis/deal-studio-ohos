import { BENCHMARK_CHECKPOINT_SCHEMA } from './BenchmarkProtocol'
/** Frozen planning response capture and replay. Workflows, assembly and repair remain production code. */
import { AgentHost, HoleRecord } from '../agent/AgentHost'
import { AgentResult } from '../agent/VeraAgent'
import { RouteOutcome, OUTCOME_AGENT } from '../workflows/InitialProgramTypes'
import { AgentQuestion, PersonAnswer } from '../agent/AgentQuestions'
import { BlockCalls, BlockRequest, BlockFill, PreparedSections, prepareSections, resumeSections } from '../SectionFill'
import { OperationInput, PreparedOperation, operationControls, requireOperationEntry, prepareOperation, resumeOperation } from '../agent/PreparedOperation'
import { CodewriterBenchmarkEnvironment, journalValue } from './BenchmarkEnvironment'
import { CodeRequest, CodeResponse } from '../codewriter/routing/CodeRequestRouter'
import { packPrepared, unpackPrepared } from '../PreparedData'
import { OperationController, throwIfCancelled } from '../OperationCancellation'

export class PlanningResponse {
  role: string = ''
  /** Fingerprint of the preparation request, excluding the response. */
  key: string = ''
  value: string | number | null = null
}

export class PlanningCheckpoint {
  schema: string = BENCHMARK_CHECKPOINT_SCHEMA
  id: string = ''
  controls: string = ''
  input: Record<string, Object> = {}
  responses: PlanningResponse[] = []
}

export function requireCheckpoint(checkpoint: PlanningCheckpoint): OperationInput {
  if (checkpoint === null || checkpoint.schema !== BENCHMARK_CHECKPOINT_SCHEMA ||
      Object.keys(checkpoint).sort().join(',') !== 'controls,id,input,responses,schema') {
    throw new Error('Unsupported benchmark format')
  }
  if (typeof checkpoint.id !== 'string' || !/^[-a-zA-Z0-9_]+$/.test(checkpoint.id) ||
      !Array.isArray(checkpoint.responses) || typeof checkpoint.controls !== 'string') {
    throw new Error('Invalid planning checkpoint')
  }
  let input = unpackPrepared(checkpoint.input) as OperationInput
  if (input === null || input === undefined || typeof input.entry !== 'string' ||
      typeof input.prompt !== 'string' || typeof input.widget !== 'boolean') {
    throw new Error('Invalid operation input')
  }
  let entry = input.entry
  requireOperationEntry(entry)
  if ((entry === 'editProgram' || entry === 'writeWidget' || entry === 'settleProgram') && typeof input.source !== 'string') {
    throw new Error('Invalid operation input: source')
  }
  if ((entry === 'editProgram' || entry === 'writeWidget' || entry === 'editSection') && typeof input.change !== 'string') {
    throw new Error('Invalid operation input: change')
  }
  if (entry === 'writeWidget' && typeof input.saved !== 'string') { throw new Error('Invalid operation input: saved') }
  if (entry === 'editSection') {
    let composition = input.composition
    if (composition === null || composition === undefined || !Array.isArray(composition.blocks)) {
      throw new Error('Invalid operation input: composition')
    }
  }
  if (checkpoint.controls !== operationControls()) {
    throw new Error('Workflow controls differ from capture')
  }
  if (checkpoint.responses.some((response: PlanningResponse): boolean => !validPlanningResponse(response))) {
    throw new Error('Invalid frozen planning response')
  }
  return input
}

function validPlanningResponse(response: PlanningResponse): boolean {
  if (response === undefined || response === null || Object.keys(response).sort().join(',') !== 'key,role,value' || typeof response.key !== 'string') { return false }
  if (response.role === 'selector' || response.role === 'lookup') { return typeof response.value === 'string' }
  if (response.role === 'plan' || response.role === 'content') { return response.value === null || typeof response.value === 'string' }
  if (response.role === 'person') {
    return response.value === null || typeof response.value === 'string' ||
      (typeof response.value === 'number' && Number.isFinite(response.value))
  }
  return false
}

function responseKey(role: string, input: Record<string, Object>): string {
  // Compare the full request, including selector criteria and planner instructions.
  // Two independent 32-bit accumulators keep large prompts out of the checkpoint.
  let text = JSON.stringify(journalValue(role === 'selector' ? JSON.parse(input['body'] as string) as Object : input))
  let a = 2166136261
  let b = 5381
  for (let i = 0; i < text.length; i++) {
    let c = text.charCodeAt(i)
    a = Math.imul(a ^ c, 16777619)
    b = Math.imul(b, 33) ^ c
  }
  return text.length.toString() + ':' + a.toString(16) + ':' + b.toString(16)
}

/** Each invocation owns its maps, controllers, callbacks and host. No live preparation fallback. */
function benchmarkHost(environment: CodewriterBenchmarkEnvironment, controller: OperationController): AgentHost {
  let host = new AgentHost()
  host.language = environment.language
  host.surfaceGuide = environment.surfaceGuide
  host.worldGuide = environment.worldGuide
  host.cancellation = controller
  host.cancelled = (): boolean => controller.isCancelled() || environment.cancelled()
  host.askPlan = async (system: string, user: string, onText: (text: string) => void, thinking: boolean): Promise<string | null> => {
    let input: Record<string, Object> = { 'system': system, 'user': user, 'budget': thinking ? 6000 : 1500, 'thinking': thinking, 'json': true }
    let answer = await environment.dependency('plan', input) as string | null
    if (answer !== null) { onText(answer) }
    return answer
  }
  host.askJev = async (body: string): Promise<string> => {
    let input: Record<string, Object> = { 'body': body }
    return await environment.dependency('selector', input) as string
  }
  host.lookup = async (need: string): Promise<string> => {
    let input: Record<string, Object> = { 'need': need }
    return await environment.dependency('lookup', input) as string
  }
  host.ask = async (question: AgentQuestion): Promise<PersonAnswer> => {
    let input: Record<string, Object> = { 'question': question }
    return await environment.dependency('person', input)
  }
  host.onHole = (record: HoleRecord): void => environment.observe('hole', journalValue(record))
  host.handleCodeRequest = environment.handleCodeRequest
  let blocks = new BlockCalls()
  blocks.handleCodeRequest = environment.handleCodeRequest
  blocks.cancelled = host.cancelled
  blocks.cancellation = controller
  blocks.content = async (system: string, user: string, budget: number): Promise<string | null> => {
    let input: Record<string, Object> = { 'system': system, 'user': user, 'budget': budget, 'thinking': false, 'json': false }
    return await environment.dependency('content', input) as string | null
  }
  blocks.sdkContext = async (prompt: string): Promise<string> => {
    let input: Record<string, Object> = { 'prompt': prompt, 'tool': 'find_sdk_function' }
    return await environment.dependency('lookup', input) as string
  }
  host.prepareBlocks = (request: BlockRequest): Promise<PreparedSections> => prepareSections(request, blocks)
  host.resumeBlocks = (prepared: PreparedSections, request: BlockRequest): Promise<BlockFill> => resumeSections(prepared, request, blocks)
  return host
}
export async function prepareWriterCheckpoint(id: string, input: OperationInput,
    environment: CodewriterBenchmarkEnvironment): Promise<PlanningCheckpoint> {
  let controller = new OperationController()
  let out = new PlanningCheckpoint()
  out.id = id
  out.controls = operationControls()
  out.input = packPrepared(input) as Record<string, Object>
  requireCheckpoint(out)
  let dependency = environment.dependency
  let handler = environment.handleCodeRequest
  let failure = ''
  let noCode = async <R extends CodeResponse>(_request: CodeRequest<R>): Promise<R> => { failure = 'Coding during preparation'; throw new Error(failure) }
  environment.handleCodeRequest = noCode
  environment.dependency = async (role: string, request: Record<string, Object>): Promise<string | number | null> => {
    let response = new PlanningResponse()
    response.role = role
    response.key = responseKey(role, request)
    out.responses.push(response)
    try { response.value = await dependency(role, request); if (!validPlanningResponse(response)) { throw new Error('Invalid planning response') }; return response.value }
    catch (e) { failure = 'Preparation dependency failed: ' + role + ': ' + (e as Error).message; throw e as Error }
  }
  try { await prepareOperation(input, benchmarkHost(environment, controller)); if (failure.length > 0) { throw new Error(failure) }; return out }
  finally { environment.dependency = dependency; environment.handleCodeRequest = handler }
}

/** Replay only preparation calls. A new/missing decision fails before any codewriter executes. */
export async function restoreWriterPreparation(checkpoint: PlanningCheckpoint,
    environment: CodewriterBenchmarkEnvironment, controller: OperationController): Promise<PreparedOperation> {
  let input = requireCheckpoint(checkpoint)
  let dependency = environment.dependency
  let handler = environment.handleCodeRequest
  let failure = ''
  let noCode = async <R extends CodeResponse>(_request: CodeRequest<R>): Promise<R> => { failure = 'Coding during preparation'; throw new Error(failure) }
  environment.handleCodeRequest = noCode
  let cursor = 0
  environment.dependency = async (role: string, request: Record<string, Object>): Promise<string | number | null> => {
    let expected = checkpoint.responses[cursor++]
    if (expected === undefined || expected.role !== role || expected.key !== responseKey(role, request)) {
      failure = 'Frozen planning response differs: ' + role + ' at ' + (cursor - 1).toString()
      throw new Error(failure)
    }
    return expected.value
  }
  try {
    let host = benchmarkHost(environment, controller)
    let prepared = await prepareOperation(input, host)
    if (failure.length > 0) { throw new Error(failure) }
    if (cursor !== checkpoint.responses.length) { throw new Error('Unused frozen planning responses') }
    throwIfCancelled(controller)
    return prepared
  } finally { environment.dependency = dependency; environment.handleCodeRequest = handler }
}

export async function resumeWriterCheckpoint(checkpoint: PlanningCheckpoint,
    environment: CodewriterBenchmarkEnvironment, controller: OperationController = new OperationController()): Promise<Object> {
  let state = await restoreWriterPreparation(checkpoint, environment, controller)
  let host = benchmarkHost(environment, controller)
  let answer = await resumeOperation(state, host)
  if (state.input.entry === 'buildScreen') { return answer }
  let outcome = new RouteOutcome()
  if (answer !== null) {
    let fields = answer as Record<string, Object>
    let result = new AgentResult()
    // Preserve every operation-specific field as well as the AgentResult defaults and prototype.
    let resultFields = result as Object as Record<string, Object>
    for (let key of Object.keys(fields)) { resultFields[key] = fields[key] }
    result.note = typeof fields['failed'] === 'string' ? fields['failed'] as string : result.note
    result.composed.source = result.source
    outcome.agent = result
    if (result.vbc2.length > 0) { outcome.kind = OUTCOME_AGENT }
  }
  return outcome
}
