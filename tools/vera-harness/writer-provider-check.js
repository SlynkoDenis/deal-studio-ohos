'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {CodeRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {SectionInitialRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {SectionEditRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {SectionRewriteRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {FunctionBodiesRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {ProgramRepairRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {SurfaceRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {ProgramEditRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {WidgetInitialRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {ProgramRewriteRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {codeScenario} = loadVera('codewriter/routing/CodeRequestRouter')
const {SectionWriterRequest} = loadVera('codewriter/routing/CodeRequestRouter')
const {HoleRequest, HoleTask} = loadVera('codewriter/routing/CodeRequestRouter')
const {createCodeRequestHandler} = loadVera('codewriter/CodeRequestHandlers')
const {HttpInferenceServer} = loadVera('codewriter/inference/implementations/HttpInferenceServer')
const {InferenceOptions, inferencePrompt: chatPrefix} = loadVera('codewriter/inference/InferenceServer')
const {OperationController} = loadVera('OperationCancellation')
const {AgentHost} = loadVera('agent/AgentHost')
const {localInferenceServer} = require('./writer-transport')

;(async () => {
  const calls = []
  const server = new HttpInferenceServer(async (prefix, options) => {
    calls.push({prefix, options}); return {text: 'candidate', finishReason: 'length'}
  })
  const codeLocal = createCodeRequestHandler('local-code-v1', server), codeCloud = createCodeRequestHandler('cloud-code-v1', server)
  for (const Request of [ProgramRepairRequest, SurfaceRequest, ProgramEditRequest, WidgetInitialRequest, ProgramRewriteRequest]) {
    for (const world of [false, true]) {
      const request = new Request(12000, true)
      const values = {language: 'language', prompt: 'request', source: 'source', change: 'change', guide: 'guide', worldGuide: '3D guide', world}
      for (const key of Object.keys(request)) if (key in values) request[key] = values[key]
      const a = await codeCloud(request), b = await codeLocal(request)
      assert.deepEqual(calls.at(-1), calls.at(-2))
      assert.deepEqual({...a, metadata: {...a.metadata, provider: ''}}, {...b, metadata: {...b.metadata, provider: ''}})
      assert.equal(b.finishReason, 'length')
      assert.equal(calls.at(-1).options.maxOutputTokens, 12000)
    }
  }
  const task = new SectionWriterRequest()
  task.language = 'language'; task.prompt = 'request'; task.program = 'program'
  for (const Request of [SectionInitialRequest, SectionEditRequest, SectionRewriteRequest]) {
    const request = Object.assign(new Request(16000, true), {section: task})
    if (!(request instanceof SectionInitialRequest)) Object.assign(request, {previous: 'old section', problem: 'diagnostic'})
    const a = await codeCloud(request), b = await codeLocal(request)
    assert.deepEqual(calls.at(-1), calls.at(-2))
    assert.deepEqual({...a, metadata: {...a.metadata, provider: ''}}, {...b, metadata: {...b.metadata, provider: ''}})
  }
  const unifiedCalls = []
  const holeServer = new HttpInferenceServer(async (prefix, options) => {
    unifiedCalls.push({prefix, options})
    return {text: '{"holes":{"testHole":"return true;","unrequested":"return false;"}}', finishReason: 'stop'}
  })
  const holes = new HoleRequest('test requirement', [new HoleTask('testHole', 'function testHole(): boolean', 'test purpose', false)])
  const holeRequest = Object.assign(new FunctionBodiesRequest(500), {functionHoles: holes})
  const cloudBodies = await createCodeRequestHandler('cloud-code-v1', holeServer)(holeRequest)
  const localBodies = await createCodeRequestHandler('local-code-v1', holeServer)(holeRequest)
  assert.deepEqual(unifiedCalls[0], unifiedCalls[1])
  assert.deepEqual(cloudBodies.holeBodies, new Map([['testHole', 'return true;']]))
  assert.deepEqual({...cloudBodies, metadata: {...cloudBodies.metadata, provider: ''}}, {...localBodies, metadata: {...localBodies.metadata, provider: ''}})
  assert.equal(cloudBodies.metadata.outputContract, 'hole-bodies-json-v1')
  assert.equal(cloudBodies.text, '{"holes":{"testHole":"return true;","unrequested":"return false;"}}')
  assert.equal(cloudBodies.finishReason, 'stop')
  const unavailable = await createCodeRequestHandler('unavailable', new HttpInferenceServer(async () => ({text: null, finishReason: ''})))(holeRequest)
  assert.equal(unavailable.holeBodies, null)
  const unusable = await createCodeRequestHandler('unusable', new HttpInferenceServer(async () => ({text: 'not JSON', finishReason: 'length'})))(holeRequest)
  assert.equal(unusable.holeBodies.size, 0)
  assert.equal(unusable.finishReason, 'length')
  await assert.rejects(codeLocal(Object.assign(new SectionInitialRequest(100), {section: null})), /Missing request field/)
  await assert.rejects(codeLocal(Object.assign(new FunctionBodiesRequest(100), {functionHoles: null})), /Missing request field/)
  await assert.rejects(codeLocal(new WidgetInitialRequest(0)), /Invalid request execution controls/)
  await assert.rejects(codeLocal(new CodeRequest(100)), /Unsupported/)
  const host = new AgentHost()
  assert.equal(host.handleCodeRequest, null)
  for (const removed of ['codeProvider', 'codeWriters', 'writerFor', 'generateCode', 'askCode', 'codeAsk', 'lastCodeFinish']) {
    assert.equal(removed in host, false, removed + ' is not part of the workflow API')
  }
  host.handleCodeRequest = codeCloud
  const sectionRequest = Object.assign(new SectionInitialRequest(16000, true), {section: task})
  assert.equal((await host.handleCodeRequest(sectionRequest)).metadata.provider, 'cloud-code-v1')
  assert.equal((await host.handleCodeRequest(holeRequest)).holeBodies.size, 0)
  assert.equal(codeScenario(Object.assign(new SectionInitialRequest(100),
    {section: Object.assign(new SectionWriterRequest(), {previous: 'existing section'})})), 'section-refine')
  assert.equal(codeScenario(Object.assign(new SectionInitialRequest(100),
    {section: Object.assign(new SectionWriterRequest(), {appPlan: {screens: []}})})), 'app')
  assert.equal(codeScenario(Object.assign(new SurfaceRequest(100), {world: true})), 'world')
  assert.equal(codeScenario(Object.assign(new ProgramEditRequest(100), {plain: true})), 'program-edit')
  assert.equal(codeScenario(Object.assign(new WidgetInitialRequest(100), {scenario: 'explicit-widget'})), 'explicit-widget')
  host.handleCodeRequest = codeLocal
  assert.equal((await host.handleCodeRequest(holeRequest)).metadata.provider, 'local-code-v1')

  let wire
  const ask = localInferenceServer({base: 'http://127.0.0.1:1234/v1', model: 'test-model'}, async (url, options) => {
    wire = {url, ...options, body: JSON.parse(options.body)}
    return {ok: true, json: async () => ({model: 'test-model', choices: [{message: {content: 'raw'}, finish_reason: 'length'}]})}
  })
  const answer = await ask.complete(chatPrefix('exact system', 'exact user'), new InferenceOptions(12000, true))
  assert.equal(wire.url, 'http://127.0.0.1:1234/v1/chat/completions')
  assert.deepEqual(wire.body.messages, [{role: 'system', content: 'exact system'}, {role: 'user', content: 'exact user'}])
  assert.equal(wire.body.max_tokens, 12000)
  assert.equal(wire.body.truncate_prompt, false)
  assert.equal(wire.body.chat_template_kwargs.enable_thinking, true)
  assert.equal(answer.finishReason, 'length')
  for (const base of ['http://example.com/v1', 'http://secret@localhost/v1', 'http://localhost/v1?key=x']) {
    assert.throws(() => localInferenceServer({base, model: 'test-model'}), /loopback/)
  }
  const controller = new OperationController(); controller.cancel()
  await assert.rejects(ask.complete(chatPrefix('s', 'u'), new InferenceOptions(100), controller), /cancelled/)
  const active = new OperationController()
  const cancelling = localInferenceServer({base: 'http://127.0.0.1:1234/v1', model: 'test-model'}, async (_url, options) => {
    active.cancel(); options.signal.throwIfAborted()
  })
  await assert.rejects(cancelling.complete(chatPrefix('s', 'u'), new InferenceOptions(100), active))
  await assert.rejects(localInferenceServer({base: 'http://127.0.0.1:1234/v1', model: 'test-model'},
    async () => ({ok: false, status: 413})).complete(chatPrefix('s', 'u'), new InferenceOptions(100)), /HTTP 413/)
  console.log('PASS production-only local/cloud render and contract parity, unchanged budgets/thinking/finish reasons, single typed callback injection, transport/cancellation errors; no inference')
})().catch(error => { console.error(error); process.exitCode = 1 })
