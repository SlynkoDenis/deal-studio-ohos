'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {CodeRequestRouter, CodeWritingStages, SectionInitialRequest, SectionInitialResponse, SectionEditRequest,
  SectionRewriteRequest, SectionWriterRequest} = loadVera('codewriter/routing/CodeRequestRouter')
const {InferenceOptions, InferenceSuffix, inferencePrompt: chatPrefix} = loadVera('codewriter/inference/InferenceServer')
const {HttpInferenceServer} = loadVera('codewriter/inference/implementations/HttpInferenceServer')
const {createCodeRequestHandler, createApplicationCodeRequestHandler} = loadVera('codewriter/CodeRequestHandlers')
const {SECTION_CONTRACT,phoneRule}=loadVera('codewriter/stages/section/SectionRules')
const {ASK_RULE}=loadVera('VeraAsk')
const {OperationController} = loadVera('OperationCancellation')

;(async () => {
  const calls = []
  const server = new HttpInferenceServer(async (prefix, options, cancellation) => {
    calls.push({prefix: structuredClone(prefix), options: structuredClone(options), cancellation})
    return Object.assign(new InferenceSuffix(), {text: 'suffix-' + calls.length, finishReason: 'stop', inputTokens: 7})
  })
  const request = Object.assign(new SectionInitialRequest(6000), {
    section: Object.assign(new SectionWriterRequest(), {language: 'language', prompt: 'task', program: 'integration'})
  })
  // Existing one-call pipelines preserve rendered input, output budgets, thinking and metadata.
  for (const [index,Request] of [SectionInitialRequest, SectionEditRequest, SectionRewriteRequest].entries()) {
    const request = Object.assign(new Request(6000), {section: new SectionWriterRequest()})
    const result = await createCodeRequestHandler('production', server)(request)
    const prefix=calls.at(-1).prefix
    assert.equal(prefix.messages[0].content,request.section.language+SECTION_CONTRACT+phoneRule('')+ASK_RULE)
    const base='Request: '+request.section.prompt+'\n\nThe section must do:\n- '+request.section.needs.join('\n- ')+'\n\nThe program so far, which the section joins (do not repeat it):\n'+request.section.program
    if(index===0)assert.equal(prefix.messages[1].content,base)
    else {
      assert(prefix.messages[1].content.startsWith(base+'\n\nYour section'))
      assert(prefix.messages[1].content.includes(index===1?'Mend your section by edits':'Write the whole section again'))
    }
    assert.equal(calls.at(-1).options.maxOutputTokens, 6000)
    assert.equal(calls.at(-1).options.thinking, false)
    assert.equal(result.metadata.template, 'production-section-prompts-v1')
    assert.equal(result.metadata.outputContract, index===1?'section-edits-or-section-v1':'production-section-v1')
    assert.equal(result.metadata.inputTokens, 7)
  }
  // Same route can use another server; same server can execute different pipelines.
  const pipeline = async (task, inference, cancellation) => {
    const a = await inference.complete(chatPrefix('derive', task.section.prompt), new InferenceOptions(100), cancellation)
    const b = await inference.complete(chatPrefix('implement', a.text), new InferenceOptions(200), cancellation)
    return Object.assign(new SectionInitialResponse(), {text: a.text + ' / ' + b.text, finishReason: b.finishReason})
  }
  const bindings = Object.assign(new CodeWritingStages(), {sectionInitial: {handle: pipeline}})
  const controller = new OperationController()
  const config = {server, pipelines: bindings}
  const ask = new CodeRequestRouter(config.server, config.pipelines, controller).handleCodeRequest
  config.pipelines.sectionInitial = null // The operation retains its selection.
  const before = calls.length
  const result = await ask(request)
  assert.equal(calls.length, before + 2)
  assert.equal(calls.at(-1).prefix.messages[1].content, 'suffix-' + (before + 1))
  assert.equal(calls.at(-1).options.maxOutputTokens, 200)
  assert.equal(calls.at(-1).cancellation, controller)
  assert.equal('provider' in result, false)
  bindings.sectionInitial = {handle: pipeline}
  let otherCalls = 0
  const otherServer = {complete: async () => { otherCalls++; return {text: 'other', finishReason: 'stop'} }}
  assert.equal((await new CodeRequestRouter(otherServer, bindings).handleCodeRequest(request)).text, 'other / other')
  assert.equal(otherCalls, 2)
  // Universal prompt preserves continuation and options across the HTTP executor boundary.
  const continuation = chatPrefix('instructions', 'task', 'function answer(')
  const http = new HttpInferenceServer(async (prompt, options) => {
    assert.strictEqual(prompt, continuation); assert.equal(options.topP, .7)
    return Object.assign(new InferenceSuffix(), {text: ') {}'})
  })
  assert.equal((await http.complete(continuation, Object.assign(new InferenceOptions(20), {topP: .7}))).text, ') {}')
  await assert.rejects(server.complete({kind:'text',text:'old',messages:[]}, new InferenceOptions(20)), /ordered messages/)
  await assert.rejects(server.complete(chatPrefix('s', 'u'), new InferenceOptions(0)), /allowance/)
  await assert.rejects(new CodeRequestRouter(server, new CodeWritingStages()).handleCodeRequest(request), /Unsupported/)
  // Scenario labels are diagnostics, not a way to select another route.
  request.scenario = 'widget'
  await ask(request)
  // Canceled first inference prevents the second inference and final publication.
  const cancel = new OperationController(); let attempted = 0
  const cancelling = new HttpInferenceServer(async () => { attempted++; cancel.cancel(); return new InferenceSuffix() })
  await assert.rejects(new CodeRequestRouter(cancelling, bindings, cancel).handleCodeRequest(request), /cancelled/)
  assert.equal(attempted, 1)
  controller.cancel()
  const previous = calls.length
  await assert.rejects(ask(request), /cancelled/)
  assert.equal(calls.length, previous)
  const failed = new HttpInferenceServer(async () => { throw Error('HTTP failure') })
  await assert.rejects(createCodeRequestHandler('failed', failed)(request), /HTTP failure/)
  const fenced = new HttpInferenceServer(async () => ({text: '```vera\ncode\n```', finishReason: 'length'}))
  assert.equal((await createApplicationCodeRequestHandler(fenced)(request)).text, 'code')

  const {TrainedGenerationInference} = loadVera('harness/TrainedGenerationInference')
  const {LOCAL_MODEL} = loadVera('LocalModelConfig')
  const {GenerationToolBox} = loadVera('harness/GenerationToolBox')
  const toolbox = new GenerationToolBox(true, ['Timer'])
  assert.deepEqual(toolbox.declarations(false, true).map(tool => tool.function.name), ['find_ui_component', 'web_search'])
  const search = {id: 'web', name: 'web_search', arguments: '{"query":"  ","need":"generation progress"}'}
  const progress = []
  const report = value => progress.push(value)
  assert.equal(await toolbox.execute(search, 1, undefined, report, undefined, 'chat'), 'Search failed: empty query.')
  const stop = new OperationController()
  await assert.rejects(toolbox.execute(search, 1, stop, value => { report(value); stop.cancel() }), {name: 'OperationCancelledError'})
  assert.deepEqual(progress, ['', 'generation progress'])
  const prompt = chatPrefix('BASE LANGUAGE\nKeep these rules', 'Write a program')
  prompt.messages.push({role: 'assistant', content: '', reasoning_content: 'r', tool_calls: [{id: 't'}]},
    {role: 'tool', tool_call_id: 't', content: 'tool result'})
  const options = Object.assign(new InferenceOptions(1234, true), {temperature: .7, tools: toolbox.declarations(true, true), toolChoice: 'none'})
  options.observation.index = 3
  const original = structuredClone({prompt, options})
  const owner = new OperationController(), seen = []
  const suffix = Object.assign(new InferenceSuffix(), {text: 'Before\n```vera\ncode\n```\nAfter', reasoning: 'reason',
    toolCalls: [{id: 't', name: 'lookup', arguments: '{}'}], finishReason: 'tool_calls', inputTokens: 7})
  const rawServer = new HttpInferenceServer(async (prompt, options, cancellation) => {
    assert.strictEqual(cancellation, owner)
    seen.push(structuredClone({prompt, options}))
    return suffix
  })
  const trained = new TrainedGenerationInference(rawServer, 'BASE LANGUAGE', LOCAL_MODEL)
  assert.strictEqual(await trained.complete(prompt, options, owner), suffix, 'executor preserves the raw suffix')
  const expected = structuredClone(original)
  expected.prompt.messages[0].content = 'Keep these rules'
  expected.options.thinking = false
  expected.options.modelAdapter = ''
  assert.deepEqual(seen.at(-1), expected, 'preserve ordered assistant reasoning and tool data, declarations, and controls')
  assert.deepEqual(structuredClone({prompt, options}), original, 'executor transform cannot mutate its caller input')
  const beforeInvalid = seen.length
  await assert.rejects(rawServer.complete({...prompt, messages: [{content: 'missing role'}]}, options, owner), /Invalid inference message/)
  await assert.rejects(rawServer.complete(prompt, new InferenceOptions(0), owner), /allowance/)
  owner.cancel()
  await assert.rejects(async () => trained.complete(prompt, options, owner), /cancelled/)
  assert.equal(seen.length, beforeInvalid, 'invalid and cancelled requests never reach inference')

  assert.equal((await createCodeRequestHandler('raw', fenced)(request)).text, '```vera\ncode\n```')
  console.log('PASS reusable inference/pipeline contracts, sequential specialization, explicit dispatch/capabilities, cancellation, failure, production rendering and raw executor preservation; no inference')
})().catch(error => { console.error(error); process.exitCode = 1 })
