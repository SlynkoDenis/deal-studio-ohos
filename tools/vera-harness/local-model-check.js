// The on-device model (LocalModel.ets) with a stand-in for libllama.so: it renders the trained Qwen prompt,
// streams visible text, returns tool calls separately, and runs requests one at a time. Cancelled requests stop or never start.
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
  '@kit.ArkTS': {util: {TextDecoder: {create: () => { const d = new TextDecoder(); return {decodeToString: (bytes, o) => d.decode(bytes, o)} }}}},
}

const {loadVera} = require('./source-loader')
const {settings} = loadVera('SettingsStore')
const local = loadVera('LocalModel')
// The model the phone uses is the one rawfile/local-model.json describes, read as EntryAbility reads it.
const modelConfig = loadVera('LocalModelConfig')
assert.equal(modelConfig.useLocalModelConfig(rawfile('local-model.json')), '', 'the bundled description is one the code takes')
const {AppModelCalls} = loadVera('harness/AppModelCalls')
const {appSourceCalls} = loadVera('SourceAppCalls')
const {completeLlmRequest} = loadVera('harness/RuntimeModelCalls')
const {InferenceOptions, inferencePrompt} = loadVera('codewriter/inference/InferenceServer')
const {OperationController} = loadVera('OperationCancellation')
const ask = loadVera('VeraAsk')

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
assert.equal(settings.getModel(), 'vera-v4-e2-qwen3.5-2b-base')
assert.equal(settings.getCloudModel(), 'deepseek-flash')
assert.equal(settings.providerLabel(), 'On-device')
local.initLocalModel('/data/files')

const run = async () => {
  // A template side call goes straight to the phone when the local writer is selected.
  native.replies.push({text: '{"holes": {"a": "return 1;"}}'})
  const answer = await new AppModelCalls().extractText('SYS', 'USER', 300, 'Holes')
  assert.equal(answer, '{"holes": {"a": "return 1;"}}')
  assert.equal(native.prompts.at(-1), '<|im_start|>system\nSYS<|im_end|>\n<|im_start|>user\nUSER<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n',
    'Qwen3.5\'s template, thinking off')
  assert.equal(native.params.at(-1).max_tokens, 300)
  assert.equal(native.params.at(-1).temperature, 0.2)
  assert.equal(native.inits, 1, 'the model is loaded once')
  console.log('local-model: a template side call is answered on the phone')
  {
    const owner = new OperationController(), models = new AppModelCalls()
    const {ProgramEditRequest}=loadVera('codewriter/routing/CodeRequestRouter')
    const {LlamaChatInferenceServer}=loadVera('codewriter/inference/implementations/LlamaChatInferenceServer')
    const {InferenceOptions,inferencePrompt}=loadVera('codewriter/inference/InferenceServer')
    const req=new ProgramEditRequest(300,true)
    req.language='LANGUAGE';req.source='class AppState { count: number; }';req.prompt='counter';req.change='increase count (repair this error)';req.plain=true
    native.replies.push({text:'<cannot>not available</cannot>'})
    const result=await models.codeWriter(owner)(req)
    assert.equal(result.text,'<cannot>not available</cannot>')
    // A program edit would use the refine adapter if installed; VERA v4 uses the base model.
    assert.equal(native.params.at(-1).adapter,'')
    assert.ok(native.prompts.at(-1).includes('You change a VERA-L program as the person asks.'))
    assert.ok(!native.prompts.at(-1).includes('\nLANGUAGE'))
    assert.equal(result.metadata.provider,'local-code-v2')
    assert.equal(result.metadata.inputTokens,100)
    assert.equal(models.measurements().at(-1).onPhone,true)
    const {generateProgramCandidate}=loadVera('harness/AppGeneration')
    const {SECTION_FORMAT}=loadVera('agent/SectionFormat')
    const conversationRules=SECTION_FORMAT+'\nKeep conversation-specific instructions'
    native.replies.push({text:'candidate'})
    const generated=await generateProgramCandidate('BASE LANGUAGE\n'+conversationRules,
      'write a program', '', 'BASE LANGUAGE', new InferenceOptions(30,true), ()=>{}, owner, false, [], undefined, models)
    assert.equal(generated.text,'candidate')
    assert.equal(generated.inputTokens,100)
    assert.equal(generated.outputTokens,7)
    assert.equal(native.params.at(-1).max_tokens,30)
    assert.ok(native.prompts.at(-1).includes('<think>\n\n</think>'),'trained generation disables thinking')
    assert.ok(native.prompts.at(-1).includes(conversationRules),native.prompts.at(-1))
    assert.ok(!native.prompts.at(-1).includes('BASE LANGUAGE'))
    const opts=new InferenceOptions(25);opts.modelAdapter='repair'
    const prompt=inferencePrompt('ALREADY PREPARED','repair request')
    // VERA v4 has no adapters, so asking for one is refused; the framing is still the same with a release that has them.
    await assert.rejects(new LlamaChatInferenceServer().complete(prompt,opts),/not installed: repair/)
    const {LOCAL_MODEL:release}=loadVera('LocalModelConfig')
    const shipped=release.adapters
    release.adapters=[{name:'refine',file:'r.gguf'},{name:'repair',file:'p.gguf'}]
    native.replies.push({text:'candidate'})
    const nativeSuffix=await new LlamaChatInferenceServer().complete(prompt,opts)
    release.adapters=shipped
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
  const cut = await local.localChat({messages: [{role: 'system', content: 'SYS'}, {role: 'user', content: 'USER'}], max_tokens: 5}, () => {})
  assert.equal(cut.finishReason, 'length')

  // A streaming request with tools: the text before a call is shown, the call is not, and comes out as a tool call.
  {
    let shown = ''
    native.replies.push({text: 'Let me look.\n\n<tool_call>\n<function=web_search>\n<parameter=query>\nrate\n</parameter>\n</function>\n</tool_call>'})
    const tools = [{type: 'function', function: {name: 'web_search', parameters: {type: 'object', properties: {query: {type: 'string'}}}}}]
    const answer = await local.localChat({messages: [{role: 'system', content: 'S'}, {role: 'user', content: 'U'}], tools}, piece => { shown += piece })
    assert.ok(native.prompts.at(-1).includes('# Tools'), 'the tools are in the prompt')
    assert.equal(shown, 'Let me look.\n\n')
    const calls = answer.toolCalls
    assert.equal(calls.length, 1)
    assert.equal(calls[0].id, 'call_local_0')
    assert.equal(calls[0].name, 'web_search')
    assert.deepEqual(JSON.parse(calls[0].arguments), {query: 'rate'})
    assert.equal(answer.finishReason, 'tool_calls')
    assert.deepEqual([answer.inputTokens, answer.outputTokens, answer.cacheHitTokens], [100, 7, 40])
  }
  // The same with tool_choice none (the forced last round): a call written anyway is dropped.
  {
    const text = '<tool_call>\n<function=web_search>\n</function>\n</tool_call>'
    native.replies.push({text})
    const c = await local.localChat({messages: [{role: 'user', content: 'U'}], tools: [{type: 'function', function: {name: 'web_search'}}], tool_choice: 'none'}, () => {})
    assert.ok(native.prompts.at(-1).includes('# Tools'), 'declarations stay visible')
    assert.equal(c.toolCalls.length, 0)
    assert.equal(c.finishReason, 'stop')
    assert.equal(c.text, text, 'its text stays the answer')
  }
  // Cut by the limit inside a parameter: no tool round with an argument the model never finished; it stays 'length'.
  {
    const partial = 'Let me look.\n\n<tool_call>\n<function=web_search>\n<parameter=query>\nMercedes'
    native.replies.push({text: partial, finish: 'length'})
    const tools = [{type: 'function', function: {name: 'web_search', parameters: {type: 'object', properties: {query: {type: 'string'}}, required: ['query']}}}]
    const c = await local.localChat({messages: [{role: 'user', content: 'U'}], tools}, () => {})
    assert.equal(c.toolCalls.length, 0)
    assert.equal(c.finishReason, 'length')
    assert.equal(c.text, partial, 'unparsed markup is retained as text, not dispatched')
  }
  console.log('local-model: tool calls are read out of the reply and never shown as text')

  // A caller can await the final suffix without observing the stream; VeraAsk does so.
  {
    native.replies.push({text: 'Hello there.'})
    const answer = await local.localChat({messages: [{role: 'user', content: 'hi'}], max_tokens: 50}, () => {})
    assert.equal(answer.text, 'Hello there.')
    assert.equal(answer.finishReason, 'stop')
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
    assert.deepEqual(got.map(b => b.text), ['first reply', 'second reply', 'third reply'])
    assert.equal(native.maxActive, 1, 'never two at once')
  }
  console.log('local-model: requests queue and run one at a time')

  // Cancelling the request being written stops it; a cancelled request still waiting never reaches the model.
  {
    const running = new OperationController()
    const waiting = new OperationController()
    native.replies.push({text: 'x'.repeat(300), slow: true}, {text: 'never'})
    const before = native.prompts.length
    const a = local.localChat({messages: [{role: 'user', content: 'long'}]}, () => {}, running)
    const b = local.localChat({messages: [{role: 'user', content: 'queued'}]}, () => {}, waiting)
    await new Promise(r => setTimeout(r, 5))
    running.cancel()
    waiting.cancel()
    await assert.rejects(a, e => e.name === 'OperationCancelledError')
    await assert.rejects(b, e => e.name === 'OperationCancelledError')
    assert.ok(native.stopped >= 1, 'the native side was told to stop')
    assert.equal(native.prompts.length, before + 1, 'the waiting request never started')
    native.replies.length = 0
    native.replies.push({text: 'after'})
    const after = await local.localChat({messages: [{role: 'user', content: 'again'}]}, () => {})
    assert.equal(after.text, 'after', 'the queue goes on after a cancel')
  }
  console.log('local-model: a cancel stops the reply being written and drops the waiting ones')

  // The on-device model is told only the form of its answer (LocalPrompt.ets): the language and the rules are cut out of a
  // writer's system prompt, the request-specific parts kept.
  {
    const lp = loadVera('LocalPrompt')
    const {SECTION_FORMAT} = loadVera('agent/SectionFormat')
    const app = loadVera('agent/AppFormat')
    const {languageWith} = loadVera('codewriter/stages/CatalogueLanguage')
    const refine = loadVera('VeraWidgetRefine')
    const custom = require('./codeask-test-loader').loadVera('agent/AgentCustom')  // writeSection with a text ask
    const L = 'LANG head\nUI constructors (all return ui.View):\n  ui.Column\nClock -- time.\nLANG tail'
    // Every system prompt the section writer builds (writeSection): plain, with phone functions, as one app (pages, tabs).
    const systems = []
    for (const setup of [r => {}, r => { r.phone = 'For "x":\nfind_sdk_function:\nsdk.call("Kit.m.f", [], "onAnswer") -- d' },
      r => { r.needs = ['roll two dice in 3D'] },
      r => { r.appPlan = {compact: false, presentation: 'pages', needs: [], base: {}, screens: [], startScreen: 'home'} },
      r => { r.appPlan = {compact: true, presentation: 'tabs', needs: [], base: {}, screens: [], startScreen: 'home'} }]) {
      const r = new custom.CustomRequest(); r.prompt = 'p'; r.needs = ['n']; r.whole = true; r.compose = () => 'x'; setup(r)
      await custom.writeSection(r, L, async s => { systems.push(s); throw Error('stop') }).catch(() => {})
    }
    assert.equal(systems.length, 5)
    for (const s of systems.slice(0, 3)) assert.equal(lp.localSystem(s, 'Request: x', [L]), lp.LOCAL_SECTION_SYSTEM, 'a section is told its form')
    assert.ok(lp.LOCAL_SECTION_SYSTEM.startsWith(SECTION_FORMAT) && lp.LOCAL_SECTION_SYSTEM.length < 2000)
    for (const rule of ['c_', '__PASSTHROUGH__', '<cannot need=', loadVera('VeraAsk').ASK_TARGET]) assert.ok(lp.LOCAL_SECTION_SYSTEM.includes(rule), rule)
    const pages = lp.localSystem(systems[3], 'x', [L]), tabs = lp.localSystem(systems[4], 'x', [L])
    for (const a of [pages, tabs]) assert.ok(a.startsWith(app.APP_FORMAT) && a.includes('__PASSTHROUGH__') && a.endsWith(app.APP_COMPONENTS) && a.length < systems[3].length / 2)
    assert.ok(pages.includes(app.APP_PAGES) && !pages.includes(app.APP_TABS) && !pages.includes(app.APP_COMPACT), 'the presentation the plan chose')
    assert.ok(tabs.includes(app.APP_TABS) && tabs.includes(app.APP_COMPACT) && !tabs.includes(app.APP_PAGES))
    // A program edit or repair asked with the language alone, and the whole program written again.
    assert.equal(lp.localSystem(L, 'The program: ...\nAdd a button', [L]), lp.EDIT_SYSTEM)
    assert.equal(lp.localSystem(L, 'The program: ...\nWrite the whole program again with the change made', [L]), lp.REWRITE_SYSTEM)
    assert.equal(lp.localSystem(L, 'x is your previous attempt and it failed validation', [L]), lp.EDIT_SYSTEM)
    // Make widget: its answer's form; another writer built around the language (a game) keeps what replaced the catalogue.
    assert.equal(lp.localSystem(languageWith(L, refine.CARD_KINDS, refine.widgetRefinementPrompt(false)), 'The program:', [L]), lp.LOCAL_WIDGET_SYSTEM)
    assert.ok(lp.LOCAL_WIDGET_SYSTEM.includes(refine.WIDGET_ONLY.trim()))
    const game = languageWith(L, ['Surface'], 'SURFACE GUIDE')
    assert.ok(lp.localSystem(game, 'x', [L]).endsWith('SURFACE GUIDE'), 'a game keeps its guide')
    // The training data, cut already (vera-tuning's export.js), is given the same form by localForm.
    for (const s of systems.concat(languageWith(L, refine.CARD_KINDS, refine.widgetRefinementPrompt(false)), game))
      assert.equal(lp.localForm(lp.cutLanguage(s, 'x', [L])), lp.localSystem(s, 'x', [L]))
    assert.equal(lp.localForm(systems[0].slice(L.length).trimStart()), lp.LOCAL_SECTION_SYSTEM)
    assert.equal(lp.localForm(lp.EDIT_SYSTEM), lp.EDIT_SYSTEM)
    // An unknown tail and a prompt without the language are sent as they are.
    assert.equal(lp.localSystem(L + '\n\nSome new writer.', 'x', [L]), 'Some new writer.')
    assert.equal(lp.localSystem('You turn a request into a JSON plan', 'Tip calculator', [L]), 'You turn a request into a JSON plan')
    lp.noteLocalLanguage(L)
    // A release trained so is sent the form alone (formOnly); an earlier one the cloud's prompt with the language cut, its rules kept.
    const {LOCAL_MODEL} = loadVera('LocalModelConfig')
    const trained = LOCAL_MODEL.formOnly
    assert.equal(trained, true, 'VERA v4 was trained on the form alone')
    for (const formOnly of [false, true]) {
      LOCAL_MODEL.formOnly = formOnly
      native.replies.push({text: '<classes>\n</classes>'})
      await local.localChat({messages: [{role: 'system', content: systems[0]}, {role: 'user', content: 'Request: x'}]}, () => {})
      const want = formOnly ? lp.LOCAL_SECTION_SYSTEM.trim() : systems[0].slice(L.length).trim()
      assert.ok(native.prompts.at(-1).startsWith('<|im_start|>system\n' + want + '<|im_end|>'), 'the model is sent the cut prompt')
    }
    // The installed codewriter stages send the same form according to the release's formOnly.
    {
      const {installedTrainedModelStages} = loadVera('codewriter/routing/implementations/InstalledTrainedModelRouter')
      const {SectionInitialRequest, SectionWriterRequest} = loadVera('codewriter/routing/CodeRequestRouter')
      for (const formOnly of [false, true]) {
        let sent = null
        const inference = {complete: async prefix => { sent = prefix.messages[0].content; return {text: 'x', finishReason: 'stop', toolCalls: []} }}
        const req = Object.assign(new SectionInitialRequest(300), {section: Object.assign(new SectionWriterRequest(), {language: L, prompt: 'p', needs: ['n'], program: 'x'})})
        LOCAL_MODEL.formOnly = formOnly
        await installedTrainedModelStages().sectionInitial.handle(req, inference)
        // Without it, the cloud's system with the language cut out: the form and every rule after it.
        assert.ok(formOnly ? sent === lp.LOCAL_SECTION_SYSTEM : sent.startsWith(SECTION_FORMAT) && sent.length > lp.LOCAL_SECTION_SYSTEM.length, 'formOnly ' + formOnly)
      }
    }
    LOCAL_MODEL.formOnly = false
    assert.equal(lp.localMessages([{role: 'system', content: systems[3]}, {role: 'user', content: 'x'}])[0].content, systems[3].slice(L.length).trimStart())
    LOCAL_MODEL.formOnly = trained
    // Make widget's request carries every constructor a card may use, before what the program was made for.
    const {widgetSignatures, BLOCK_HEAD} = loadVera('LocalSignatures')
    const asked = 'The program:\nfunction view(s) {}\n\nIt was made for: a counter\n\nThe home-screen widget should show: the count'
    const withCards = widgetSignatures(asked)
    assert.ok(withCards.indexOf(BLOCK_HEAD) > withCards.indexOf('function view') && withCards.indexOf(BLOCK_HEAD) < withCards.indexOf('It was made for'))
    for (const k of refine.CARD_KINDS) assert.ok(withCards.includes('ui.' + k + '('), k)
    assert.equal(widgetSignatures(withCards), withCards, 'never twice')
    assert.equal(widgetSignatures('Request: x'), 'Request: x')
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
  console.log('local-model: the language and the rules are cut out, the form of the answer kept')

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
          sent.push({url, body: JSON.parse(options.extraData), auth: options.header.Authorization})
          const chunk = s => new TextEncoder().encode(s).buffer
          listeners.dataReceive(chunk('data: {"choices":[{"delta":{"content":"{\\"title\\": \\"Tips\\"}"}}]}\n'))
          listeners.dataReceive(chunk('data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":9,"completion_tokens":4}}\n'))
          return Promise.resolve(200)
        }
      }
    }
    const before = native.prompts.length
    const noKeyOwner = new OperationController()
    settings.apiKey = ''
    const noKeyModels = new AppModelCalls()
    assert.equal(await noKeyModels.plan('PLAN SYSTEM', 'Tip calculator', () => {}, false, noKeyOwner), null, 'no cloud key: no plan')
    assert.deepEqual(noKeyModels.measurements(), [], 'no metrics for a call that was not made')
    settings.apiKey = 'sk-test'
    const owner = new OperationController(), models = new AppModelCalls()
    const plan = await models.plan('PLAN SYSTEM', 'Tip calculator', () => {}, false, owner)
    assert.equal(plan, '{"title": "Tips"}')
    assert.equal(native.prompts.length, before, 'the phone model was not asked for the plan')
    assert.equal(sent.length, 1)
    assert.ok(sent[0].url.startsWith('https://api.deepseek.com'))
    assert.equal(sent[0].body.model, 'deepseek-flash', 'the cloud model, not the phone one')
    assert.equal(sent[0].body.thinking.type, 'disabled', 'in the cloud dialect')
    assert.equal(sent[0].auth, 'Bearer sk-test')
    // Template and live-source calls stay local and each produce one benchmark turn.
    const timing = loadVera('VeraTiming'), trace = timing.traceTurn, turns = []
    timing.traceTurn = (src, round, t, _reason, content) => turns.push([src, round, t.inputTokens, t.cachedTokens, t.outputTokens, content])
    try {
      native.replies.push({text: '{"holes": {}}'}, {text: '{"value": 5}'})
      assert.equal(await models.extractText('SYS', 'USER', 100, 'Holes', owner), '{"holes": {}}')
      assert.equal(await appSourceCalls(owner, models).askJson('SYS', 'SOURCE'), '{"value": 5}')
    } finally { timing.traceTurn = trace }
    assert.deepEqual(turns, [
      ['template', 1, 100, 40, 7, '{"holes": {}}'], ['template', 1, 100, 40, 7, '{"value": 5}']
    ])
    assert.equal(native.prompts.length, before + 2)
    assert.equal(sent.length, 1)
    const calls = models.measurements().map(c => [c.purpose, c.model, c.onPhone, c.ok])
    assert.deepEqual(calls, [['Plan of needs', 'deepseek-flash', false, true], ['Holes', 'vera-v4-e2-qwen3.5-2b-base', true, true],
      ['Live source', 'vera-v4-e2-qwen3.5-2b-base', true, true]])
    settings.apiKey = ''
    delete globalThis.__veraHttp
  }
  console.log('local-model: the plan goes to the cloud, the rest stays on the phone')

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
    // The release the phone uses (VERA v4) has no adapters at all: every request goes to the one model, and no adapter
    // path is loaded. A release that names them is still read and still routed -- the lines above are that rule.
    assert.equal(native.params[n].adapter, '', 'VERA v4 answers everything with the model itself')
    assert.deepEqual(LOCAL_MODEL.adapters, [], 'VERA v4 is one file')
    assert.equal(native.initConfig.n_ctx, LOCAL_MODEL.nCtx, 'loaded with the context local-model.json gives')
    assert.ok(native.initConfig.model_path.endsWith('/models/' + LOCAL_MODEL.name + '.gguf'))
    assert.equal(native.initConfig.refine_path, undefined, 'no adapter to load')
  }
  console.log('local-model: a change and a repair are sent to their adapters, and this release has none')
  // A <think> block written anyway is neither shown nor part of the answer, with calls or without.
  {
    const shownOf = async text => {
      let shown = ''
      native.replies.push({text})
      const c = await local.localChat({messages: [{role: 'user', content: 'q'}]}, p => { shown += p })
      return [shown, c.text]
    }
    assert.deepEqual(await shownOf('<think>\n\n</think>\n\nhello there'), ['hello there', 'hello there'])
    assert.deepEqual(await shownOf('\n<think>abc</think>{"a": 1}'), ['{"a": 1}', '{"a": 1}'])
    assert.deepEqual(await shownOf('<thin ice'), ['<thin ice', '<thin ice'])
    assert.deepEqual(await shownOf('  plain'), ['  plain', '  plain'])
    assert.deepEqual(await shownOf('<think>never closed'), ['<think>never closed', '<think>never closed'])
    assert.deepEqual(await shownOf('a </think> b'), ['a </think> b', 'a </think> b'])
  }
  console.log('local-model: a think block is not shown')

  // A caller with a person waiting is told in time, while the queue is busy or its own reply is slow; what it asked is dropped.
  {
    native.replies.push({text: 'y'.repeat(300), slow: true})
    const busy = local.localChat({messages: [{role: 'user', content: 'long'}]}, () => {})
    const before = native.prompts.length
    const completeWithin = (user, ms) => completeLlmRequest(inferencePrompt('SYS', user), new InferenceOptions(100), ms, 30000, 'default')
    const started = Date.now()
    assert.equal(await completeWithin('waits', 30), null)
    assert.ok(Date.now() - started < 150, 'given up while the one before still writes')
    await busy
    assert.equal(native.prompts.length, before + 1, 'the request given up never reached the model')
    native.replies.push({text: 'z'.repeat(600), slow: true})
    const stops = native.stopped
    assert.equal(await completeWithin('slow', 30), null)
    assert.equal(native.stopped, stops + 1, 'a reply being written is stopped')
    native.replies.push({text: 'quick'})
    assert.equal(await completeWithin('q', 5000), 'quick')
  }
  console.log('local-model: Vera.Ask and Vera.Live are answered in time or told no')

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

  // A release is asked as it was trained: data v1 without signatures, data v2 and later with them.
  {
    const {localRequest} = loadVera('LocalRequest')
    const {TrainedGenerationInference} = loadVera('harness/TrainedGenerationInference')
    const {InferenceOptions, InferenceSuffix, inferencePrompt} = loadVera('codewriter/inference/InferenceServer')
    const S = loadVera('LocalSignatures')
    const lp = loadVera('LocalPrompt')
    const messages = [{role: 'system', content: lp.EDIT_SYSTEM}, {role: 'user', content: 'The program:\nx\n\nThe change asked for now: add a button to edit an entry'}]
    S.setRequestIndexText('{"version":"v","names":["ui.Button"],"requests":[["let me edit an entry",[0]]]}')
    assert.equal(modelConfig.LOCAL_MODEL.requestsV2, true)
    assert.equal(modelConfig.LOCAL_MODEL.requestIndex, JSON.parse(rawfile('local-requests.json')).version,
      'trained with the request index this build ships')
    const v1 = JSON.parse(rawfile('local-model.json'))
    delete v1.requestsV2; delete v1.requestIndex; delete v1.formOnly
    assert.equal(modelConfig.parseLocalModelConfig(JSON.stringify(v1)).requestsV2, false, 'a model trained on data v1 says nothing')
    assert.equal(localRequest(messages, false)[1].content, messages[1].content)
    assert.ok(localRequest(messages, true)[1].content.includes('ui.Button('))

    const latest = modelConfig.parseLocalModelConfig(rawfile('local-model.json'))
    const legacy = modelConfig.parseLocalModelConfig(JSON.stringify(v1))
    const mockManifest = JSON.parse(rawfile('local-model.json'))
    mockManifest.name = 'test-with-refine-adapter'
    mockManifest.files.refine = mockManifest.files.base
    const withRefine = modelConfig.parseLocalModelConfig(JSON.stringify(mockManifest))
    const seen = [], reply = new InferenceSuffix()
    const executor = {async complete(prompt, options) { seen.push({prompt, options}); return reply }}
    const old = new TrainedGenerationInference(executor, 'LANGUAGE', legacy)
    const trained = new TrainedGenerationInference(executor, 'LANGUAGE', latest)
    const adapted = new TrainedGenerationInference(executor, 'LANGUAGE', withRefine)
    withRefine.requestsV2 = false
    withRefine.adapters.length = 0
    const prompt = inferencePrompt('LANGUAGE', messages[1].content, 'continue exactly')
    const options = new InferenceOptions(100, true)
    try {
      assert.strictEqual(await old.complete(prompt, options), reply)
      assert.strictEqual(await trained.complete(prompt, options), reply)
      assert.strictEqual(await adapted.complete(prompt, options), reply)
      assert.equal(seen[0].prompt.messages[1].content, messages[1].content)
      assert.match(seen[1].prompt.messages[1].content, /ui\.Button\(/)
      assert.equal(seen[1].prompt.messages[0].content, lp.EDIT_SYSTEM)
      assert.equal(seen[1].prompt.assistantPrefill, 'continue exactly')
      assert.equal(seen[1].options.modelAdapter, '', 'the shipped VERA v4 release is adapterless')
      assert.match(seen[2].prompt.messages[1].content, /ui\.Button\(/)
      assert.equal(seen[2].options.modelAdapter, 'refine', 'an adapter-bearing release retains its settings after construction')
      assert.equal(seen[1].options.thinking, false)
      assert.equal(prompt.messages[0].content, 'LANGUAGE')
      assert.equal(options.modelAdapter, null)
      assert.equal(options.thinking, true)

      const base = rawfile('vera-skill.txt').replace('{{UI_CATALOG}}', 'Test catalogue').replace('{{UI_TOOL_NOTE}}\n', '')
      const widget = rawfile('vera-widget.txt')
      const widgetPrompt = inferencePrompt(base + widget, 'Make a counter')
      const searchNote = 'Search guidance.\n\n'
      for (const note of ['', searchNote]) {
        const writer = new TrainedGenerationInference(executor, base, latest, note)
        await writer.complete(widgetPrompt, options)
        assert.equal(seen.at(-1).prompt.messages[0].content, note + widget.trimStart())
      }
      assert.equal(widgetPrompt.messages[0].content, base + widget)

      const searchEdit = new TrainedGenerationInference(executor, 'LANGUAGE', latest, searchNote)
      await searchEdit.complete(prompt, options)
      assert.equal(seen.at(-1).prompt.messages[0].content, searchNote + lp.EDIT_SYSTEM)
      assert.match(seen.at(-1).prompt.messages[1].content, /ui\.Button\(/, 'search guidance does not hide the edit form from signature selection')
    } finally {
      S.setRequestIndex(null)
    }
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
    assert.deepEqual([m.name, m.template, m.nCtx, m.rewrites, m.adapters.length], ['vera-v4-e2-qwen3.5-2b-base', 'qwen3.5', 8192, false, 0])
    // A release that does name adapters is read whole: this one simply has none.
    const withAdapters = JSON.parse(good)
    withAdapters.files.refine = Object.assign({}, withAdapters.files.base)
    withAdapters.files.repair = Object.assign({}, withAdapters.files.base)
    assert.deepEqual(modelConfig.parseLocalModelConfig(JSON.stringify(withAdapters)).adapters.map(a => a.name), ['refine', 'repair'])
    const bad = (change, why) => {
      const o = JSON.parse(good)
      change(o)
      assert.throws(() => modelConfig.parseLocalModelConfig(JSON.stringify(o)), why)
    }
    bad(o => { o.template = 'llama3' }, /template "llama3" is not one of qwen2.5, qwen3.5/)
    bad(o => { o.files.style = o.files.base }, /files has "style": the adapters are refine, repair/)
    bad(o => { delete o.files.base }, /files.base is missing/)
    bad(o => { o.files.base.url = 'http://example.com/m.gguf' }, /files.base.url must be https/)
    bad(o => { o.files.refine = Object.assign({}, o.files.base, {sha256: 'AB'}) }, /files.refine.sha256 must be 64 lowercase hex digits/)
    bad(o => { o.files.repair = Object.assign({}, o.files.base, {bytes: 0}) }, /files.repair.bytes must be a positive whole number/)
    bad(o => { o.nctx = 8192 }, /unknown field "nctx"/)
    bad(o => { delete o.nCtx }, /nCtx must be a positive whole number/)
    bad(o => { o.name = '../model' }, /name may hold only/)
    bad(o => { delete o.requestIndex }, /requestIndex must be a non-empty string/)
    bad(o => { o.requestsV2 = false }, /requestIndex is for a model with requestsV2/)
    bad(o => { o.formOnly = 1 }, /formOnly must be true or false/)
    bad(o => { delete o.requestIndex; o.requestsV2 = false; o.formOnly = true }, /formOnly is for a model with requestsV2/)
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
    assert.equal(settings.getModel(), 'vera-v4-e2-qwen3.5-2b-base')
  }
  console.log('local-model: the model is the one local-model.json describes, and only one the code can use')
  console.log('local-model: all cases pass')
}
run().catch(e => { console.error(e); process.exit(1) })
