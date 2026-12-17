'use strict'
// Offline execution and prompt parity; not an ArkTS/device or model-quality proof.
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {createReplacementProgramRouter} = loadVera('codewriter/routing/implementations/ReplacementProgramRouter')
const {qwenChatTemplate} = loadVera('codewriter/inference/implementations/QwenChatTemplate')
const {HttpInferenceServer} = loadVera('codewriter/inference/implementations/HttpInferenceServer')
const {inferencePrompt, InferenceOptions, InferenceUnsupportedError} = loadVera('codewriter/inference/InferenceServer')
const {requirePlainChatCompletion} = loadVera('codewriter/inference/implementations/ChatCompletionsProtocol')
const {ProgramInitialRequest, ProgramInitialResponse} = loadVera('codewriter/routing/CodeRequestRouter')
const {ProgramEditRequest, ProgramEditResponse} = loadVera('codewriter/routing/CodeRequestRouter')
const {ProgramRepairRequest, ProgramRepairResponse} = loadVera('codewriter/routing/CodeRequestRouter')
const {SectionInitialRequest} = loadVera('codewriter/routing/CodeRequestRouter')
const {InferenceSuffix} = loadVera('codewriter/inference/InferenceServer')
const {LlamaPrefixInferenceServer} = loadVera('codewriter/inference/implementations/LlamaPrefixInferenceServer')
const {OperationController} = loadVera('OperationCancellation')
const {engine, GenerateRequest} = loadVera('LlamaEngine')
const {repairPrompt} = loadVera('VeraRepair')
const json = value => JSON.parse(JSON.stringify(value))
;(async () => {
  const owner = new OperationController(), calls = []
  const server = {complete: async (prefix, options, cancellation) => {
    calls.push({prefix, options, cancellation})
    return Object.assign(new InferenceSuffix(), {text: 'candidate', finishReason: 'stop', inputTokens: 71, outputTokens: 3})
  }}
  const router = createReplacementProgramRouter(server, owner)
  const initial = new ProgramInitialRequest(2048)
  initial.language = 'language\nwidget/refinement notes'; initial.prompt = 'A counter.'
  const edit = new ProgramEditRequest(2048)
  edit.language = initial.language; edit.source = 'old program'; edit.change = 'Show a total.'
  const repair = new ProgramRepairRequest(2048)
  repair.language = initial.language; repair.source = 'failed candidate\nline two'
  repair.prompt = edit.change; repair.problem = '2:1 E1001 unexpected token'
  const cases = [[initial, ProgramInitialResponse, '', initial.prompt],
    [edit, ProgramEditResponse, edit.source, edit.change],
    [repair, ProgramRepairResponse, repair.source, repairPrompt(repair.prompt, repair.problem, false, repair.source)]]
  for (const [request, Response, previousSource, userPrompt] of cases) {
    request.sampling.grammar = 'root ::= "candidate"'
    request.sampling.temperature = .4; request.sampling.topP = .8; request.sampling.seed = 17
    const result = await router.handleCodeRequest(request), call = calls.at(-1)
    assert(result instanceof Response)
    assert.equal(result.text, 'candidate'); assert.equal(result.metadata.inputTokens, 71)
    if (request !== initial) assert.equal(result.format, 'program')
    assert.equal(result.metadata.outputContract, 'whole-program-v1')
    assert.equal(call.cancellation, owner)
    assert.equal(call.options.maxOutputTokens, 2048); assert.equal(call.options.thinking, false)
    assert.equal(call.options.temperature, .4); assert.equal(call.options.grammar, request.sampling.grammar)
    assert.equal(call.options.topP, .8); assert.equal(call.options.seed, 17)
    assert.equal('kind' in call.prefix, false); assert.equal('text' in call.prefix, false)
    assert.equal(call.prefix.assistantPrefill, null)
    const historical = Object.assign(new GenerateRequest(), {systemPrompt: request.language, previousSource, userPrompt})
    assert.equal(qwenChatTemplate(call.prefix, call.options), engine.buildPrompt(historical), 'exact historical Qwen prompt bytes')
  }
  assert.equal(calls.length, 3, 'one inference call per operation; no hidden retries')
  await assert.rejects(router.handleCodeRequest(new SectionInitialRequest(10)), /Unsupported code request slot/)
  const failedServer = {complete: async () => { throw Error('selected server failed') }}
  await assert.rejects(createReplacementProgramRouter(failedServer).handleCodeRequest(initial), /selected server failed/)
  const cancelled = new OperationController(); let attempted = 0
  const cancelling = {complete: async () => { attempted++; cancelled.cancel(); return new InferenceSuffix() }}
  await assert.rejects(createReplacementProgramRouter(cancelling, cancelled).handleCodeRequest(initial), /cancelled/)
  assert.equal(attempted, 1)
  await assert.rejects(createReplacementProgramRouter(server, cancelled).handleCodeRequest(edit), /cancelled/)
  // The execution adapter uses the supplied engine, not the global model.
  const tokens = [], nativeCalls = [], model = {stop() {}, completePrefix(...args) {
    nativeCalls.push(args); args[6]('piece'); return {text: 'native', inputTokens: 2, outputTokens: 1}
  }}
  const native = createReplacementProgramRouter(new LlamaPrefixInferenceServer(token => tokens.push(token), model))
  assert.equal((await native.handleCodeRequest(initial)).text, 'native')
  assert.equal(nativeCalls.length, 1); assert.deepEqual(tokens, ['piece'])
  const thinking = new ProgramInitialRequest(10, true)
  await assert.rejects(native.handleCodeRequest(thinking), /thinking control/)
  assert.equal(nativeCalls.length, 1, 'unsupported controls reject before execution')
  // Same pipeline renders identical logical inputs for HTTP and native execution.
  const httpCalls = [], serialized = []
  const http = createReplacementProgramRouter(new HttpInferenceServer(async (prompt, options) => {
    httpCalls.push(json({prompt, options})); return new InferenceSuffix()
  }))
  const nativeSame = createReplacementProgramRouter(new LlamaPrefixInferenceServer(() => {}, model, (prompt, options) => {
    serialized.push(json({prompt, options})); return qwenChatTemplate(prompt, options)
  }))
  for (const [request] of cases) { await http.handleCodeRequest(request); await nativeSame.handleCodeRequest(request) }
  assert.deepEqual(httpCalls, serialized, 'no transport-specific rendering or controls')
  const defaultInitial = Object.assign(new ProgramInitialRequest(2048), {language:'system', prompt:'task'})
  await http.handleCodeRequest(defaultInitial); await nativeSame.handleCodeRequest(defaultInitial)
  assert.deepEqual(httpCalls.at(-1), serialized.at(-1))
  assert.equal(serialized.at(-1).options.topP, null); assert.equal(serialized.at(-1).options.seed, null)
  assert.deepEqual(nativeCalls.at(-1).slice(3,6), [.2,.95,42], 'native defaults belong to execution')
  const prefill = inferencePrompt('system', 'task', 'function answer('), options = new InferenceOptions(20)
  const output = await new LlamaPrefixInferenceServer(() => {}, model).complete(prefill, options)
  assert(nativeCalls.at(-1)[0].endsWith('<|im_start|>assistant\nfunction answer('))
  assert.equal(output.text, 'native', 'suffix excludes supplied prefill')
  assert.equal(qwenChatTemplate(inferencePrompt('s','u'), options), qwenChatTemplate(inferencePrompt('s','u',''), options), 'empty continuation has no extra message terminator')
  const unsupported = new HttpInferenceServer(async (prompt, options) => {
    requirePlainChatCompletion(prompt, options); throw Error('must not execute')
  })
  await assert.rejects(unsupported.complete(prefill, options), error => error instanceof InferenceUnsupportedError)
  const callsBefore = nativeCalls.length
  const invalidMessage = inferencePrompt('s','u'); invalidMessage.messages.push({role:'tool',content:'tool result'})
  await assert.rejects(new LlamaPrefixInferenceServer(() => {}, model).complete(invalidMessage, options), error => error instanceof InferenceUnsupportedError)
  assert.equal(nativeCalls.length, callsBefore, 'unsupported message semantics never execute')
  const {createApplicationCodeRequestHandler} = loadVera('codewriter/CodeRequestHandlers')
  const failingControls = new HttpInferenceServer(async () => { throw new InferenceUnsupportedError('unsupported explicit control') })
  await assert.rejects(createApplicationCodeRequestHandler(failingControls)(defaultInitial), error => error instanceof InferenceUnsupportedError)
  const custom = new LlamaPrefixInferenceServer(() => {}, model, prompt => 'custom-template:' + prompt.assistantPrefill)
  await custom.complete(prefill, options)
  assert.equal(nativeCalls.at(-1)[0], 'custom-template:function answer(')
  console.log('PASS program initial/edit/repair contracts, one logical prompt across HTTP/native, inference-owned historical framing, prefill, sampling/budgets, replacement outputs, injected inference, cancellation, no fallback and unsupported controls; no inference')
})().catch(error => { console.error(error); process.exitCode = 1 })
