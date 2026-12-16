'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {InferenceSuffix} = loadVera('codewriter/inference/InferenceServer')
const {CodeRequestPipelines} = loadVera('codewriter/routing/CodeRequestRouter')
const {CodeRequestRouter} = loadVera('codewriter/routing/CodeRequestRouter')
const {createDefaultRouter} = loadVera('codewriter/routing/implementations/DefaultCodeRequestRouter')
const {createApplicationCodeRequestHandler} = loadVera('codewriter/CodeRequestHandlers')
const {HttpInferenceServer} = loadVera('codewriter/inference/implementations/HttpInferenceServer')
const {OperationController} = loadVera('OperationCancellation')
const operations = {
  SectionInitial: 'section/initial', SectionEdit: 'section/edit', SectionRewrite: 'section/rewrite',
  FunctionBodies: 'function/bodies', FunctionBodiesRepair: 'function/repair',
  ProgramRepair: 'program/repair', Surface: 'program/surface', ProgramEdit: 'program/edit',
  ProgramRewrite: 'program/rewrite', WidgetInitial: 'widget/initial', WidgetRepair: 'widget/repair',
  ConversationTurn: 'conversation/turn', ProgramInitial: 'program/initial'
}
;(async () => {
  const suffix = Object.assign(new InferenceSuffix(), {text: '{"holes":{}}', finishReason: 'stop',
    reasoning: 'private reasoning', toolCalls: [{id: 't', name: 'lookup', arguments: '{}'}],
    inputTokens: 17, outputTokens: 3, cacheHitTokens: 2, prefillMs: 4, thinkMs: 5})
  const calls = []
  const server = {complete: async (prefix, options, cancellation) => { calls.push({prefix, options, cancellation}); return suffix }}
  const owner = new OperationController()
  const router = createDefaultRouter(server, owner)
  const failing = createApplicationCodeRequestHandler(new HttpInferenceServer(async () => { throw Error('offline') }))
  for (const [operation, directory] of Object.entries(operations)) {
    const contract = loadVera('codewriter/routing/CodeRequestRouter')
    const Request = contract[operation + 'Request'], Response = contract[operation + 'Response']
    const request = new Request(100)
    const response = await router.handleCodeRequest(request)
    assert.ok(response instanceof Response, operation + ' response identity')
    assert.equal('holeBodies' in response, operation.startsWith('FunctionBodies'))
    assert.equal('toolCalls' in response, operation === 'ConversationTurn')
    assert.equal('reasoning' in response, operation === 'ConversationTurn')
    assert.equal(response.metadata.inputTokens, 17)
    assert.equal(response.metadata.outputTokens, 3)
    assert.equal(response.metadata.provider, '', 'the router does not stamp or mutate results')
    assert.equal(calls.at(-1).cancellation, owner)
    assert.equal(calls.at(-1).options.maxOutputTokens, 100)
    if (operation === 'ConversationTurn') {
      assert.equal(response.reasoning, 'private reasoning')
      assert.deepEqual(response.toolCalls.map(call => ({id: call.id, name: call.name, arguments: call.arguments})),
        suffix.toolCalls.map(call => ({id: call.id, name: call.name, arguments: call.arguments})))
      assert.notStrictEqual(response.toolCalls, suffix.toolCalls)
    }
    assert.ok(await failing(request) instanceof Response, 'execution failure preserves ' + operation + ' result shape')
  }
  // Configured instances bind their own exact backend and independent slot snapshot.
  const {SectionInitialRequest, SectionInitialResponse} = loadVera('codewriter/routing/CodeRequestRouter')
  const pipelines = new CodeRequestPipelines()
  let selected = []
  pipelines.sectionInitial = {handle: async (request, inference) => { selected.push(inference); return new SectionInitialResponse() }}
  const other = {complete: async () => { throw Error('unused') }}
  const a = new CodeRequestRouter(server, pipelines), b = new CodeRequestRouter(other, pipelines)
  pipelines.sectionInitial = null
  await a.handleCodeRequest(new SectionInitialRequest(10)); await b.handleCodeRequest(new SectionInitialRequest(10))
  assert.deepEqual(selected, [server, other])
  console.log('PASS 13 concrete response identities, operation-only fields, explicit metadata, typed failure outputs and exact server/configuration binding; no inference')
})().catch(error => { console.error(error); process.exitCode = 1 })
