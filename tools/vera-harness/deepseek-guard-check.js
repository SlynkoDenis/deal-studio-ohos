'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {client, said} = require('./http-fixture')
const {tempDealerDir, finish} = require('./dealer-addon')
loadVera('DealerBridge').dealer.init(tempDealerDir())
const {generateProgram, extractSketch, extractTemplateContent, extractUiNeeds, getSideCalls, discoveryToolResult} = loadVera('VeraGeneration')
const {DeepSeekEngine} = loadVera('DeepSeekEngine')
const {settings} = loadVera('SettingsStore')
const {GenerateRequest} = loadVera('LlamaEngine')
const web = loadVera('VeraWebSearch')
const {SEARCH_TOOL_NAME} = web
const {OperationController, PredicateCancellation, isCancelled, throwIfCancelled} = loadVera('OperationCancellation')
const capabilities = loadVera('VeraCapabilities')
const sdkEmbedding = loadVera('VeraSdkEmbeddingCache')
const intentEmbedding = loadVera('VeraIntentEmbeddingCache')
const registry = loadVera('VeraIntentRegistry')
const {resetToolLog, toolCalls} = loadVera('ToolLog')
const {resetServiceHealth, serviceNotes, SERVICE_SEARCH} = loadVera('ServiceHealth')

function deferred() {
  let resolve, reject
  const promise = new Promise((yes, no) => { resolve = yes; reject = no })
  return {promise, resolve, reject}
}

async function promptly(promise, label) {
  let timer
  try {
    return await Promise.race([promise, new Promise((_, reject) => {
      timer = setTimeout(() => reject(Error(label + ' did not settle promptly')), 500)
    })])
  } finally {
    clearTimeout(timer)
  }
}

async function until(predicate, label) {
  const deadline = Date.now() + 500
  while (!predicate()) {
    assert.ok(Date.now() < deadline, label + ' did not start promptly')
    await new Promise(resolve => setImmediate(resolve))
  }
}

function observe(promise) {
  return promise.then(value => ({value}), error => ({error}))
}

async function cancelled(outcome, label) {
  const result = await promptly(outcome, label)
  assert.equal(result.error?.name, 'OperationCancelledError', label)
  assert.equal(result.error.message, 'Operation cancelled', label)
}

async function patched(changes, run) {
  const originals = changes.map(([object, key]) => Object.getOwnPropertyDescriptor(object, key))
  changes.forEach(([object, key, value]) => { object[key] = value })
  try {
    return await run()
  } finally {
    changes.forEach(([object, key], i) => {
      if (originals[i]) Object.defineProperty(object, key, originals[i])
      else delete object[key]
    })
  }
}

function request(prompt) {
  return Object.assign(new GenerateRequest(), {userPrompt: prompt})
}

function sse(delta, finishReason = null, usage) {
  return 'data: ' + JSON.stringify({choices: [{index: 0, delta, finish_reason: finishReason}], ...(usage ? {usage} : {})}) + '\n\n'
}

function transport() {
  const response = deferred()
  let listener
  let queued
  let headers
  const client = {
    destroyed: 0,
    detached: 0,
    settled: false,
    body: null,
    on(event, callback) {
      if (event === 'headersReceive') headers = callback
      if (event !== 'dataReceive') return
      listener = callback
      queued = callback
    },
    off(event) {
      if (event !== 'dataReceive') return
      client.detached++
      listener = undefined
    },
    destroy() { client.destroyed++ },
    requestInStream(url, options) {
      client.body = JSON.parse(options.extraData)
      headers?.({'Content-Type': 'text/event-stream'})
      return response.promise
    },
    emit(text, late = false) {
      const bytes = typeof text === 'string' ? new TextEncoder().encode(text) : text
      const callback = late ? queued : listener
      assert.equal(typeof callback, 'function', 'transport callback is available')
      callback(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength))
    },
    finish(code = 200) {
      if (!client.settled && listener) client.emit('data: [DONE]\n\n')
      client.settled = true
      response.resolve(code)
    },
    answer(text, inputTokens = 0, outputTokens = 0, cacheHitTokens = 0) {
      client.emit(sse({content: text}, 'stop', {prompt_tokens: inputTokens, completion_tokens: outputTokens, prompt_cache_hit_tokens: cacheHitTokens}))
      client.finish()
    }
  }
  return client
}

async function withTransport(run) {
  const clients = []
  await patched([[globalThis, '__veraHttp', () => {
    const client = transport()
    clients.push(client)
    return client
  }]], async () => {
    try {
      await run(clients)
    } finally {
      clients.forEach(client => client.finish())
      await new Promise(resolve => setImmediate(resolve))
      clients.forEach(client => {
        assert.equal(client.destroyed, 1, 'each transport is destroyed exactly once')
        assert.equal(client.detached, 1, 'each transport listener is detached exactly once')
      })
    }
  })
}

function cancellationContract() {
  const controller = new OperationController()
  const calls = []
  assert.equal(isCancelled(), false)
  assert.equal(isCancelled(controller), false)
  throwIfCancelled(controller)
  const unsubscribe = controller.onCancel(() => calls.push('unsubscribed'))
  unsubscribe()
  unsubscribe()
  controller.onCancel(() => { calls.push('first'); controller.cancel(); throw Error('ignored listener failure') })
  controller.onCancel(() => calls.push('second'))
  controller.cancel()
  controller.cancel()
  assert.equal(isCancelled(controller), true)
  assert.deepEqual(calls, ['first', 'second'])
  controller.onCancel(() => calls.push('late'))()
  assert.deepEqual(calls, ['first', 'second', 'late'], 'late subscriptions fire synchronously')
  assert.throws(() => throwIfCancelled(controller), {name: 'OperationCancelledError', message: 'Operation cancelled'})

  let stopped = false
  const owner = new OperationController()
  const polling = new PredicateCancellation(() => stopped, owner)
  assert.equal(polling.isCancelled(), false)
  let notified = 0
  const unregister = polling.onCancel(() => notified++)
  unregister()
  polling.onCancel(() => notified++)
  owner.cancel()
  assert.equal(polling.isCancelled(), true)
  assert.equal(notified, 1)
  polling.onCancel(() => notified++)()
  assert.equal(notified, 2)

  const predicateOnly = new PredicateCancellation(() => stopped)
  assert.equal(predicateOnly.isCancelled(), false)
  predicateOnly.onCancel(() => notified++)()
  stopped = true
  assert.equal(predicateOnly.isCancelled(), true)
  predicateOnly.onCancel(() => notified++)()
  assert.equal(notified, 3)
  assert.throws(() => throwIfCancelled(predicateOnly), {name: 'OperationCancelledError'})
}

async function searchBudget() {
  const rounds = [3, 2]
  let id = 0
  let ran = 0
  const owner = new OperationController()
  const sent = []
  await patched([
    [globalThis, '__veraHttp', () => client(async (url, options) => {
      sent.push(JSON.parse(options.extraData))
      const n = rounds.shift()
      if (n === undefined) return {responseCode: 200, result: said('fn view() {}')}
      const calls = Array.from({length: n}, (_, index) => ({index, id: 'c' + id++, type: 'function',
        function: {name: SEARCH_TOOL_NAME, arguments: '{"query":"q"}'}}))
      return {responseCode: 200, result: sse({tool_calls: calls}, 'tool_calls') + 'data: [DONE]\n\n'}
    })],
    [web, 'webSearch', async () => { ran++; return 'found' }]
  ], async () => {
    const result = await generateProgram(request('x'), () => {}, undefined, owner)
    assert.equal(result.text, 'fn view() {}')
    assert.equal(ran, 2, 'web searches that ran in one generation')
    assert.equal(result.toolRounds, 2)
    const offered = sent.map(body => body.tools.some(tool => tool.function.name === SEARCH_TOOL_NAME))
    assert.deepEqual(offered, [true, false, false], 'a used-up search is not offered')
  })
}

async function overlappingGenerations() {
  await withTransport(async clients => {
    const aOwner = new OperationController(), bOwner = new OperationController()
    const aTokens = [], bTokens = [], aProgress = [], bProgress = []
    const a = observe(generateProgram(request('old'), t => aTokens.push(t), p => aProgress.push({...p}), aOwner, true))
    await until(() => clients[0]?.body, 'first generation starts')
    const aBytes = new TextEncoder().encode(sse({content: 'old café'}))
    const split = aBytes.indexOf(0xc3) + 1
    clients[0].emit(aBytes.slice(0, split))
    const b = observe(generateProgram(request('new'), t => bTokens.push(t), p => bProgress.push({...p}), bOwner))
    await until(() => clients[1]?.body, 'second generation starts')
    assert.deepEqual(clients.map(c => c.body.reasoning_effort), ['low', 'none'])
    const bLine = sse({content: 'new '})
    clients[1].emit(bLine.slice(0, 19))
    clients[0].emit(aBytes.slice(split))
    clients[1].emit(bLine.slice(19))
    clients[1].emit(sse({reasoning_content: 'new reasoning'}))
    clients[0].emit(sse({reasoning_content: 'old reasoning'}))
    clients[1].answer('result', 22, 7, 12)
    const newer = (await promptly(b, 'new generation')).value
    assert.equal(newer.text, 'new result')
    assert.equal(clients[0].destroyed, 0, 'old operation is still active')
    const usage = result => [result.inputTokens, result.outputTokens, result.cacheHitTokens, result.finishReason]
    assert.deepEqual(usage(newer), [22, 7, 12, 'stop'])
    const bSnapshot = [bTokens.slice(), bProgress.slice()]
    clients[1].emit(sse({content: 'queued after success', reasoning_content: 'late'}), true)
    clients[0].answer(' result', 11, 3, 5)
    const old = (await promptly(a, 'old generation')).value
    assert.equal(old.text, 'old café result')
    assert.deepEqual(usage(old), [11, 3, 5, 'stop'])
    assert.deepEqual(aTokens, ['old café', ' result'])
    assert.deepEqual(bTokens, ['new ', 'result'])
    assert.deepEqual([bTokens, bProgress], bSnapshot, 'queued callbacks after success are ignored')
    assert.deepEqual(aProgress.map(p => p.phase), ['request', 'thinking'])
    assert.deepEqual(bProgress.map(p => p.phase), ['request', 'thinking'])
    assert.deepEqual(usage(newer), [22, 7, 12, 'stop'], 'older completion cannot overwrite newer metrics')
  })
}

async function sideCallsOverlap() {
  await withTransport(async clients => {
    const owner = new OperationController()
    const tokens = [], progress = [], sketchText = []
    const generation = observe(generateProgram(request('program'), t => tokens.push(t), p => progress.push({...p}), owner, true))
    await until(() => clients[0]?.body, 'generation starts')
    const line = sse({content: 'program '})
    clients[0].emit(line.slice(0, 17))
    const sketch = observe(extractSketch('system', 'sketch', text => sketchText.push(text), false, owner))
    const template = observe(extractTemplateContent('system', 'template', 100, undefined, false, owner))
    await until(() => clients.length === 3 && clients.every(c => c.body), 'side calls overlap generation')
    assert.equal(await extractUiNeeds('busy'), null, 'UI-needs retains its idle-only gate')
    assert.equal(clients.length, 3)
    assert.equal(clients[0].body.reasoning_effort, 'low')
    assert.equal(clients[1].body.reasoning_effort, 'none')
    assert.equal(clients[2].body.reasoning_effort, 'none')
    clients[1].emit(sse({content: '{"needs":'}))
    clients[0].emit(line.slice(17))
    clients[2].answer('{"title":"Template"}', 2, 3)
    assert.equal((await promptly(template, 'template')).value, '{"title":"Template"}')
    assert.equal(clients[0].destroyed, 0, 'template completion leaves generation active')
    clients[0].answer('source', 17, 4, 8)
    const result = (await promptly(generation, 'generation')).value
    assert.equal(result.text, 'program source')
    assert.equal(clients[1].destroyed, 0, 'sketch still owns its operation')
    clients[1].answer('[]}', 3, 2)
    assert.equal((await promptly(sketch, 'sketch')).value, '{"needs":[]}')
    assert.deepEqual(sketchText, ['{"needs":', '{"needs":[]}'])
    assert.deepEqual(tokens, ['program ', 'source'])
    assert.deepEqual(progress.map(p => p.phase), ['request'])
    assert.equal(result.inputTokens, 17, 'side calls do not publish generation metrics')
    assert.deepEqual(getSideCalls(owner).map(c => [c.purpose, c.inputTokens, c.ok]), [
      ['Text for the blocks', 2, true], ['Plan of needs', 3, true]
    ])
    const uiNeeds = observe(extractUiNeeds('idle'))
    await until(() => clients[3]?.body, 'idle UI-needs starts')
    clients[3].answer('["numeric value display"]')
    assert.deepEqual((await promptly(uiNeeds, 'UI-needs')).value, ['numeric value display'])
  })
}

const operations = [
  ['generate', (owner, tokens, progress) => generateProgram(request('generate'), t => tokens.push(t), p => progress.push({...p}), owner)],
  ['sketch', (owner, tokens) => extractSketch('system', 'sketch', t => tokens.push(t), false, owner)],
  ['template', (owner) => extractTemplateContent('system', 'template', 100, 'Text', false, owner)]
]

async function cancellationDestroysTransport() {
  for (const [name, start] of operations) {
    await withTransport(async clients => {
      const owner = new OperationController()
      const tokens = [], progress = []
      const result = observe(start(owner, tokens, progress))
      await until(() => clients[0]?.body, name + ' starts')
      clients[0].emit(sse({content: 'before'}))
      const snapshot = [tokens.slice(), progress.slice()]
      owner.cancel()
      assert.equal(clients[0].destroyed, 1, name + ' destroys its transport synchronously')
      assert.equal(clients[0].detached, 1)
      assert.equal(clients[0].settled, false, 'destroy does not settle the underlying request')
      clients[0].emit(sse({content: 'queued', reasoning_content: 'queued'}), true)
      await cancelled(result, name + ' cancellation with a pending transport')
      assert.deepEqual([tokens, progress], snapshot, name + ' ignores queued callbacks')
      assert.deepEqual(getSideCalls(owner), [], 'cancelled work is not recorded as a fallback')
      assert.equal(owner.callbacks.length, 0, 'owner listener is released')
      clients[0].finish()
      await new Promise(resolve => setImmediate(resolve))
      assert.deepEqual(getSideCalls(owner), [], 'late transport completion records nothing')
    })
  }
}

async function oldCancellationCannotStopNew() {
  await withTransport(async clients => {
    const oldOwner = new OperationController(), newOwner = new OperationController()
    const oldText = [], newText = [], newProgress = []
    const old = observe(extractSketch('system', 'chat plan', t => oldText.push(t), false, oldOwner))
    await until(() => clients[0]?.body, 'old chat-side operation starts')
    clients[0].emit(sse({content: 'old'}))
    const next = observe(generateProgram(request('Generate handoff'), t => newText.push(t), p => newProgress.push({...p}), newOwner))
    await until(() => clients[1]?.body, 'new Generate operation starts')
    oldOwner.cancel()
    await cancelled(old, 'old chat-side operation')
    oldOwner.cancel()
    assert.equal(clients[1].destroyed, 0, 'old owner cannot destroy the new transport')
    clients[0].emit(sse({content: 'late old', reasoning_content: 'late'}), true)
    clients[0].finish()
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(clients[1].destroyed, 0, 'old finally cannot clean up the new transport')
    clients[1].answer('new source', 31, 9, 4)
    const result = (await promptly(next, 'Generate handoff')).value
    assert.equal(result.text, 'new source')
    assert.deepEqual(oldText, ['old'])
    assert.deepEqual(newText, ['new source'])
    assert.deepEqual(newProgress.map(p => p.phase), ['request'])
    assert.equal(result.inputTokens, 31)
    assert.deepEqual(getSideCalls(oldOwner), [])
    assert.deepEqual(getSideCalls(newOwner), [])
    assert.equal(newOwner.isCancelled(), false, 'completion does not cancel the caller')
    assert.equal(newOwner.callbacks.length, 0, 'successful owner listener is released')
  })
}

async function sharedOwnerCancellation() {
  await withTransport(async clients => {
    const owner = new OperationController(), other = new OperationController()
    const first = observe(extractSketch('system', 'first', () => {}, false, owner))
    const second = observe(extractTemplateContent('system', 'second', 100, 'Text', false, owner))
    const third = observe(generateProgram(request('other'), () => {}, () => {}, other))
    const unowned = observe(extractTemplateContent('system', 'unowned', 100))
    await until(() => clients.length === 4 && clients.every(c => c.body), 'scoped operations start')
    new OperationController().cancel()
    assert.deepEqual(clients.map(c => c.destroyed), [0, 0, 0, 0], 'unknown scope is a no-op')
    owner.cancel()
    assert.deepEqual(clients.map(c => c.destroyed), [1, 1, 0, 0], 'the caller cancels all operations it owns')
    await cancelled(first, 'first scoped operation')
    await cancelled(second, 'second scoped operation')
    other.cancel()
    await cancelled(third, 'independently cancelled operation')
    assert.deepEqual(clients.map(c => c.destroyed), [1, 1, 1, 0])
    clients[3].answer('unowned')
    assert.equal((await promptly(unowned, 'unowned operation')).value, 'unowned')
  })
}

async function cancellationBeforeStart() {
  await withTransport(async clients => {
    const owner = new OperationController()
    owner.cancel()
    for (const [name, start] of operations) {
      await cancelled(observe(start(owner, [], [])), name + ' pre-cancelled owner')
    }
    const immediateOwner = new OperationController()
    const immediate = observe(generateProgram(request('not started'), () => assert.fail('cancelled token'), () => immediateOwner.cancel(), immediateOwner))
    await cancelled(immediate, 'cancelled by initial progress callback')
    assert.equal(clients.length, 0, 'cancelled operations never create a transport')
  })
}

async function cancellationInsideCallbacks() {
  for (const phase of ['token', 'thinking']) {
    await withTransport(async clients => {
      const owner = new OperationController()
      const tokens = [], progress = []
      const result = observe(generateProgram(request(phase), token => {
        tokens.push(token)
        if (phase === 'token') owner.cancel()
      }, p => {
        progress.push(p.phase)
        if (phase === 'thinking' && p.phase === 'thinking') owner.cancel()
      }, owner))
      await until(() => clients[0]?.body, phase + ' callback request starts')
      clients[0].emit(sse(phase === 'token' ? {content: 'first'} : {reasoning_content: 'reason', content: 'must not arrive'}) + sse({content: 'second'}))
      await cancelled(result, phase + ' callback cancellation')
      assert.deepEqual(tokens, phase === 'token' ? ['first'] : [], 'rest of the same chunk is ignored')
      assert.deepEqual(progress, phase === 'thinking' ? ['request', 'thinking'] : ['request'])
    })
  }
}

async function isolatedSideCallLedgers() {
  await withTransport(async clients => {
    const oldOwner = new OperationController(), newOwner = new OperationController()
    const old = observe(extractTemplateContent('system', 'old metrics', 100, 'Old run', false, oldOwner))
    await until(() => clients[0]?.body, 'old side call starts')
    const next = observe(extractTemplateContent('system', 'new metrics', 100, 'New run', false, newOwner))
    await until(() => clients[1]?.body, 'new side call starts')
    clients[1].answer('new', 9, 2)
    assert.equal((await promptly(next, 'new side call')).value, 'new')
    clients[0].answer('old', 99, 20)
    assert.equal((await promptly(old, 'old side call')).value, 'old')
    assert.deepEqual(getSideCalls(newOwner).map(c => [c.purpose, c.inputTokens]), [['New run', 9]], 'old completion cannot change the new run ledger')
    assert.deepEqual(getSideCalls(oldOwner).map(c => [c.purpose, c.inputTokens]), [['Old run', 99]])
  })
}

async function discoveryBoundaries() {
  const calls = []
  let sdkAnswer = () => Promise.resolve([])
  let intentAnswer = () => Promise.resolve([])
  await patched([
    [capabilities, 'searchReady', async () => { calls.push('ready') }],
    [sdkEmbedding, 'findSdkFunctionByEmbedding', (...args) => { calls.push('sdk embedding'); return sdkAnswer(...args) }],
    [intentEmbedding, 'findIntentFunctionByEmbedding', (...args) => { calls.push('intent embedding'); return intentAnswer(...args) }]
  ], async () => {
    for (const name of ['find_sdk_function', 'find_intent_function', 'unknown']) {
      calls.length = 0
      resetToolLog()
      const owner = new OperationController()
      owner.cancel()
      await cancelled(observe(discoveryToolResult(name, 'need', 1, owner)), name + ' entry boundary')
      assert.deepEqual(calls, [])
      assert.deepEqual(toolCalls(), [])
    }
    for (const [name, rejects] of [
      ['find_sdk_function', false],
      ['find_sdk_function', true],
      ['find_intent_function', false],
      ['find_intent_function', true]
    ]) {
      calls.length = 0
      resetToolLog()
      const pending = deferred(), entered = deferred(), owner = new OperationController()
      sdkAnswer = intentAnswer = () => { entered.resolve(); return pending.promise }
      const result = observe(discoveryToolResult(name, 'need', 1, owner))
      await promptly(entered.promise, name + ' reaches the embedding search')
      owner.cancel()
      const before = toolCalls()
      if (rejects) pending.reject(Error('late embedding failure'))
      else pending.resolve([])
      await cancelled(result, name + ' after the embedding search')
      assert.deepEqual(toolCalls(), before, 'cancelled discovery emits no late tool log')
      // Each tool searches its own kind only: no second search, and no other kind's lookup riding along.
      assert.deepEqual(calls, ['ready', name === 'find_sdk_function' ? 'sdk embedding' : 'intent embedding'])
    }
    sdkAnswer = () => Promise.resolve([])
    intentAnswer = () => Promise.resolve([])
    for (const name of ['find_sdk_function', 'find_intent_function']) {
      const body = JSON.parse(await discoveryToolResult(name, 'need'))
      assert.deepEqual(body.results, [], 'uncancelled discovery still returns results')
      assert.deepEqual(Object.keys(body), ['results'], name + ' answers its own results only')
    }
  })
}

// A search that cannot answer tells the model why instead of taking the generation down, and the Metrics tab shows it.
async function discoveryUnavailable() {
  const reasons = [
    ['the search model did not download, code 13', {ready: async () => { throw Error('the search model did not download, code 13') }}],
    ['the search model could not embed the query', {search: async () => { throw Error('the search model could not embed the query') }}]
  ]
  for (const [reason, fail] of reasons) {
    await patched([
      [capabilities, 'searchReady', fail.ready || (async () => {})],
      [sdkEmbedding, 'findSdkFunctionByEmbedding', fail.search || (async () => [])],
      [intentEmbedding, 'findIntentFunctionByEmbedding', fail.search || (async () => [])]
    ], async () => {
      for (const name of ['find_sdk_function', 'find_intent_function']) {
        resetToolLog()
        resetServiceHealth()
        const body = JSON.parse(await discoveryToolResult(name, 'need', 2))
        assert.ok(body.error.includes(reason), name + ': the model is told why: ' + body.error)
        assert.equal(body.results, undefined)
        const [call] = toolCalls()
        assert.equal(call.ok, false)
        assert.ok(call.note.includes(reason), 'the tool call says why: ' + call.note)
        const [note] = serviceNotes()
        assert.equal(note.service, SERVICE_SEARCH)
        assert.equal(note.failed, 1)
        assert.equal(note.lastError, reason)
      }
      // Cancelled while it fails: still the cancellation, not an answer.
      const owner = new OperationController()
      const failing = fail.ready ? [capabilities, 'searchReady', async () => { owner.cancel(); throw Error(reason) }]
        : [sdkEmbedding, 'findSdkFunctionByEmbedding', async () => { owner.cancel(); throw Error(reason) }]
      await patched([failing], async () => {
        await cancelled(observe(discoveryToolResult('find_sdk_function', 'need', 1, owner)), 'cancelled failing search')
      })
    })
  }
  // A registry the system refused: the intent tool says why without searching, the SDK tool still searches.
  await patched([
    [capabilities, 'searchReady', async () => {}],
    [registry, 'registryFailure', () => 'error 202: not a system app'],
    [sdkEmbedding, 'findSdkFunctionByEmbedding', async () => []],
    [intentEmbedding, 'findIntentFunctionByEmbedding', async () => { throw Error('the intents were searched') }]
  ], async () => {
    resetToolLog()
    const intents = JSON.parse(await discoveryToolResult('find_intent_function', 'need'))
    assert.ok(intents.error.includes('the phone\'s intents could not be read: error 202: not a system app'), intents.error)
    assert.deepEqual(JSON.parse(await discoveryToolResult('find_sdk_function', 'need')).results, [])
    assert.deepEqual(toolCalls().map(c => c.ok), [false, true])
  })
  // A search that answers counts as answered.
  await patched([
    [capabilities, 'searchReady', async () => {}],
    [intentEmbedding, 'findIntentFunctionByEmbedding', async () => []]
  ], async () => {
    resetServiceHealth()
    await discoveryToolResult('find_intent_function', 'need')
    assert.equal(serviceNotes()[0].answered, 1)
  })
}

// find_intent_function gives the cloud model 16 intents and the on-device model 8: its context is small.
async function intentLimitPerModel() {
  const limits = []
  const local = settings.useLocalModel
  await patched([
    [capabilities, 'searchReady', async () => {}],
    [intentEmbedding, 'findIntentFunctionByEmbedding', async (_need, limit) => { limits.push(limit); return [] }]
  ], async () => {
    try {
      settings.useLocalModel = () => false
      await discoveryToolResult('find_intent_function', 'need')
      settings.useLocalModel = () => true
      await discoveryToolResult('find_intent_function', 'need')
    } finally {
      settings.useLocalModel = local
    }
  })
  assert.deepEqual(limits, [16, 8])
}

async function cancelledDiscoveryCannotResumeGeneration() {
  for (const name of ['find_sdk_function', 'find_intent_function']) {
    const pending = deferred(), entered = deferred()
    await patched([
      [capabilities, 'searchReady', async () => {}],
      [sdkEmbedding, 'findSdkFunctionByEmbedding', () => { entered.resolve(); return pending.promise }],
      [intentEmbedding, 'findIntentFunctionByEmbedding', () => { entered.resolve(); return pending.promise }]
    ], async () => {
      await withTransport(async clients => {
        const owner = new OperationController(), progress = [], tokens = []
        const result = observe(generateProgram(request('discover'), t => tokens.push(t), p => progress.push({...p}), owner))
        await until(() => clients[0]?.body, 'discovery generation starts')
        clients[0].emit(sse({tool_calls: [{index: 0, id: 'lookup', type: 'function', function: {name, arguments: '{"need":"need"}'}}]}, 'tool_calls'))
        clients[0].finish()
        await promptly(entered.promise, name + ' discovery starts')
        owner.cancel()
        await cancelled(result, name + ' generation interrupted during discovery')
        const snapshot = progress.slice()
        resetToolLog()
        pending.resolve([])
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(clients.length, 1, 'late discovery cannot send another model round')
        assert.deepEqual(progress, snapshot, 'late discovery cannot publish progress')
        assert.deepEqual(tokens, [])
        assert.deepEqual(toolCalls(), [])
      })
    })
  }
}

async function typedWriterTurns() {
  const {ConversationTurnResponse: CodeResponse} = loadVera('codewriter/routing/CodeRequestRouter');
  const engine=new DeepSeekEngine(),requests=[],tokens=[]
  const selected=async task=>{
    requests.push(structuredClone(task))
    const answer=new CodeResponse()
    answer.text='return source only'
    answer.finishReason='stop'
    answer.metadata.inputTokens=7;answer.metadata.outputTokens=3
    return answer
  }
  await patched([[globalThis,'__veraHttp',()=>assert.fail('Injected writer must not use default inference')]],async()=>{
    const prepared=JSON.parse(JSON.stringify(engine.prepareCodeWorkflow(request('typed generation'))))
    const result=await engine.resumeCodeWorkflow(prepared,t=>tokens.push(t),()=>{},undefined,selected)
    assert.equal(requests.length,1)
    assert.equal('kind' in requests[0],false)
    assert.equal(requests[0].conversation.messages.at(-1).content,'typed generation')
    assert.equal(result.inputTokens,7);assert.equal(result.outputTokens,3)
    await engine.resumeCodeWorkflow(prepared,()=>{},()=>{},undefined,selected)
    assert.deepEqual(requests[0],requests[1],'Legacy tool workflow JSON resumes must match until coder response')
  })
}

async function inferenceServerContract() {
  const {inferencePrompt: chatPrefix, InferenceOptions} = loadVera('codewriter/inference/InferenceServer')
  const {createApplicationCodeRequestHandler} = loadVera('codewriter/CodeRequestHandlers')
  const {SectionInitialRequest} = loadVera('codewriter/routing/CodeRequestRouter')
  const {SectionWriterRequest} = loadVera('codewriter/routing/CodeRequestRouter')
  const engine = new DeepSeekEngine(), owner = new OperationController(), seen = []
  const server = engine.codeInferenceServer(owner)
  const task = Object.assign(new SectionInitialRequest(4321, true), {
    section: Object.assign(new SectionWriterRequest(), {language: 'language', prompt: 'task'})
  })
  await patched([[globalThis, '__veraHttp', () => {
    let receive
    return {
      on(_event, listener) { receive = listener }, off() {}, destroy() {},
      async requestInStream(_url, options) {
        seen.push(JSON.parse(options.extraData))
        const bytes = Buffer.from(sse({content: '```vera\nraw code\n```'}, 'length', {prompt_tokens: 11, completion_tokens: 5}))
        receive(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength))
        return 200
      }
    }
  }]], async () => {
    const raw = await server.complete(chatPrefix('system', 'user'), new InferenceOptions(321))
    assert.equal(raw.text, '```vera\nraw code\n```', 'HTTP server must not decode code')
    assert.equal(raw.inputTokens, 11)
    assert.equal(raw.outputTokens, 5)
    assert.equal(raw.finishReason, 'length')
    const decoded = await createApplicationCodeRequestHandler(server, owner)(task)
    assert.equal(decoded.text, 'raw code', 'application pipeline retains historical source extraction')
    assert.equal(seen.at(-1).max_tokens, 4321)
    assert.equal(seen.at(-1).stream, true)
    assert.equal(seen.at(-1).temperature, .2)
  })
  await patched([[globalThis, '__veraHttp', () => ({on() {}, off() {}, destroy() {},
    async requestInStream() { throw Error('HTTP offline') }})]], async () => {
    await assert.rejects(server.complete(chatPrefix('s', 'u'), new InferenceOptions(100)), /HTTP offline/)
    assert.equal((await createApplicationCodeRequestHandler(server, owner)(task)).text, null, 'historical application failure policy stays in pipeline')
  })
  const waiting = deferred(), started = deferred(); let destroyed = 0
  await patched([[globalThis, '__veraHttp', () => ({on() {}, off() {}, destroy() { destroyed++ },
    async requestInStream() { started.resolve(); return waiting.promise }})]], async () => {
    const pending = observe(server.complete(chatPrefix('s', 'u'), new InferenceOptions(100)))
    await started.promise
    owner.cancel()
    await cancelled(pending, 'inference cancellation')
    assert.equal(destroyed, 1)
    waiting.resolve(200)
  })
}

;(async () => {
  const tests = [inferenceServerContract, typedWriterTurns, cancellationContract, searchBudget, overlappingGenerations, sideCallsOverlap,
    cancellationDestroysTransport, oldCancellationCannotStopNew, sharedOwnerCancellation, cancellationBeforeStart,
    cancellationInsideCallbacks, isolatedSideCallLedgers, discoveryBoundaries, discoveryUnavailable, intentLimitPerModel,
    cancelledDiscoveryCannotResumeGeneration]
  let failures = 0
  await patched([[settings, 'getApiKey', () => 'sk-test'], [settings, 'hasApiKey', () => true], [settings, 'hasExaKey', () => true]], async () => {
    for (const test of tests) {
      try {
        await test()
        console.log('deepseek-guard-check: ' + test.name + ' ok')
      } catch (error) {
        failures++
        console.error('deepseek-guard-check: ' + test.name + ' FAIL', error)
      }
    }
  })
  assert.equal(failures, 0, 'request ownership regression failures')
  console.log('deepseek-guard-check: ok (' + tests.length + ' checks)')
})().catch(e => { console.error(e); process.exitCode = 1 }).finally(finish)
