'use strict'
const assert = require('node:assert/strict')
const {setTimeout: delay} = require('node:timers/promises')
const {loadVera} = require('./source-loader')
const {CloudChatCompletions} = loadVera('CloudChatCompletions')
const {cloudCompletionSettings, settings} = loadVera('SettingsStore')
const {discoveryToolResult, SEARCH_MIN_SCORE} = loadVera('harness/GenerationTools')
const {GenerationToolBox} = loadVera('harness/GenerationToolBox')
const {generateProgramCandidate} = loadVera('harness/AppGeneration')
const {AppModelCalls} = loadVera('harness/AppModelCalls')
const {GenerationToolResults, runGenerationLoop} = loadVera('harness/GenerationLoop')
const {appSourceCalls} = loadVera('SourceAppCalls')
const {inferencePrompt, InferenceOptions, InferenceSuffix} = loadVera('codewriter/inference/InferenceServer')
const {EXA_URL, SEARCH_TOOL_NAME} = loadVera('VeraWebSearch')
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

function generate(user, options, onToken, owner, onProgress, models) {
  return generateProgramCandidate('system', user, '', '', options, onToken, owner,
    false, [], onProgress, models)
}

function sse(delta, finishReason = null, usage) {
  return 'data: ' + JSON.stringify({choices: [{delta, finish_reason: finishReason}], ...(usage ? {usage} : {})}) + '\n\n'
}

function transport() {
  const response = deferred()
  let listener
  let queued
  const client = {
    destroyed: 0,
    detached: 0,
    settled: false,
    body: null,
    on(event, callback) {
      assert.equal(event, 'dataReceive')
      listener = callback
      queued = callback
    },
    off(event) {
      assert.equal(event, 'dataReceive')
      client.detached++
      listener = undefined
    },
    destroy() { client.destroyed++ },
    request(url, options) {
      client.body = JSON.parse(options.extraData)
      client.url = url
      client.authorization = options.header.Authorization
      return response.promise
    },
    requestInStream(url, options) { return client.request(url, options) },
    emit(text, late = false) {
      const bytes = typeof text === 'string' ? new TextEncoder().encode(text) : text
      const callback = late ? queued : listener
      assert.equal(typeof callback, 'function', 'transport callback is available')
      callback(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength))
    },
    finish(code = 200) {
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
        assert.equal(client.detached, client.url === EXA_URL ? 0 : 1, 'each stream listener is detached exactly once')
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
  await withTransport(async clients => {
    const owner = new OperationController(), rounds = [], tokens = [], uiSelected = ['Timer']
    const startBefore = Date.now()
    const result = observe(generateProgramCandidate('system', 'x', '', '', new InferenceOptions(100, true),
      token => tokens.push(token), owner, false, uiSelected, p => { if (p.phase === 'request') rounds.push(p.round) }))
    const startAfter = Date.now()
    let activityBefore, activityAfter, contentBefore, contentAfter
    const firstContent = 'Checking the latest facts.'
    uiSelected[0] = 'Spinner'
    const modelCalls = () => clients.filter(c => c.body?.stream === true)
    const searches = () => clients.filter(c => c.url === EXA_URL)
    const counts = [3, 2, 1, 1]
    let nextId = 0
    for (const [round, count] of counts.entries()) {
      await until(() => modelCalls()[round], 'generation tool round ' + (round + 1))
      const client = modelCalls()[round]
      const toolCalls = Array.from({length: count}, (_, index) => {
        const id = nextId++
        return {index, id: 'c' + id, function: {name: SEARCH_TOOL_NAME, arguments: JSON.stringify({query: 'q' + id})}}
      })
      if (round === 0) {
        toolCalls.push({index: count, id: 'ui', function: {name: 'find_ui_component', arguments: '{"need":"timer"}'}})
      }
      if (round === 0) {
        await delay(15)
        activityBefore = Date.now()
        client.emit(sse({reasoning_content: 'lookup first'}))
        activityAfter = Date.now()
        await delay(15)
        contentBefore = Date.now()
        client.emit(sse({content: firstContent}))
        contentAfter = Date.now()
      }
      client.emit(sse({tool_calls: toolCalls}, 'tool_calls',
        {prompt_tokens: 7, completion_tokens: 3, prompt_cache_hit_tokens: 2}))
      client.finish()
      if (round === 0) {
        await until(() => searches().length >= 2, 'allowed web searches start')
        searches().forEach(search => search.finish({responseCode: 200, result: JSON.stringify({results: [
          {title: 'Store', url: 'https://example.com', text: 'Price 187.40 USD'}
        ]})}))
      }
    }
    await until(() => modelCalls()[4], 'forced final round starts')
    // Keep even the final request's own prefill outside the first round's timing window.
    await delay(activityAfter - startBefore + 15)
    const answer = 'Answer:\n```vera\nreturn source only\n```'
    modelCalls()[4].answer(answer, 11, 5, 4)
    const completed = await promptly(result, 'program generation')
    if (completed.error) throw completed.error
    const generation = completed.value
    assert.equal(generation.text, 'return source only')
    assert.deepEqual(tokens, [firstContent, answer], 'intermediate text streams but does not become the returned source')
    // Bound the timing by the synchronous first-round chunks, not any later round's request or content.
    assert.ok(generation.prefillMs >= activityBefore - startAfter && generation.prefillMs <= activityAfter - startBefore,
      'prefill measures generation start to first activity')
    assert.ok(generation.thinkMs >= contentBefore - activityAfter && generation.thinkMs <= contentAfter - activityBefore,
      'think time measures first activity to first content')
    assert.deepEqual([generation.inputTokens, generation.outputTokens, generation.cacheHitTokens, generation.toolRounds], [39, 17, 12, 4])
    assert.equal(generation.finishReason, 'stop')
    assert.deepEqual(rounds, [1, 2, 3, 4, 5])
    assert.equal(owner.callbacks.length, 0, 'successful generation releases the owner listener')
    assert.deepEqual(searches().map(c => c.body.query), ['q0', 'q1'], 'only the first two web searches run')
    const bodies = modelCalls().map(c => c.body)
    assert.deepEqual(bodies.map(b => b.tools.some(t => t.function.name === SEARCH_TOOL_NAME)), [true, false, false, false, false])
    assert.deepEqual(bodies.map(b => b.tool_choice ?? 'auto'), ['auto', 'auto', 'auto', 'auto', 'none'])
    assert.deepEqual(bodies.at(-1).tools, bodies.at(-2).tools, 'forced final round keeps the declarations')
    assert.match(bodies.at(-1).messages.at(-1).content, /lookup budget.*used up/)
    const replies = bodies.at(-1).messages.filter(m => m.role === 'tool')
    assert.deepEqual(replies.map(m => m.tool_call_id), ['c0', 'c1', 'c2', 'ui', 'c3', 'c4', 'c5', 'c6'])
    for (const reply of replies.slice(0, 2)) assert.match(reply.content, /Price 187\.40 USD/)
    const uiReply = JSON.parse(replies[3].content).results
    assert.match(uiReply, /ui\.Spinner\(/)
    assert.doesNotMatch(uiReply, /ui\.Timer\(/, 'later caller changes do not affect the in-flight UI selection')
    for (const rejected of [replies[2], ...replies.slice(4)]) assert.match(rejected.content, /search budget.*used up/)
  })
}

async function overlappingGenerations() {
  await withTransport(async clients => {
    const aTokens = [], bTokens = [], aProgress = [], bProgress = []
    const a = observe(generate('old', new InferenceOptions(100, true), t => aTokens.push(t), new OperationController(), p => aProgress.push({...p})))
    await until(() => clients[0]?.body, 'first generation starts')
    const aBytes = new TextEncoder().encode(sse({content: 'old café'}))
    const split = aBytes.indexOf(0xc3) + 1
    clients[0].emit(aBytes.slice(0, split))
    const options = Object.assign(new InferenceOptions(200), {temperature: .7})
    const b = observe(generate('new', options, t => bTokens.push(t), new OperationController(), p => bProgress.push({...p})))
    await until(() => clients[1]?.body, 'second generation starts')
    assert.deepEqual(clients.map(({body}) => [body.max_tokens, body.thinking.type, body.temperature]), [[100, 'enabled', .2], [200, 'disabled', .7]])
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
    const bSnapshot = [bTokens.slice(), bProgress.slice()]
    clients[1].emit(sse({content: 'queued after success', reasoning_content: 'late'}), true)
    clients[0].answer(' result', 11, 3, 5)
    const old = (await promptly(a, 'old generation')).value
    assert.equal(old.text, 'old café result')
    assert.deepEqual([old.inputTokens, old.outputTokens, old.cacheHitTokens, old.finishReason], [11, 3, 5, 'stop'])
    assert.deepEqual([newer.inputTokens, newer.outputTokens, newer.cacheHitTokens, newer.finishReason], [22, 7, 12, 'stop'])
    assert.deepEqual(aTokens, ['old café', ' result'])
    assert.deepEqual(bTokens, ['new ', 'result'])
    assert.deepEqual([bTokens, bProgress], bSnapshot, 'queued callbacks after success are ignored')
    assert.deepEqual(aProgress.map(p => p.phase), ['request', 'thinking'])
    assert.deepEqual(bProgress.map(p => p.phase), ['request', 'thinking'])
  })
}

async function sideCallsOverlap() {
  await withTransport(async clients => {
    const owner = new OperationController(), models = new AppModelCalls()
    const tokens = [], progress = [], sketchText = []
    const generation = observe(generate('program', new InferenceOptions(100, true), t => tokens.push(t), owner, p => progress.push({...p}), models))
    await until(() => clients[0]?.body, 'generation starts')
    const line = sse({content: 'program '})
    clients[0].emit(line.slice(0, 17))
    const sketch = observe(models.plan('system', 'sketch', text => sketchText.push(text), false, owner))
    const template = observe(models.extractText('system', 'template', 100, 'Text for the blocks', owner))
    await until(() => clients.length === 3 && clients.every(c => c.body), 'side calls overlap generation')
    assert.equal(clients.length, 3)
    assert.equal(clients[0].body.thinking.type, 'enabled')
    assert.equal(clients[1].body.thinking.type, 'disabled')
    assert.equal(clients[2].body.thinking.type, 'disabled')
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
    assert.equal(result.inputTokens, 17, 'side calls do not alter generation metrics')
    assert.deepEqual(models.measurements().map(c => [c.purpose, c.inputTokens, c.ok]), [
      ['Text for the blocks', 2, true], ['Plan of needs', 3, true]
    ])
  })
}

const operations = [
  ['generate', (models, owner, tokens, progress) => generate('generate', new InferenceOptions(100), t => tokens.push(t), owner, p => progress.push({...p}), models)],
  ['sketch', (models, owner, tokens) => models.plan('system', 'sketch', t => tokens.push(t), false, owner)],
  ['template', (models, owner) => models.extractText('system', 'template', 100, 'Text', owner)]
]

async function cancellationDestroysTransport() {
  for (const [name, start] of operations) {
    await withTransport(async clients => {
      const owner = new OperationController(), models = new AppModelCalls()
      const tokens = [], progress = []
      const result = observe(start(models, owner, tokens, progress))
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
      assert.equal(owner.callbacks.length, 0, 'owner listener is released')
      clients[0].finish()
      await new Promise(resolve => setImmediate(resolve))
      assert.deepEqual(models.measurements(), [], 'late cancelled work is not recorded as a fallback')
    })
  }
}

async function oldCancellationCannotStopNew() {
  await withTransport(async clients => {
    const oldOwner = new OperationController(), newOwner = new OperationController()
    const tokens = []
    const engine = new CloudChatCompletions(cloudCompletionSettings(), t => tokens.push(t))
    const old = observe(engine.complete(inferencePrompt('', 'old'), new InferenceOptions(100), oldOwner))
    await until(() => clients[0]?.body, 'old request starts')
    clients[0].emit(sse({content: 'old'}))
    const next = observe(engine.complete(inferencePrompt('', 'new'), new InferenceOptions(100), newOwner))
    await until(() => clients[1]?.body, 'new request starts')
    oldOwner.cancel()
    await cancelled(old, 'old request')
    assert.equal(clients[1].destroyed, 0, 'old owner cannot destroy the new transport')
    clients[0].emit(sse({content: 'late old', reasoning_content: 'late'}), true)
    clients[0].finish()
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(clients[1].destroyed, 0, 'old finally cannot clean up the new transport')
    clients[1].answer('new source', 31, 9, 4)
    const result = (await promptly(next, 'new request')).value
    assert.equal(result.text, 'new source')
    assert.deepEqual([result.inputTokens, result.outputTokens, result.cacheHitTokens], [31, 9, 4])
    assert.deepEqual(tokens, ['old', 'new source'])
    assert.equal(newOwner.isCancelled(), false, 'completion does not cancel the caller')
    assert.equal(newOwner.callbacks.length, 0, 'successful owner listener is released')
  })
}

async function cancellationBeforeStart() {
  await withTransport(async clients => {
    const owner = new OperationController(), models = new AppModelCalls()
    owner.cancel()
    for (const [name, start] of operations) {
      await cancelled(observe(start(models, owner, [], [])), name + ' pre-cancelled owner')
    }
    const engine = new CloudChatCompletions(cloudCompletionSettings(), () => assert.fail('cancelled token'))
    const prompt = inferencePrompt('', 'cancelled'), options = new InferenceOptions(100)
    await cancelled(observe(engine.complete(prompt, options, owner)), 'direct inference with pre-cancelled owner')
    const immediateOwner = new OperationController()
    const immediate = observe(engine.complete(prompt, options, immediateOwner))
    immediateOwner.cancel()
    await cancelled(immediate, 'cancelled before opening transport')
    assert.equal(clients.length, 0, 'cancelled operations never create a transport')
  })
}

async function cancellationInsideCallbacks() {
  for (const phase of ['token', 'thinking']) {
    await withTransport(async clients => {
      const owner = new OperationController()
      const tokens = [], progress = []
      const result = observe(generate(phase, new InferenceOptions(100), token => {
        tokens.push(token)
        if (phase === 'token') owner.cancel()
      }, owner, p => {
        progress.push(p.phase)
        if (phase === 'thinking' && p.phase === 'thinking') owner.cancel()
      }))
      await until(() => clients[0]?.body, phase + ' callback request starts')
      clients[0].emit(sse(phase === 'token' ? {content: 'first'} : {reasoning_content: 'reason', content: 'must not arrive'}) + sse({content: 'second'}))
      await cancelled(result, phase + ' callback cancellation')
      assert.deepEqual(tokens, phase === 'token' ? ['first'] : [], 'rest of the same chunk is ignored')
      assert.deepEqual(progress, phase === 'thinking' ? ['request', 'thinking'] : ['request'])
    })
  }
}

async function scopedSideCalls() {
  await withTransport(async clients => {
    const owner = new OperationController()
    const oldModels = new AppModelCalls(), newModels = new AppModelCalls()
    const old = observe(oldModels.extractText('system', 'old metrics', 100, 'Old run', owner))
    await until(() => clients[0]?.body, 'old side call starts')
    const next = observe(newModels.extractText('system', 'new metrics', 100, 'New run', owner))
    await until(() => clients[1]?.body, 'new side call starts')
    clients[1].answer('new', 9, 2, 4)
    assert.equal((await promptly(next, 'new side call')).value, 'new')
    assert.deepEqual(oldModels.measurements(), [], 'pending calls do not publish metrics')
    clients[0].answer('old', 99, 20)
    assert.equal((await promptly(old, 'old side call')).value, 'old')
    const metrics = models => models.measurements().map(c => [c.purpose, c.inputTokens, c.outputTokens, c.cachedTokens])
    assert.deepEqual(metrics(newModels), [['New run', 9, 2, 4]], 'old completion cannot alter a new run ledger')
    assert.deepEqual(metrics(oldModels), [['Old run', 99, 20, 0]])
    assert.deepEqual(metrics(new AppModelCalls()), [])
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

// Both searches give the cloud model 16 and the on-device model 8 (its context is small), with the same least similarity.
async function intentLimitPerModel() {
  const asked = []
  const local = settings.useLocalModel
  await patched([
    [capabilities, 'searchReady', async () => {}],
    [intentEmbedding, 'findIntentFunctionByEmbedding', async (_need, limit, minScore) => { asked.push(['intent', limit, minScore]); return [] }],
    [sdkEmbedding, 'findSdkFunctionByEmbedding', async (_need, limit, _only, minScore) => { asked.push(['sdk', limit, minScore]); return [] }]
  ], async () => {
    try {
      for (const onPhone of [false, true]) {
        settings.useLocalModel = () => onPhone
        await discoveryToolResult('find_intent_function', 'need')
        await discoveryToolResult('find_sdk_function', 'need')
      }
    } finally {
      settings.useLocalModel = local
    }
  })
  assert(SEARCH_MIN_SCORE > 0 && SEARCH_MIN_SCORE < 1, 'a least similarity is set')
  assert.deepEqual(asked, [['intent', 16, SEARCH_MIN_SCORE], ['sdk', 16, SEARCH_MIN_SCORE],
    ['intent', 8, SEARCH_MIN_SCORE], ['sdk', 8, SEARCH_MIN_SCORE]])
}

// Below the least similarity nothing is returned, above it at most the limit, best first.
async function searchKeepsOnlyNearCandidates() {
  const intents = [0.9, 0.7, 0.65, 0.5].map(score => new intentEmbedding.ScoredIntent({kind: 'raw', name: 's' + score}, score))
  const names = list => list.map(e => e.name)
  assert.deepEqual(names(intentEmbedding.nearestIntents(intents, 16, 0.64)), ['s0.9', 's0.7', 's0.65'])
  assert.deepEqual(names(intentEmbedding.nearestIntents(intents, 2, 0.64)), ['s0.9', 's0.7'])
  assert.deepEqual(intentEmbedding.nearestIntents(intents, 16, 0.95), [])
  assert.equal(intentEmbedding.nearestIntents(intents, 16, Number.NEGATIVE_INFINITY).length, 4)
  const sdk = [0.8, 0.66, 0.6].map(score => new sdkEmbedding.ScoredSdk({kit: 'K', module: 'm', name: 'f' + score}, score))
  assert.deepEqual(names(sdkEmbedding.nearestSdk(sdk, 16, 0.64)), ['f0.8', 'f0.66'])
  assert.deepEqual(sdkEmbedding.nearestSdk(sdk, 16, 0.9), [])
}

async function cancelledDiscoveryCannotResumeGeneration() {
  for (const name of ['find_sdk_function', 'find_intent_function']) {
    const pending = deferred(), entered = deferred()
    const search = need => { entered.resolve(need); return pending.promise }
    await patched([
      [capabilities, 'searchReady', async () => {}],
      [sdkEmbedding, 'findSdkFunctionByEmbedding', search],
      [intentEmbedding, 'findIntentFunctionByEmbedding', search]
    ], async () => {
      await withTransport(async clients => {
        const owner = new OperationController(), progress = [], tokens = []
        const result = observe(generate('discover', new InferenceOptions(100), t => tokens.push(t), owner, p => progress.push({...p})))
        await until(() => clients[0]?.body, 'discovery generation starts')
        clients[0].emit(sse({tool_calls: [{index: 0, id: 'lookup', function: {name, arguments: '{"need":'}}]}))
        clients[0].emit(sse({tool_calls: [{index: 0, function: {arguments: '"need"}'}}]}, 'tool_calls'))
        clients[0].finish()
        assert.equal(await promptly(entered.promise, name + ' discovery starts'), 'need', 'fragmented tool arguments are reassembled')
        assert.deepEqual(progress.map(p => [p.phase, p.round, p.tool, p.need]), [
          ['request', 1, '', ''], ['tool', 1, name, 'need']
        ])
        const snapshot = progress.slice()
        resetToolLog()
        owner.cancel()
        try {
          await cancelled(result, name + ' generation interrupted before discovery settles')
          assert.equal(owner.callbacks.length, 0, 'discovery cancellation releases the owner listener')
        } finally {
          pending.resolve([])
        }
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(clients.length, 1, 'late discovery cannot send another model round')
        assert.deepEqual(progress, snapshot, 'late discovery cannot publish progress')
        assert.deepEqual(tokens, [])
        assert.deepEqual(toolCalls(), [])
      })
    })
  }
}

async function generationSnapshotsInputs() {
  const owner = new OperationController(), seen = []
  const input = inferencePrompt('instructions', 'original request', 'prefix')
  const options = Object.assign(new InferenceOptions(1234, true), {
    temperature: .7, tools: new GenerationToolBox(false, ['Timer']).declarations(true, false)
  })
  const call = {id: 'lookup', name: 'find_ui_component', arguments: '{"need":"timer"}'}
  const executor = {async complete(prompt, options, cancellation) {
    assert.strictEqual(cancellation, owner)
    seen.push({prompt, options})
    if (options.observation.index === 1) {
      return Object.assign(new InferenceSuffix(), {reasoning: 'lookup first', finishReason: 'tool_calls', toolCalls: [call]})
    }
    return Object.assign(new InferenceSuffix(), {text: 'return source only', finishReason: 'stop'})
  }}
  const policy = {
    beforeTurn() {},
    async afterTurn(round, turn) {
      if (round !== 1) return null
      assert.deepEqual(turn.toolCalls, [call])
      return new GenerationToolResults('', turn.reasoning, ['Timer declaration'])
    }
  }
  const run = () => runGenerationLoop(input, options, executor, owner, policy)
  await run()
  assert.deepEqual(input.messages, [{role: 'system', content: 'instructions'}, {role: 'user', content: 'original request'}],
    'tool results do not mutate the original prompt')
  const pending = run()
  input.messages[1].content = 'changed request'
  input.assistantPrefill = 'changed prefix'
  options.maxOutputTokens = 1; options.temperature = .1; options.thinking = false
  options.tools[0].function.name = 'changed tool'; options.tools.length = 0
  const suffix = await pending
  assert.deepEqual([suffix.text, suffix.finishReason], ['return source only', 'stop'])
  assert.deepEqual(seen.map(c => c.prompt.assistantPrefill), ['prefix', 'prefix', 'prefix', 'prefix'])
  assert.deepEqual(seen[1].prompt.messages, [
    {role: 'system', content: 'instructions'}, {role: 'user', content: 'original request'},
    {role: 'assistant', content: '', reasoning_content: 'lookup first', tool_calls: [{id: call.id, type: 'function', function: {name: call.name, arguments: call.arguments}}]},
    {role: 'tool', tool_call_id: call.id, content: 'Timer declaration'}
  ])
  for (const {options} of seen) {
    assert.deepEqual([options.maxOutputTokens, options.temperature, options.thinking, options.toolChoice], [1234, .7, true, 'auto'])
    assert.deepEqual(options.tools.map(t => t.function.name), ['find_sdk_function', 'find_intent_function', 'find_ui_component'])
  }
  assert.deepEqual(seen.slice(0, 2), seen.slice(2), 'later changes to the caller inputs do not change the in-flight snapshot')
  assert.equal(owner.callbacks.length, 0, 'successful generations release the owner listener')
  owner.cancel()
  await assert.rejects(run(), {name: 'OperationCancelledError'})
  assert.equal(seen.length, 4, 'cancelled generation never reaches inference')
}

async function inferenceServerContract() {
  const {SectionInitialRequest, SectionWriterRequest} = loadVera('codewriter/routing/CodeRequestRouter')
  const server = new CloudChatCompletions(cloudCompletionSettings()), owner = new OperationController(), seen = []
  const models = new AppModelCalls()
  const handler = models.codeWriter(owner)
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
    const raw = await server.complete(inferencePrompt('system', 'user'), new InferenceOptions(321), owner)
    assert.equal(raw.text, '```vera\nraw code\n```', 'HTTP server must not decode code')
    assert.equal(raw.inputTokens, 11)
    assert.equal(raw.outputTokens, 5)
    assert.equal(raw.finishReason, 'length')
    assert.deepEqual(models.measurements(), [], 'raw inference does not publish application metrics')
    const decoded = await handler(task)
    assert.equal(decoded.text, 'raw code', 'application pipeline retains historical source extraction')
    assert.equal(seen.at(-1).max_tokens, 4321)
    assert.equal(seen.at(-1).stream, true)
    assert.equal(seen.at(-1).temperature, .2)
    assert.deepEqual(models.measurements().map(c => [c.inputTokens, c.outputTokens, c.ok]), [[11, 5, true]])
  })
  await patched([[globalThis, '__veraHttp', () => ({on() {}, off() {}, destroy() {},
    async requestInStream() { throw Error('HTTP offline') }})]], async () => {
    await assert.rejects(server.complete(inferencePrompt('s', 'u'), new InferenceOptions(100), owner), /HTTP offline/)
    assert.equal((await handler(task)).text, null, 'historical application failure policy stays in pipeline')
    assert.deepEqual(models.measurements().map(c => c.ok), [true, false])
  })
}

async function operationKeepsCloudSettings() {
  const {SectionInitialRequest, SectionWriterRequest} = loadVera('codewriter/routing/CodeRequestRouter')
  const owner = new OperationController()
  let model = 'deepseek-a', key = 'fixture-a', url = 'https://api.deepseek.com', effort = 'high'
  await patched([[settings, 'getCloudModel', () => model], [settings, 'getApiKey', () => key],
    [settings, 'getBaseUrl', () => url], [settings, 'getReasoningEffort', () => effort],
    [settings, 'useLocalModel', () => false]], () => withTransport(async clients => {
    const models = new AppModelCalls()
    const candidate = (calls, edits = false) => generateProgramCandidate('system', 'build', '', '',
      new InferenceOptions(100, true), () => {}, owner, edits, [], undefined, calls)
    const reply = async (call, index) => {
      const answer = observe(call)
      await until(() => clients[index]?.body, 'cloud request ' + index)
      clients[index].answer('candidate')
      const completed = await promptly(answer, 'cloud response ' + index)
      if (completed.error) throw completed.error
    }
    model = 'other-b'; key = 'fixture-b'; url = 'https://example.test/v1'; effort = 'low'
    await reply(candidate(models), 0)
    await reply(candidate(models, true), 1)
    const task = Object.assign(new SectionInitialRequest(100, true), {
      section: Object.assign(new SectionWriterRequest(), {language: 'language', prompt: 'task'})
    })
    await reply(models.codeWriter(owner)(task), 2)
    await reply(models.extractText('s', 'u', 100, 'Blocks', owner), 3)
    await reply(appSourceCalls(owner, models).askJson('s', 'u'), 4)
    await reply(models.plan('s', 'u', () => {}, true, owner), 5)
    await reply(candidate(new AppModelCalls()), 6)
    for (const client of clients.slice(0, 6)) {
      assert.equal(client.body.model, 'deepseek-a')
      assert.equal(client.url, 'https://api.deepseek.com/chat/completions')
      assert.equal(client.authorization, 'Bearer fixture-a')
      assert(client.body.thinking, 'old operation keeps the original provider dialect')
    }
    assert.equal(clients[1].body.tool_choice, 'none')
    assert.equal(clients[1].body.reasoning_effort, 'high')
    assert(models.measurements().every(c => c.model === 'deepseek-a'))
    const next = clients[6]
    assert.equal(next.body.model, 'other-b')
    assert.equal(next.url, 'https://example.test/v1/chat/completions')
    assert.equal(next.authorization, 'Bearer fixture-b')
    assert.equal(next.body.reasoning_effort, 'low')
    assert(!('thinking' in next.body))
  }))
}

;(async () => {
  const tests = [inferenceServerContract, operationKeepsCloudSettings, generationSnapshotsInputs, cancellationContract, searchBudget, overlappingGenerations, sideCallsOverlap,
    cancellationDestroysTransport, oldCancellationCannotStopNew, cancellationBeforeStart,
    cancellationInsideCallbacks, scopedSideCalls, discoveryBoundaries, discoveryUnavailable, intentLimitPerModel, searchKeepsOnlyNearCandidates,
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
})().catch(e => { console.error(e); process.exitCode = 1 })
