'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {CodeResponse} = loadVera('codewriter/routing/CodeRequestRouter');const {ConversationTurnRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {SectionInitialRequest, SectionInitialResponse} = loadVera('codewriter/routing/CodeRequestRouter');const {SectionEditRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {SectionRewriteRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {SectionRequest} = loadVera('codewriter/routing/CodeRequestRouter')
const {SectionWriterRequest} = loadVera('codewriter/routing/CodeRequestRouter')
const {InferenceOptions, InferenceSuffix, inferencePrompt: chatPrefix} = loadVera('codewriter/inference/InferenceServer')
const {HttpInferenceServer} = loadVera('codewriter/inference/implementations/HttpInferenceServer')
const {CodeRequestPipelines} = loadVera('codewriter/routing/CodeRequestRouter')
const {CodeRequestRouter} = loadVera('codewriter/routing/CodeRequestRouter')
const {createCodeRequestHandler, createApplicationCodeRequestHandler} = loadVera('codewriter/CodeRequestHandlers')
const {SECTION_CONTRACT,phoneRule}=loadVera('codewriter/pipelines/section/SectionRules')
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
  const bindings = Object.assign(new CodeRequestPipelines(), {sectionInitial: {handle: pipeline}})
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
  await assert.rejects(new CodeRequestRouter(server, new CodeRequestPipelines()).handleCodeRequest(request), /Unsupported/)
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
  // Ordered conversation/tool/reasoning data and controls are not flattened into a system/user pair.
  const conversation = Object.assign(new ConversationTurnRequest(1234, true), {
    conversation: {language: '', messages: [{role: 'assistant', content: '', reasoning_content: 'r', tool_calls: [{id: 't'}]},
      {role: 'tool', tool_call_id: 't', content: 'tool result'}], temperature: .7, tools: 'none', uiTool: true, searchTool: true, round: 3}
  })
  await createCodeRequestHandler('conversation', server)(conversation)
  assert.deepEqual(calls.at(-1).prefix.messages, conversation.conversation.messages)
  assert.ok(calls.at(-1).options.tools.length > 0)
  assert.equal(calls.at(-1).options.toolChoice, 'none')
  assert.equal(calls.at(-1).options.observation.index, 3)
  assert.equal(calls.at(-1).options.temperature, .7)
  assert.equal(calls.at(-1).options.thinking, true)
  const fenced = new HttpInferenceServer(async () => ({text: '```vera\ncode\n```', finishReason: 'length'}))
  assert.equal((await createApplicationCodeRequestHandler(fenced)(request)).text, 'code')
  const {writerPipelines}=loadVera('benchmarks/BenchmarkWriters')
  const mixed='Before\n```vera\ncode\n```\nAfter'
  const mixedServer={complete:async()=>Object.assign(new (loadVera('codewriter/inference/InferenceServer').InferenceSuffix)(),{text:mixed})}
  for(const composition of ['default','trained-model']){
    const writer=createCodeRequestHandler('benchmark',mixedServer,undefined,true,writerPipelines(composition))
    assert.equal((await writer(conversation)).text,mixed,'conversation output must remain raw')
  }

  assert.equal((await createCodeRequestHandler('raw', fenced)(request)).text, '```vera\ncode\n```')
  const {createReplacementProgramRouter} = loadVera('codewriter/routing/implementations/ReplacementProgramRouter')
  const {LlamaPrefixInferenceServer} = loadVera('codewriter/inference/implementations/LlamaPrefixInferenceServer')
  const {ProgramEditRequest} = loadVera('codewriter/routing/CodeRequestRouter')
  const {engine, GenerateRequest} = loadVera('LlamaEngine')
  const originalGenerate = engine.completePrefix, originalStop = engine.stop
  let nativeSeen, stopped = 0
  try {
    engine.completePrefix = (...args) => { nativeSeen = args.slice(0, 6); args[6]('piece'); return {text: 'native source', finishReason: 'stop'} }
    engine.stop = () => { stopped++ }
    const nativeInput = Object.assign(new GenerateRequest(), {systemPrompt: 'native system', userPrompt: 'native user',
      grammar: 'grammar', temperature: .4, topP: .8, seed: 17, maxTokens: 789, previousSource: 'old',
      repairByEdit: true, toolsOff: true, uiSelected: ['Text'], uiTool: false})
    const nativeRequest=Object.assign(new ProgramEditRequest(nativeInput.maxTokens),{language:nativeInput.systemPrompt,source:nativeInput.previousSource,change:nativeInput.userPrompt})
    Object.assign(nativeRequest.sampling,{grammar:nativeInput.grammar,temperature:nativeInput.temperature,topP:nativeInput.topP,seed:nativeInput.seed})
    const nativeOwner = new OperationController(), tokens = []
    assert.equal((await createReplacementProgramRouter(new LlamaPrefixInferenceServer(t => tokens.push(t), engine), nativeOwner).handleCodeRequest(nativeRequest)).text, 'native source')
    assert.deepEqual(nativeSeen, [engine.buildPrompt(nativeInput), nativeInput.grammar, nativeInput.maxTokens, nativeInput.temperature, nativeInput.topP, nativeInput.seed])
    assert.deepEqual(tokens, ['piece'])
    nativeOwner.cancel()
    assert.equal(stopped, 0, 'completed inference unsubscribes cancellation')
    await assert.rejects(createReplacementProgramRouter(new LlamaPrefixInferenceServer(() => {}, engine), nativeOwner).handleCodeRequest(nativeRequest), /cancelled/)
  } finally { engine.completePrefix = originalGenerate; engine.stop = originalStop }
  console.log('PASS reusable inference/pipeline contracts, sequential specialization, explicit dispatch/capabilities, cancellation, failure, production rendering and conversation preservation; no inference')
})().catch(error => { console.error(error); process.exitCode = 1 })
