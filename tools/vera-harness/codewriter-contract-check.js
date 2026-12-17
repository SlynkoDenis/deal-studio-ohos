'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const {loadVera} = require('./source-loader')
const {CodeRequest, CodeResponse} = loadVera('codewriter/routing/CodeRequestRouter')
const {InferenceOptions, InferenceSuffix, inferencePrompt: chatPrefix} = loadVera('codewriter/inference/InferenceServer')
const {CodeRequestPipelines} = loadVera('codewriter/routing/CodeRequestRouter')
const {CodeRequestRouter, codeScenario} = loadVera('codewriter/routing/CodeRequestRouter')
const {createApplicationCodeRequestHandler} = loadVera('codewriter/CodeRequestHandlers')
const {SectionInitialRequest, SectionInitialResponse} = loadVera('codewriter/routing/CodeRequestRouter')
const {HttpInferenceServer} = loadVera('codewriter/inference/implementations/HttpInferenceServer')
const {OperationController} = loadVera('OperationCancellation')
;(async () => {
  const root = path.resolve(__dirname, '../../entry/src/main/ets/vera/codewriter')
  assert.equal(fs.existsSync(path.join(root, 'contracts')), false)
  assert.deepEqual(fs.readdirSync(path.join(root, 'inference')).sort(), ['InferenceServer.ets', 'implementations'])
  assert.deepEqual(fs.readdirSync(path.join(root, 'inference/implementations')).sort(), ['ChatCompletionsProtocol.ets', 'HttpInferenceServer.ets', 'LlamaChatInferenceServer.ets', 'LlamaPrefixInferenceServer.ets', 'QwenChatTemplate.ets'])
  for (const name of ['routing/CodeRequestRouter.ets', 'inference/InferenceServer.ets']) {
    const source = fs.readFileSync(path.join(root, name), 'utf8')
    assert.doesNotMatch(source, /PreparedData|ProductionRequest|LlamaEngine|NativeInferenceOptions|uiSelected|repairByEdit/)
    if (name.startsWith('inference/')) assert.doesNotMatch(source, /NeedsPlan|uiTool|searchTool/)
  }
  const inferenceContract = fs.readFileSync(path.join(root, 'inference/InferenceServer.ets'), 'utf8')
  assert.match(inferenceContract, /assistantPrefill: string \| null/)
  assert.doesNotMatch(inferenceContract, /class InferencePrefix|kind: string|text: string =/)
  for (const file of fs.readdirSync(path.join(root, 'pipelines'), {recursive: true}).filter(f => f.endsWith('.ets'))) {
    const source = fs.readFileSync(path.join(root, 'pipelines', file), 'utf8')
    assert.doesNotMatch(source, /<\|im_start\|>|<\|im_end\|>|prefix\.kind|qwenProgramPrefix|HttpInferenceServer|LlamaPrefixInferenceServer|LlamaChatInferenceServer/)
  }
  const routerSource = fs.readFileSync(path.join(root, 'routing/CodeRequestRouter.ets'), 'utf8')
  assert.match(routerSource, /export interface Pipeline<Q extends CodeRequest<R>, R extends CodeResponse>/)
  assert.match(routerSource, /handle\(request: Q, inference: InferenceServer, cancellation\?: OperationCancellation\): Promise<R>/)
  const operationPaths = {
    SectionInitial: 'section/initial', SectionEdit: 'section/edit', SectionRewrite: 'section/rewrite',
    FunctionBodies: 'function/bodies', FunctionBodiesRepair: 'function/repair',
    ProgramRepair: 'program/repair', Surface: 'program/surface', ProgramEdit: 'program/edit',
    ProgramRewrite: 'program/rewrite', WidgetInitial: 'widget/initial', WidgetRepair: 'widget/repair',
    ConversationTurn: 'conversation/turn', ProgramInitial: 'program/initial'
  }
  for (const [operation, directory] of Object.entries(operationPaths)) {
    const pipelineRoot = path.join(root, 'pipelines', directory)
    assert.equal(fs.existsSync(path.join(pipelineRoot, operation + 'Pipeline.ets')), false, 'operation interfaces live in the router')
    assert.match(routerSource, new RegExp('export class ' + operation + 'Request'))
    assert.match(routerSource, new RegExp('export type ' + operation + 'Pipeline = Pipeline<' + operation + 'Request, ' + operation + 'Response>'))
    assert.match(routerSource, new RegExp('export class ' + operation + 'Response extends CodeResponse'))
    const Response = loadVera('codewriter/routing/CodeRequestRouter')[operation + 'Response']
    const response = new Response()
    assert.equal('holeBodies' in response, operation.startsWith('FunctionBodies'))
    assert.equal('toolCalls' in response, operation === 'ConversationTurn')
    assert.equal('reasoning' in response, operation === 'ConversationTurn')
    assert.equal('provider' in response, false)
    assert.equal('inputTokens' in response, false)
    const implementation = fs.readFileSync(path.join(pipelineRoot, 'Default.ets'), 'utf8')
    assert.match(implementation, new RegExp('implements ' + operation + 'Pipeline'))
    assert.doesNotMatch(implementation, /PromptTemplates|promptPipeline|PromptExecution|\/audit\//, 'an implementation owns its sequence, not a generic pipeline executor')
    assert.match(implementation, /await inference\.complete\(/)
    assert.match(implementation, /throwIfCancelled\(cancellation\)/)
    assert.doesNotMatch(implementation, /PromptRenderer|PromptResponseDecoder|sourceDecoder|PromptFormat|responseFromInference/)
    const trained = fs.readFileSync(path.join(pipelineRoot, 'Trained.ets'), 'utf8')
    assert.match(trained, new RegExp('implements ' + operation + 'Pipeline'))
    assert.match(trained, /await inference\.complete\(/, 'trained pipeline owns its inference request')
    assert.match(trained, /options\.modelAdapter = this\.adapters\.indexOf\(/)
    assert.doesNotMatch(trained, /TrainedRequestStage|TrainedPipelinePolicy|new Prompt\w+Pipeline|\.delegate\.handle\(|PromptFormat|responseFromInference|render\w+Prompt/)

  }
  assert.equal(fs.existsSync(path.join(root, 'prompt')), false)
  const pipelineRoot = path.join(root, 'pipelines')
  assert.deepEqual(fs.readdirSync(pipelineRoot,{withFileTypes:true}).filter(e=>e.isDirectory()).map(e=>e.name).sort(), ['conversation','function','program','section','widget'])
  for (const family of ['conversation','function','program','section','widget']) {
    assert.deepEqual(fs.readdirSync(path.join(pipelineRoot,family),{withFileTypes:true}).filter(e=>e.isDirectory()).map(e=>e.name).sort(), Object.values(operationPaths).filter(p=>p.startsWith(family+'/')).map(p=>p.split('/')[1]).sort())
  }
  const sectionPolicy = fs.readFileSync(path.join(root, 'pipelines/section/SectionRules.ets'), 'utf8')
  assert.doesNotMatch(sectionPolicy, /SECTION_EDIT_RULES/)
  const catalogue = fs.readFileSync(path.join(pipelineRoot, 'CatalogueLanguage.ets'), 'utf8')
  assert.doesNotMatch(catalogue, /ProgramEditRequest|worldEditLanguage|CHANGE_RULES|SURFACE_COMPONENTS|WORLD_COMPONENTS|SCENE_IN_PROGRAM/)
  const programLanguage = fs.readFileSync(path.join(pipelineRoot, 'program/ProgramLanguage.ets'), 'utf8')
  assert.match(programLanguage, /export function surfaceLanguage/)
  assert.match(programLanguage, /export function worldLanguage/)
  assert.match(programLanguage, /export const SCENE_IN_PROGRAM/)
  assert.doesNotMatch(programLanguage, /describeCatalogForPrompt/)
  assert.equal(fs.existsSync(path.join(root, 'configuration')), false)
  assert.equal(fs.existsSync(path.join(root, 'application')), false)
  assert.equal(fs.existsSync(path.join(root, 'audit')), false)
  const preparedBoundary = fs.readFileSync(path.join(root, '../benchmarks/PlanningCheckpoint.ets'), 'utf8')
  assert.doesNotMatch(preparedBoundary, /renderPrompt|decodePrompt|legacyWriterBoundary|\.rendered/)
  const benchmarkAdapter = fs.readFileSync(path.resolve(__dirname, '../codewriter-benchmarks/production-adapter.js'), 'utf8')
  assert.doesNotMatch(benchmarkAdapter, /renderPrompt|decodePromptResponse|legacyRequestWire/)
  assert.match(benchmarkAdapter, /runBenchmarkCheckpoint\(/)
  const sharedRunner = fs.readFileSync(path.join(root, '../benchmarks/BenchmarkRunner.ets'), 'utf8')
  assert.match(sharedRunner, /environment\.handleCodeRequest = runner\.handleCodeRequest/)
  const deviceAdapter = fs.readFileSync(path.join(root, '../benchmarks/DeviceBenchmarkAdapter.ets'), 'utf8')
  assert.match(deviceAdapter, /runBenchmarkCheckpoint\(/)
  const configuration = fs.readFileSync(path.join(root, 'routing/implementations/DefaultCodeRequestRouter.ets'), 'utf8')
  assert.doesNotMatch(configuration, /\/audit\//, 'application configuration must not depend on audit dispatch')
  for (const removed of ['PromptFormat.ets','InferenceResponse.ets','TrainedPipelinePolicy.ets']) {
    assert.equal(fs.existsSync(path.join(pipelineRoot,removed)),false)
  }
  for (const file of ['section/SectionRequest.ets', 'section/SectionInput.ets', 'function/FunctionHoles.ets',
    'widget/WidgetRequest.ets', 'program/ProgramSampling.ets', 'program/ProgramEditContext.ets']) {
    assert.equal(fs.existsSync(path.join(root, 'pipelines', file)), false, 'request data belongs to router: ' + file)
  }
  assert.doesNotMatch(routerSource, /CodeRequestRoute\b|codeRequestRoute\b|serialization\/|implementations\/|shared\/|\.complete\(|metadata\.provider/)
  assert.match(routerSource, /export class CodeRequestRouter/)
  for (const name of ['CodeRequest', 'CodeResponse', 'CodeResponseMetadata']) {
    assert.match(routerSource, new RegExp('export (?:abstract )?class ' + name + '\\b'))
  }
  assert.doesNotMatch(routerSource, /ComposedCodeRequestRouter|bindPipelineDispatch/)
  for (const line of routerSource.split('\n').filter(line => line.startsWith('import '))) {
    assert.ok(line.startsWith('import type ') || line.includes("from '../../OperationCancellation'"), 'router has no runtime dependency on pipelines')
  }
  // Fresh module graphs: loading a pipeline implementation before the public router must not create a cycle.
  for (const operation of ['section/SectionInitial', 'conversation/ConversationTurn']) {
    require('node:child_process').execFileSync(process.execPath, ['-e', `
      const {loadVera} = require('./tools/vera-harness/source-loader')
      loadVera('codewriter/pipelines/${operationPaths[operation.split('/').at(-1)]}/Default')
      const operation = loadVera('codewriter/routing/CodeRequestRouter')
      const {CodeRequest, CodeResponse, CodeRequestPipelines, CodeRequestRouter} = loadVera('codewriter/routing/CodeRequestRouter')
      const name = '${operation.split('/').at(-1)}'
      require('node:assert/strict').ok(new operation[name + 'Request'](100) instanceof CodeRequest)
      require('node:assert/strict').ok(new operation[name + 'Response']() instanceof CodeResponse)
      require('node:assert/strict').ok(new CodeRequestRouter({}, new CodeRequestPipelines()) instanceof CodeRequestRouter)
    `], {cwd: path.resolve(__dirname, '../..'), env: process.env})
  }
  const dispatchSource = fs.readFileSync(path.join(root, 'routing/CodeRequestRouter.ets'), 'utf8')
  assert.match(dispatchSource, /request instanceof SectionInitialRequest/)
  assert.match(dispatchSource, /export function codeScenario/)
  assert.doesNotMatch(dispatchSource, /serialization\/|implementations\/|\.complete\(|metadata\.provider/)
  assert.equal(fs.existsSync(path.join(root, 'observation')), false)
  const configurations = path.join(root, 'routing/implementations')
  assert.ok(fs.readdirSync(configurations).includes('DefaultCodeRequestRouter.ets'))
  for (const file of fs.readdirSync(configurations)) {
    const source = fs.readFileSync(path.join(configurations, file), 'utf8')
    assert.doesNotMatch(source, /instanceof|\.complete\(|async |await |catch\s*\(|validateCodeRequest|metadata\.|handleCodeRequest\s*=/, 'router configuration selects pipelines only: ' + file)
    if (file === 'DefaultCodeRequestRouter.ets' || file === 'ReplacementProgramRouter.ets') assert.match(source, /CodeRequestRouter\(/)
  }
  assert.deepEqual(Object.keys(new CodeResponse()).sort(), ['finishReason', 'metadata', 'text'])
  const options = new InferenceOptions(100)
  for (const removed of ['native', 'uiTool', 'searchTool', 'round', 'purpose', 'previousSource']) assert.equal(removed in options, false)
  assert.equal('toolRounds' in new InferenceSuffix(), false)

  const Request = SectionInitialRequest
  let inferred = 0
  const inference = {complete: async () => { inferred++; return {text: 'part'} }}
  const response = Object.freeze(Object.assign(new SectionInitialResponse(), {text: 'assembled'}))
  const owner = new OperationController()
  const pipelines = new CodeRequestPipelines()
  pipelines.sectionInitial = {handle: async (initial, server, cancellation) => {
      assert.equal(initial.section.prompt, 'task'); assert.strictEqual(cancellation, owner)
      await server.complete(chatPrefix('stage one', initial.section.prompt), new InferenceOptions(10), cancellation)
      await server.complete(chatPrefix('stage two', 'intermediate'), new InferenceOptions(20), cancellation)
      return response
    }}
  const handler = new CodeRequestRouter(inference, pipelines, owner).handleCodeRequest
  assert.strictEqual(await handler(Object.assign(new Request(100), {section: {prompt: 'task'}})), response)
  assert.equal(inferred, 2)
  const diagnosticRequest = Object.assign(new Request(100), {scenario: 'widget', section: {prompt: 'task'}})
  assert.equal(codeScenario(diagnosticRequest), 'widget')
  assert.strictEqual(await handler(diagnosticRequest), response, 'diagnostic classification cannot redirect dispatch')
  assert.equal(inferred, 4)
  // Slot receivers and method bindings are snapshotted for the operation.
  const stateful = {value: 'bound', async handle() { return Object.assign(new SectionInitialResponse(), {text: this.value}) }}
  const snapshotSlots = new CodeRequestPipelines(); snapshotSlots.sectionInitial = stateful
  const snapshot = new CodeRequestRouter(inference, snapshotSlots).handleCodeRequest
  snapshotSlots.sectionInitial = null
  stateful.handle = async () => { throw Error('changed method') }
  assert.equal((await snapshot(new Request(100))).text, 'bound')
  await assert.rejects(snapshot({}), /Expected code request instance/)
  class UnknownRequest extends CodeRequest {}
  await assert.rejects(snapshot(new UnknownRequest(100)), /Unsupported code request class/)

  const request = new SectionInitialRequest(100)
  const failing = new HttpInferenceServer(async () => { throw Error('offline') })
  await assert.rejects(failing.complete(chatPrefix('s', 'u'), options), /offline/)
  assert.equal((await createApplicationCodeRequestHandler(failing)(request)).text, null)
  // Capability and malformed-input errors must not be hidden as unavailable inference.
  const invalid = Object.assign(new SectionInitialRequest(100), {section: null})
  await assert.rejects(createApplicationCodeRequestHandler(failing)(invalid), /Missing request field/)
  const cancel = new OperationController(); cancel.cancel()
  await assert.rejects(createApplicationCodeRequestHandler(failing, cancel)(request), /cancelled/)
  console.log('PASS shared router dispatch/classification, pipeline-only configurations, explicit operation slots, immutable pipeline output, sequential inference and request-level execution-failure policy; no inference')
})().catch(error => { console.error(error); process.exitCode = 1 })
