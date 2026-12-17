// The on-device model with a stand-in for libllama.so: DealerBridge serves it as a provider through the OHOS transport,
// renders the Qwen prompts the model was trained on, and streams text, tool calls and usage back to Dealer as SSE. Tool
// calls aren't shown as text, requests run one at a time, and a cancelled one stops or never starts. No network, no model.
'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const rawfile = name => fs.readFileSync(path.join(__dirname, '../../entry/src/main/resources/rawfile', name), 'utf8')

const native = {
  replies: [],     // what the next requests answer: {text, finish?, error?}
  prompts: [],     // the prompts they were given
  params: [],
  active: 0,
  maxActive: 0,
  stopped: 0,
  stopFlag: false,
  inits: 0,
  initConfig: null,
  llamaChatInit: async configJson => { native.inits++; native.initConfig = JSON.parse(configJson); return true },
  llamaChatStop: () => { native.stopped++; native.stopFlag = true },
  frees: 0,
  llamaChatFree: () => { native.frees++ },
  llamaChatRun: async (paramsJson, onPiece) => {
    const params = JSON.parse(paramsJson)
    native.prompts.push(params.prompt)
    native.params.push(params)
    native.active++
    native.maxActive = Math.max(native.maxActive, native.active)
    native.stopFlag = false
    const reply = native.replies.shift() || {text: ''}
    let text = ''
    try {
      reply.onStart?.()
      for (let i = 0; i < reply.text.length; i += 3) {
        await new Promise(r => setTimeout(r, reply.slow ? 2 : 0))
        if (native.stopFlag) {
          return {text, finish: 'cancelled', error: '', inputTokens: 10, cachedTokens: 0, outputTokens: i, prefillMs: 1, decodeMs: 1}
        }
        const piece = reply.text.substring(i, i + 3)
        text += piece
        onPiece(piece)
      }
      return {text, finish: reply.finish || 'stop', error: reply.error || '', inputTokens: 100, cachedTokens: 40,
        outputTokens: 7, prefillMs: 5, decodeMs: 6}
    } finally {
      native.active--
    }
  }
}
// The download tasks made, for the last case.
const downloads = {push() {}}
globalThis.__veraModules = {
  '@kit.BasicServicesKit': {request: {downloadFile: async (_context, config) => {
    const task = {config, on_: {}, deleted: false, on(event, cb) { task.on_[event] = cb }, delete: async () => { task.deleted = true; return true }}
    downloads.push(task)
    return task
  }}},
  'libllama.so': {default: native},
  // The model's files are "there" and whole, at the sizes local-model.json gives.
  '@kit.CoreFileKit': {fileIo: {statSync: file => {
    const m = modelConfig.LOCAL_MODEL, a = m.adapters.find(x => String(file).endsWith('/' + x.file))
    return {size: a ? a.bytes : m.bytes}
  }, mkdirSync() {}, unlinkSync() {}}},
  // The cloud's stream is decoded as the phone decodes it (the plan's request, below).
  '@kit.ArkTS': {util: {generateRandomUUID: require('node:crypto').randomUUID, TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s) } }, TextDecoder: {create: () => { const d = new TextDecoder(); return {decodeToString: (bytes, o) => d.decode(bytes, o)} }}}},
}

const {loadVera} = require('./source-loader')
const {tempDealerDir, finish} = require('./dealer-addon')
const {dealer, DealerStep, DealerWatch} = loadVera('DealerBridge')
dealer.init(tempDealerDir())
const {settings} = loadVera('SettingsStore')
const local = loadVera('LocalModel')
// The model the phone uses is the one rawfile/local-model.json describes, read as EntryAbility reads it.
const modelConfig = loadVera('LocalModelConfig')
assert.equal(modelConfig.useLocalModelConfig(rawfile('local-model.json')), '', 'the bundled description is one the code takes')
const {extractSketch, extractTemplateAnswer, generateProgram, getSideCalls} = loadVera('VeraGeneration')
const {deepseek} = loadVera('DeepSeekEngine')
const {OperationController} = loadVera('OperationCancellation')
const ask = loadVera('VeraAsk')
dealer.defineTools([{type: 'function', function: {name: 'web_search',
  parameters: {type: 'object', properties: {query: {type: 'string'}}, required: ['query']}}}])

// The setting itself: on, no key is needed, the cloud's dialect is not spoken, the cloud model is still known.
settings.model = 'deepseek-flash'
settings.baseUrl = 'https://api.deepseek.com'
settings.apiKey = ''
settings.loaded = true
settings.root = ''
assert.equal(settings.hasApiKey(), false)
settings.localModel = '1'
assert.equal(settings.useLocalModel(), true)
assert.equal(settings.hasApiKey(), true, 'a change needs no cloud key')
assert.equal(settings.hasCloudKey(), false, 'a new screen\'s plan does')
assert.equal(settings.isDeepSeek(), false, 'no thinking fields for the model on the phone')
assert.equal(settings.getModel(), 'vera-v2-qwen3.5-0.8b-base')
assert.equal(settings.getCloudModel(), 'deepseek-flash')
assert.equal(settings.providerLabel(), 'On-device')
local.initLocalModel('/data/files')

const run = async () => {
  // A side call through VeraGeneration and Dealer uses the local transport and Qwen template.
  native.replies.push({text: '{"holes": {"a": "return 1;"}}'})
  const answer = await extractTemplateAnswer('SYS', 'USER', 300, 'Holes')
  assert.equal(answer.text, '{"holes": {"a": "return 1;"}}')
  assert.equal(answer.finishReason, 'stop')
  assert.equal(native.prompts.at(-1), '<|im_start|>system\nSYS<|im_end|>\n<|im_start|>user\nUSER<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n',
    'Qwen3.5\'s template, thinking off')
  assert.equal(native.params.at(-1).max_tokens, 300)
  assert.equal(native.params.at(-1).temperature, 0.2)
  assert.equal(native.inits, 1, 'the model is loaded once')
  console.log('local-model: a VeraGeneration side call is answered on the phone')
  console.log('local-model: a DeepSeekEngine side call is answered on the phone')
  {
    const {ProgramEditRequest}=loadVera('codewriter/routing/CodeRequestRouter')
    const {LlamaChatInferenceServer}=loadVera('codewriter/inference/implementations/LlamaChatInferenceServer')
    const {InferenceOptions,inferencePrompt}=loadVera('codewriter/inference/InferenceServer')
    const req=new ProgramEditRequest(300,true)
    req.language='LANGUAGE';req.source='class AppState { count: number; }';req.prompt='counter';req.change='increase count (repair this error)';req.plain=true
    native.replies.push({text:'<cannot>not available</cannot>'})
    const result=await deepseek.codeRequestHandler()(req)
    assert.equal(result.text,'<cannot>not available</cannot>')
    assert.equal(native.params.at(-1).adapter,'refine')
    assert.ok(native.prompts.at(-1).includes('You change a VERA-L program as the person asks.'))
    assert.ok(!native.prompts.at(-1).includes('\nLANGUAGE'))
    assert.equal(result.metadata.provider,'local-code-v2')
    assert.equal(result.metadata.inputTokens,100)
    assert.equal(deepseek.getSideCalls().at(-1).onPhone,true)
    const {ProgramInitialRequest}=loadVera('codewriter/routing/CodeRequestRouter')
    const initial=new ProgramInitialRequest(300,true)
    initial.prompt='The change asked for now: repair this error'
    native.replies.push({text:'candidate'})
    await deepseek.codeRequestHandler()(initial)
    assert.equal(native.params.at(-1).adapter,'','typed initial operation does not select a LoRA from prompt wording')
    const {ConversationTurnRequest}=loadVera('codewriter/routing/CodeRequestRouter')
    const conversation=new ConversationTurnRequest(200)
    conversation.conversation.language='BASE LANGUAGE'
    conversation.conversation.messages=[{role:'system',content:'BASE LANGUAGE\nOwn rules'},{role:'user',content:'write a program'}]
    native.replies.push({text:'candidate'})
    await deepseek.codeRequestHandler()(conversation)
    assert.ok(native.prompts.at(-1).includes('system\nOwn rules'))
    assert.ok(!native.prompts.at(-1).includes('BASE LANGUAGE'))
    const {GenerateRequest}=loadVera('LlamaEngine')
    const generation=new GenerateRequest()
    generation.baseLanguage='BASE LANGUAGE'
    generation.systemPrompt='BASE LANGUAGE\nKeep widget and screen instructions'
    generation.userPrompt='write a program'
    generation.toolsOff=true;generation.maxTokens=30
    native.replies.push({text:'candidate'})
    await deepseek.runCodeWorkflow(generation,()=>{})
    assert.ok(native.prompts.at(-1).includes('Keep widget and screen instructions'),native.prompts.at(-1))
    assert.ok(!native.prompts.at(-1).includes('BASE LANGUAGE'))
    const opts=new InferenceOptions(25);opts.modelAdapter='repair'
    const prompt=inferencePrompt('ALREADY PREPARED','repair request')
    native.replies.push({text:'candidate'})
    const nativeSuffix=await new LlamaChatInferenceServer().complete(prompt,opts)
    let hostBody
    const host=require('./trained-local-inference').trainedLocalInference({endpoint:'http://127.0.0.1:1/v1',contextTokens:16384,adapters:{refine:0,repair:1},
      post:async(url,body)=>{if(url.endsWith('/tokenize')){assert.equal(body.content,native.prompts.at(-1));return {tokens:[1,2]}}hostBody=body;return {content:'candidate',stop_type:'eos',tokens_evaluated:100,tokens_predicted:7,tokens_cached:40,timings:{prompt_ms:5,predicted_ms:6}}}})
    assert.deepEqual(await host.complete(prompt,opts),nativeSuffix)
    assert.deepEqual(hostBody.lora,[{id:0,scale:0},{id:1,scale:1}])
    const stray='<tool_call>\n<function=web_search>\n<parameter=query>\nrate\n</parameter>\n</function>\n</tool_call>'
    native.replies.push({text:stray})
    const noTools=new InferenceOptions(100)
    const nativeStray=await new LlamaChatInferenceServer().complete(prompt,noTools)
    assert.equal(nativeStray.toolCalls.length,0)
    assert.equal(nativeStray.text,stray)
    const hostStray=require('./trained-local-inference').trainedLocalInference({endpoint:'http://127.0.0.1:1/v1',contextTokens:16384,adapters:{refine:0,repair:1},
      post:async(url,body)=>url.endsWith('/tokenize')?{tokens:[1,2]}:{content:stray,stop_type:'eos'}})
    const hostNoTools=await hostStray.complete(prompt,noTools)
    assert.equal(hostNoTools.toolCalls.length,0)
    assert.equal(hostNoTools.text,stray)
  }
  console.log('local-model: typed local pipeline and native/host inference framing and adapter parity')


  // A reply that runs out of tokens says so, as the cloud's does.
  native.replies.push({text: 'partial', finish: 'length'})
  const cut = await extractTemplateAnswer('SYS', 'USER', 5, 'Holes')
  assert.equal(cut.finishReason, 'length')

  // A streaming request with tools goes through the local provider's SSE stream: text streams, the call runs as a tool.
  {
    let shown = '', started = [], called = []
    native.replies.push({text: 'Let me look.\n\n<tool_call>\n<function=web_search>\n<parameter=query>\nrate\n</parameter>\n</function>\n</tool_call>'})
    const watch = new DealerWatch()
    watch.onText = piece => { shown += piece }
    watch.onToolStarted = name => started.push(name)
    const session = dealer.session('gen', watch)
    try {
      session.system('S')
      session.user('U')
      const step = Object.assign(new DealerStep(), {maxTokens: 300, temperature: 0.2, tools: ['web_search']})
      const reply = await session.step(step, async (name, args) => {
        called.push([name, args])
        return 'rate result'
      })
      assert.ok(native.prompts.at(-1).includes('# Tools'), 'the tools are in the prompt')
      assert.equal(shown, 'Let me look.\n\n')
      assert.deepEqual(started, ['web_search'])
      assert.deepEqual(called, [['web_search', {query: 'rate'}]])
      assert.deepEqual([reply.calls, reply.finishReason, reply.complete], [1, 'tool_calls', false])
      assert.equal(reply.text, 'Let me look.\n\n')
      assert.deepEqual([reply.inputTokens, reply.outputTokens, reply.cachedTokens], [100, 7, 40])
    } finally { session.close() }
  }
  // The same with tool_choice none (the forced last round): a call written anyway is dropped and its text stays the answer.
  {
    let shown = ''
    const raw = '<tool_call>\n<function=web_search>\n</function>\n</tool_call>'
    native.replies.push({text: raw})
    const watch = new DealerWatch()
    watch.onText = piece => { shown += piece }
    const session = dealer.session('gen', watch)
    try {
      session.system('S')
      session.user('U')
      const step = Object.assign(new DealerStep(), {maxTokens: 300, temperature: 0.2,
        tools: ['web_search'], toolChoice: 'none'})
      let calls = 0
      const reply = await session.step(step, async () => { calls++; return 'unused' })
      assert.equal(reply.calls, 0)
      assert.equal(calls, 0)
      assert.equal(reply.finishReason, 'stop')
      assert.equal(reply.complete, true)
      assert.equal(shown, raw, 'its text stays the answer')
    } finally { session.close() }
  }
  // Cut by the limit inside a parameter: no tool round with an argument the model never finished; it stays 'length'.
  {
    let shown = '', started = []
    const raw = 'Let me look.\n\n<tool_call>\n<function=web_search>\n<parameter=query>\nMercedes'
    native.replies.push({text: raw, finish: 'length'})
    const watch = new DealerWatch()
    watch.onText = piece => { shown += piece }
    watch.onToolStarted = name => started.push(name)
    const session = dealer.session('gen', watch)
    try {
      session.system('S')
      session.user('U')
      const step = Object.assign(new DealerStep(), {maxTokens: 300, temperature: 0.2, tools: ['web_search']})
      let calls = 0
      const reply = await session.step(step, async () => { calls++; return 'unused' })
      assert.equal(reply.calls, 0)
      assert.equal(calls, 0)
      assert.equal(reply.finishReason, 'length')
      assert.equal(shown, raw)
      assert.deepEqual(started, [])
    } finally { session.close() }
  }
  console.log('local-model: tool calls are read out of the reply and never shown as text')

  // VeraAsk gets its answer through the same local transport.
  {
    native.replies.push({text: 'Three ideas.'})
    const text = await ask.askText(new Map([['prompt', 'Give me ideas'], ['maxWords', '20']]))
    assert.equal(text, 'Three ideas.')
    assert.ok(native.prompts.at(-1).includes('Give me ideas'))
  }
  console.log('local-model: VeraAsk is answered on the phone')

  // Requests at once run one after another, in order.
  {
    native.maxActive = 0
    native.replies.push({text: 'first reply'}, {text: 'second reply'}, {text: 'third reply'})
    const got = await Promise.all([1, 2, 3].map(i => local.localChat({messages: [{role: 'user', content: 'q' + i}]}, () => {})))
    assert.deepEqual(got.map(c => c.content), ['first reply', 'second reply', 'third reply'])
    assert.equal(native.maxActive, 1, 'never two at once')
  }
  console.log('local-model: requests queue and run one at a time')

  // Cancel a request through Dealer once llama has started it, and cancel a second request still in the local queue.
  {
    const running = new OperationController()
    const waiting = new OperationController()
    const cancelled = {name: 'OperationCancelledError'}
    const before = native.prompts.length
    const stops = native.stopped
    let queued
    native.replies.push({text: 'not written', onStart() {
      queued = assert.rejects(local.localChat({messages: [{role: 'user', content: 'queued'}]}, () => {}, waiting), cancelled)
      waiting.cancel()
      running.cancel()
    }})
    await assert.rejects(extractTemplateAnswer('SYS', 'USER', 50, 'Holes', false, running), cancelled)
    await queued
    assert.equal(native.stopped, stops + 1, 'cancellation reached llama')
    assert.equal(native.prompts.length, before + 1, 'the waiting request never started')
    native.replies.push({text: 'after'})
    const after = await local.localChat({messages: [{role: 'user', content: 'again'}]}, () => {})
    assert.equal(after.content, 'after', 'the queue goes on after a cancel')
  }
  console.log('local-model: cancellation through Dealer stops llama and a cancelled queued request never starts')

  // The language is cut out of a hole writer's system prompt, as the training data had it (LocalPrompt.ets).
  {
    const lp = loadVera('LocalPrompt')
    const L = 'LANG head\nUI constructors (all return ui.View):\n  ui.Column\nClock -- time.\nLANG tail'
    assert.equal(lp.localSystem(L + '\n\nNow you do not write a whole program.', 'Request: x', [L]), 'Now you do not write a whole program.')
    assert.equal(lp.localSystem(L, 'The program: ...\nAdd a button', [L]), lp.EDIT_SYSTEM)
    assert.equal(lp.localSystem(L, 'The program: ...\nWrite the whole program again with the change made', [L]), lp.REWRITE_SYSTEM)
    assert.equal(lp.localSystem(L, 'x is your previous attempt and it failed validation', [L]), lp.EDIT_SYSTEM)
    assert.equal(lp.localSystem('LANG head\nUI constructors (all return ui.View):\n  card parts\nClock -- time.\nLANG tail', 'The program:', [L]),
      'UI constructors (all return ui.View):\n  card parts', 'a widget writer keeps the card part')
    assert.equal(lp.localSystem('You turn a request into a JSON plan', 'Tip calculator', [L]), 'You turn a request into a JSON plan')
    lp.noteLocalLanguage(L)
    native.replies.push({text: '<classes>\n</classes>'})
    await local.localChat({messages: [{role: 'system', content: L + '\n\nNow you do not write a whole program.'}, {role: 'user', content: 'Request: x'}]}, () => {})
    assert.ok(native.prompts.at(-1).startsWith('<|im_start|>system\nNow you do not write a whole program.<|im_end|>'), 'the model is sent the cut prompt')
  }
  // Whether a request starts something, changes it or mends it, which is what its adapter is chosen by.
  {
    const lp = loadVera('LocalPrompt')
    const repair = lp.describeRequest('Now you do not write a whole program.', 'Request: x\n\nIt failed:\n12:3 E1001 unknown name foo\n\nMend your section by edits')
    assert.deepEqual([repair.turn, repair.problem], ['repair', '12:3 E1001 unknown name foo'])
    const edit = lp.describeRequest(lp.EDIT_SYSTEM, 'The program:\n...\nThe change asked for now: bigger title')
    assert.deepEqual([edit.turn, edit.problem], ['refine', ''])
    const holes = lp.describeRequest('You write the bodies of small functions for a program', 'x\nCompiler errors: [{"hole": "a"}]\n')
    assert.deepEqual([holes.turn, holes.problem], ['repair', '[{"hole": "a"}]'])
    assert.equal(lp.describeRequest('You turn a request for a small phone app into a JSON plan', 'Tip calculator').turn, 'first')
  }
  console.log('local-model: the language is cut out as in the training data')

  // The plan is the cloud's even while the phone answers the rest: never trained on, it looped and did not parse there.
  {
    const sent = []
    globalThis.__veraHttp = () => {
      const listeners = {}
      return {
        on(event, cb) { listeners[event] = cb },
        off() {},
        destroy() {},
        requestInStream(url, options) {
          sent.push({url, body: JSON.parse(options.extraData), auth: options.header.authorization})
          const chunk = s => new TextEncoder().encode(s).buffer
          listeners.dataReceive(chunk(require('./http-fixture').said('{"title": "Tips"}', {prompt_tokens: 9, completion_tokens: 4})))
          return Promise.resolve(200)
        }
      }
    }
    const before = native.prompts.length
    const owner = new OperationController()
    settings.apiKey = ''
    assert.equal(await extractSketch('PLAN SYSTEM', 'Tip calculator', undefined, false, owner), null, 'no cloud key: no plan')
    settings.apiKey = 'sk-test'
    const plan = await extractSketch('PLAN SYSTEM', 'Tip calculator', undefined, false, owner)
    assert.equal(plan, '{"title": "Tips"}')
    assert.equal(native.prompts.length, before, 'the phone model was not asked for the plan')
    assert.equal(sent.length, 1)
    assert.ok(sent[0].url.startsWith('https://api.deepseek.com'))
    assert.equal(sent[0].body.model, 'deepseek-flash', 'the cloud model, not the phone one')
    assert.equal(sent[0].body.reasoning_effort, 'none', 'the cloud dialect disables thinking')
    assert.equal(sent[0].auth, 'Bearer sk-test')
    // ...and the next hole is the phone's again.
    native.replies.push({text: '{"holes": {}}'})
    await extractTemplateAnswer('SYS', 'USER', 100, 'Holes', false, owner)
    assert.equal(native.prompts.length, before + 1)
    assert.equal(sent.length, 1)
    // Each call is put down to whoever answered it, so the run is priced and named per call, not by the switch (PR #70 review).
    const calls = getSideCalls(owner).map(c => [c.purpose, c.model, c.onPhone, c.ok])
    assert.deepEqual(calls, [['Plan of needs', 'deepseek-flash', false, false], ['Plan of needs', 'deepseek-flash', false, true], ['Holes', 'vera-v2-qwen3.5-0.8b-base', true, true]])

    const {GenerateRequest} = loadVera('LlamaEngine')
    const request = Object.assign(new GenerateRequest(), {systemPrompt: 'App generation', userPrompt: 'Generate the counter'})
    settings.localModel = ''
    const cloud = await generateProgram(request, () => {}, undefined, owner)
    assert.equal(cloud.text, '{"title": "Tips"}')
    assert.equal(sent.at(-1).body.model, 'deepseek-flash')
    assert.equal(sent.at(-1).body.messages.at(-1).content, request.userPrompt)
    settings.localModel = '1'
    native.replies.push({text: 'function init(): number { return 7; }'})
    const onDevice = await generateProgram(request, () => {}, undefined, owner)
    assert.equal(onDevice.text, 'function init(): number { return 7; }')
    assert.deepEqual([onDevice.inputTokens, onDevice.outputTokens, onDevice.cacheHitTokens, onDevice.finishReason], [100, 7, 40, 'stop'])
    assert.match(native.prompts.at(-1), /Generate the counter/)
    assert.equal(sent.length, 2, 'switching back to the phone must not send another cloud request')
    settings.apiKey = ''
    delete globalThis.__veraHttp
  }
  console.log('local-model: the plan goes to the cloud, the rest stays on the phone')

  // A failed local stream becomes Dealer's error, with the model's reason.
  native.replies.push({text: '', finish: 'error', error: 'on-device failure'})
  await assert.rejects(dealer.ask('template', 'S', 'U', Object.assign(new DealerStep(), {maxTokens: 50}),
    new DealerWatch()), /on-device failure/)
  // A request the model refuses (over its context) fails with its reason.
  native.replies.push({text: '', finish: 'error', error: 'the request is 20000 tokens, the model\'s context 16384'})
  await assert.rejects(local.localChat({messages: [{role: 'user', content: 'big'}]}, () => {}), /20000 tokens/)
  // Which adapter answers: a change of what exists, what failed, neither; and only one the release has.
  {
    const {adapterFor} = local, {LOCAL_MODEL} = modelConfig
    const ask = user => [{role: 'system', content: 'You change a VERA-L program as the person asks.'}, {role: 'user', content: user}]
    const both = [{name: 'refine'}, {name: 'repair'}]
    const change = ask('The program:\nx\n\nThe change asked for now: Rename it'), broken = ask('The change: Rename it\n\nfailed validation:\n3:1 E2019 no\n\nRepair the failed source')
    assert.equal(adapterFor(change, both), 'refine')
    assert.equal(adapterFor(broken, both), 'repair')
    assert.equal(adapterFor(ask('Add a section'), both), '')
    assert.equal(adapterFor(change, []), '', 'a release without adapters')
    assert.equal(adapterFor(broken, [{name: 'refine'}]), '', 'one without this one')
    const n = native.params.length
    native.replies.push({text: 'ok'})
    await local.localChat({messages: change}, () => {})
    assert.equal(native.params[n].adapter, 'refine', 'the release the phone uses (VERA v2) has both: a change goes to refine')
    assert.deepEqual(LOCAL_MODEL.adapters.map(x => [x.name, x.file]), [['refine', LOCAL_MODEL.name + '-refine.gguf'], ['repair', LOCAL_MODEL.name + '-repair.gguf']])
    assert.equal(native.initConfig.n_ctx, LOCAL_MODEL.nCtx, 'loaded with the context local-model.json gives')
    assert.ok(native.initConfig.model_path.endsWith('/models/' + LOCAL_MODEL.name + '.gguf'))
    assert.ok(native.initConfig.refine_path.endsWith('/models/' + LOCAL_MODEL.name + '-refine.gguf'))
  }
  console.log('local-model: a change and a repair are sent to their adapters')
  // A <think> block written anyway is neither shown nor part of the answer, with calls or without.
  {
    const shownOf = async text => {
      let shown = ''
      native.replies.push({text})
      const c = await local.localChat({messages: [{role: 'user', content: 'q'}]}, p => { shown += p })
      return [shown, c.content]
    }
    assert.deepEqual(await shownOf('<think>\n\n</think>\n\nhello there'), ['hello there', 'hello there'])
    assert.deepEqual(await shownOf('\n<think>abc</think>{"a": 1}'), ['{"a": 1}', '{"a": 1}'])
    assert.deepEqual(await shownOf('<thin ice'), ['<thin ice', '<thin ice'])
    assert.deepEqual(await shownOf('  plain'), ['  plain', '  plain'])
    assert.deepEqual(await shownOf('<think>never closed'), ['<think>never closed', '<think>never closed'])
    assert.deepEqual(await shownOf('a </think> b'), ['a </think> b', 'a </think> b'])
  }
  console.log('local-model: a think block is not shown')

  // Switched off, its memory is let go once what was asked is written; switched on again meanwhile, it is kept; and it loads again.
  {
    native.replies.push({text: 'w'.repeat(60), slow: true})
    const inits = native.inits
    const last = local.localChat({messages: [{role: 'user', content: 'last'}]}, () => {})
    await local.releaseLocalModel()
    assert.equal(native.frees, 0, 'on: kept')
    settings.localModel = ''
    const freed = local.releaseLocalModel()
    await last
    await freed
    assert.equal(native.frees, 1)
    await local.releaseLocalModel()
    assert.equal(native.frees, 1, 'nothing to let go twice')
    settings.localModel = '1'
    native.replies.push({text: 'again'})
    await local.localChat({messages: [{role: 'user', content: 'q'}]}, () => {})
    assert.equal(native.inits, inits + 1, 'loaded anew')
  }
  console.log('local-model: switched off, the memory is let go')

  // A release is asked as it was trained: data v1's form without signatures, data v2's with them (VERA v2, the one the phone uses).
  {
    const {localRequest} = loadVera('LocalRequest')
    const S = loadVera('LocalSignatures')
    const lp = loadVera('LocalPrompt')
    const messages = [{role: 'system', content: lp.EDIT_SYSTEM}, {role: 'user', content: 'The program:\nx\n\nThe change asked for now: add a button to edit an entry'}]
    S.setRequestIndexText('{"version":"v","names":["ui.Button"],"requests":[["let me edit an entry",[0]]]}')
    assert.equal(modelConfig.LOCAL_MODEL.requestsV2, true)
    assert.equal(modelConfig.LOCAL_MODEL.requestIndex, JSON.parse(rawfile('local-requests.json')).version,
      'trained with the request index this build ships')
    const v1 = JSON.parse(rawfile('local-model.json'))
    delete v1.requestsV2; delete v1.requestIndex
    assert.equal(modelConfig.parseLocalModelConfig(JSON.stringify(v1)).requestsV2, false, 'a model trained on data v1 says nothing')
    assert.equal(localRequest(messages, false)[1].content, messages[1].content)
    assert.ok(localRequest(messages, true)[1].content.includes('ui.Button('))
    S.setRequestIndex(null)
  }
  console.log('local-model: the release decides the form of its requests')

  // A download that ends in no 'complete' and no 'fail' is given up and can be asked for again.
  {
    const tasks = []
    const fsStub = globalThis.__veraModules['@kit.CoreFileKit'].fileIo
    const statSync = fsStub.statSync
    fsStub.statSync = () => { throw Error('absent') }
    downloads.push = t => { tasks.push(t) }
    local.setDownloadStallMs(30)
    assert.equal(await local.downloadLocalModel({}, () => {}), false, 'nothing came')
    assert.equal(tasks.length, 1)
    assert.equal(tasks[0].config.enableMetered, false)
    assert.ok(tasks[0].deleted, 'the task is not left running')
    const removed = local.downloadLocalModel({}, () => {})
    await new Promise(r => setTimeout(r, 5))
    tasks[1].on_.remove()
    assert.equal(await removed, false)
    assert.ok(/was removed/.test(local.localModelStatus()))
    const paused = local.downloadLocalModel({}, () => {})
    await new Promise(r => setTimeout(r, 5))
    tasks[2].on_.pause()
    assert.equal(await paused, false)
    assert.ok(/paused/.test(local.localModelStatus()))
    local.setDownloadStallMs(local.DOWNLOAD_STALL_MS)
    fsStub.statSync = statSync
  }
  console.log('local-model: a stalled download is given up')

  // The description: every value the code cannot use is refused whole, naming it, and the phone then has no model and says why.
  {
    const good = rawfile('local-model.json')
    const m = modelConfig.parseLocalModelConfig(good)
    assert.deepEqual([m.name, m.template, m.nCtx, m.rewrites, m.adapters.length], ['vera-v2-qwen3.5-0.8b-base', 'qwen3.5', 16384, false, 2])
    const bad = (change, why) => {
      const o = JSON.parse(good)
      change(o)
      assert.throws(() => modelConfig.parseLocalModelConfig(JSON.stringify(o)), why)
    }
    bad(o => { o.template = 'llama3' }, /template "llama3" is not one of qwen2.5, qwen3.5/)
    bad(o => { o.files.style = o.files.refine }, /files has "style": the adapters are refine, repair/)
    bad(o => { delete o.files.base }, /files.base is missing/)
    bad(o => { o.files.base.url = 'http://example.com/m.gguf' }, /files.base.url must be https/)
    bad(o => { o.files.refine.sha256 = 'AB' }, /files.refine.sha256 must be 64 lowercase hex digits/)
    bad(o => { o.files.repair.bytes = 0 }, /files.repair.bytes must be a positive whole number/)
    bad(o => { o.nctx = 8192 }, /unknown field "nctx"/)
    bad(o => { delete o.nCtx }, /nCtx must be a positive whole number/)
    bad(o => { o.name = '../model' }, /name may hold only/)
    bad(o => { delete o.requestIndex }, /requestIndex must be a non-empty string/)
    bad(o => { o.requestsV2 = false }, /requestIndex is for a model with requestsV2/)
    bad(o => { o.rewrites = 'yes' }, /rewrites must be true or false/)
    assert.throws(() => modelConfig.parseLocalModelConfig('{'), /not JSON/)
    const adapterless = JSON.parse(good)
    delete adapterless.files.refine; delete adapterless.files.repair
    assert.deepEqual(modelConfig.parseLocalModelConfig(JSON.stringify(adapterless)).adapters, [], 'the model alone answers everything')

    assert.match(modelConfig.useLocalModelConfig('{"name": "x"}'), /^local-model.json: /)
    assert.equal(modelConfig.LOCAL_MODEL.name, '')
    assert.equal(local.localModelPresent(), false)
    assert.equal(settings.getModel(), '')
    let said = ''
    assert.equal(await local.downloadLocalModel({}, s => { said = s }), false)
    assert.match(said, /^No on-device model: local-model.json: /)
    assert.equal(modelConfig.useLocalModelConfig(good), '')
    assert.equal(modelConfig.localModelConfigError(), '')
    assert.equal(settings.getModel(), 'vera-v2-qwen3.5-0.8b-base')
  }
  console.log('local-model: the model is the one local-model.json describes, and only one the code can use')
  console.log('local-model: all cases pass')
}
run().catch(error => { console.error(error); process.exitCode = 1 }).finally(finish)
