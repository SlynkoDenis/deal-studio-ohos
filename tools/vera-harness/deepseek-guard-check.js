'use strict'
// Guard tests for the consolidated model layer: discovery, streaming transport, gateway routing, cancellation and the
// shared code-generation tool loop. Deterministic host checks; no network or device.
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {settings} = loadVera('SettingsStore')
const {OperationController} = loadVera('OperationCancellation')
const {ModelGateway, SettingsModelView} = loadVera('harness/model/ModelGateway')
const {InferencePrompt, InferenceOptions, InferenceSuffix, InferenceUnsupportedError, ModelCallSpend} = loadVera('harness/model/Inference')
const {ChatEndpoint} = loadVera('harness/model/cloud/ChatEndpoint')
const {ChatCompletionsTransport, ChatHttpError} = loadVera('harness/model/cloud/ChatCompletionsTransport')
const {CodeGenHarness, GenerationRequest} = loadVera('harness/CodeGenHarness')
const {discoveryToolResult, SEARCH_MIN_SCORE, SEARCH_MIN_SCORE_AGAIN} = loadVera('harness/Discovery')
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
  } finally { clearTimeout(timer) }
}
async function until(predicate, label) {
  const deadline = Date.now() + 500
  while (!predicate()) {
    assert.ok(Date.now() < deadline, label + ' did not start promptly')
    await new Promise(resolve => setImmediate(resolve))
  }
}
function observe(promise) { return promise.then(value => ({value}), error => ({error})) }
async function cancelled(outcome, label) {
  const result = await promptly(outcome, label)
  assert.equal(result.error?.name, 'OperationCancelledError', label)
  assert.equal(result.error.message, 'Operation cancelled', label)
}
async function patched(changes, run) {
  const originals = changes.map(([object, key]) => Object.getOwnPropertyDescriptor(object, key))
  changes.forEach(([object, key, value]) => { object[key] = value })
  try { return await run() } finally {
    changes.forEach(([object, key], i) => {
      if (originals[i]) Object.defineProperty(object, key, originals[i])
      else delete object[key]
    })
  }
}
function configureCloud() {
  settings.model = 'deepseek-flash'; settings.baseUrl = 'https://api.deepseek.com'; settings.apiKey = 'sk-test'
  settings.loaded = true; settings.root = ''; settings.localModel = ''
  settings.getReasoningEffort = () => 'low'
  settings.isDeepSeek = () => true
  settings.cloudIsDeepSeek = () => true
  settings.hasApiKey = () => true
  settings.hasExaKey = () => false
}
function request(prompt) { return Object.assign(new GenerationRequest(), {userPrompt: prompt}) }
function sse(delta, finishReason = null, usage) {
  return 'data: ' + JSON.stringify({choices: [{delta, finish_reason: finishReason}], ...(usage ? {usage} : {})}) + '\n\n'
}
function fakeClient(handler) {
  const client = {destroyed: 0, detached: 0, listened: 0, data: null, handler}
  client.on = (event, callback) => { assert.equal(event, 'dataReceive'); client.listened++; client.data = callback }
  client.off = (event) => { assert.equal(event, 'dataReceive'); client.detached++ }
  client.destroy = () => { client.destroyed++ }
  client.requestInStream = async (url, options) => { client.url = url; client.options = options; return handler(client) }
  return client
}
function streamReply(client, pieces, finish = 'stop', usage = {prompt_tokens: 4, completion_tokens: 2, prompt_cache_hit_tokens: 1}) {
  if (client.destroyed > 0) return 200
  for (const piece of pieces) {
    const delta = typeof piece === 'string' ? {content: piece} : piece
    const bytes = Buffer.from(sse(delta, null, null))
    client.data(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.length))
  }
  const tail = Buffer.from(sse({}, finish, usage) + 'data: [DONE]\n\n')
  client.data(tail.buffer.slice(tail.byteOffset, tail.byteOffset + tail.length))
  return 200
}

async function discoveryChecks() {
  const calls = []
  let sdkAnswer = () => Promise.resolve([])
  let intentAnswer = () => Promise.resolve([])
  await patched([
    [capabilities, 'searchReady', async () => { calls.push('ready') }],
    [sdkEmbedding, 'findSdkFunctionByEmbedding', (...args) => { calls.push('sdk embedding'); return sdkAnswer(...args) }],
    [intentEmbedding, 'findIntentFunctionByEmbedding', (...args) => { calls.push('intent embedding'); return intentAnswer(...args) }]
  ], async () => {
    for (const name of ['find_sdk_function', 'find_intent_function', 'unknown']) {
      calls.length = 0; resetToolLog()
      const owner = new OperationController(); owner.cancel()
      await cancelled(observe(discoveryToolResult(name, 'need', 1, owner)), name + ' entry boundary')
      assert.deepEqual(calls, []); assert.deepEqual(toolCalls(), [])
    }
    for (const [name, rejects] of [['find_sdk_function', false], ['find_sdk_function', true], ['find_intent_function', false], ['find_intent_function', true]]) {
      calls.length = 0; resetToolLog()
      const pending = deferred(), entered = deferred(), owner = new OperationController()
      sdkAnswer = intentAnswer = () => { entered.resolve(); return pending.promise }
      const result = observe(discoveryToolResult(name, 'need', 1, owner))
      await promptly(entered.promise, name + ' reaches the embedding search')
      owner.cancel(); const before = toolCalls()
      if (rejects) pending.reject(Error('late embedding failure')); else pending.resolve([])
      await cancelled(result, name + ' after the embedding search')
      assert.deepEqual(toolCalls(), before)
      assert.deepEqual(calls, ['ready', name === 'find_sdk_function' ? 'sdk embedding' : 'intent embedding'])
    }
    sdkAnswer = () => Promise.resolve([]); intentAnswer = () => Promise.resolve([])
    for (const name of ['find_sdk_function', 'find_intent_function']) {
      const body = JSON.parse(await discoveryToolResult(name, 'need'))
      assert.deepEqual(body.results, []); assert.deepEqual(Object.keys(body), ['results'])
    }
  })
  for (const [reason, fail] of [
    ['the search model did not download, code 13', {ready: async () => { throw Error('the search model did not download, code 13') }}],
    ['the search model could not embed the query', {search: async () => { throw Error('the search model could not embed the query') }}]
  ]) {
    await patched([
      [capabilities, 'searchReady', fail.ready || (async () => {})],
      [sdkEmbedding, 'findSdkFunctionByEmbedding', fail.search || (async () => [])],
      [intentEmbedding, 'findIntentFunctionByEmbedding', fail.search || (async () => [])]
    ], async () => {
      for (const name of ['find_sdk_function', 'find_intent_function']) {
        resetToolLog(); resetServiceHealth()
        const body = JSON.parse(await discoveryToolResult(name, 'need', 2))
        assert.ok(body.error.includes(reason)); assert.equal(body.results, undefined)
        assert.equal(toolCalls()[0].ok, false)
        const [note] = serviceNotes(); assert.equal(note.service, SERVICE_SEARCH); assert.equal(note.failed, 1); assert.equal(note.lastError, reason)
      }
    })
  }
  const asked = []
  await patched([
    [capabilities, 'searchReady', async () => {}],
    [intentEmbedding, 'findIntentFunctionByEmbedding', async (_need, limit, minScore) => { asked.push(['intent', limit, minScore]); return [] }],
    [sdkEmbedding, 'findSdkFunctionByEmbedding', async (_need, limit, _only, minScore) => { asked.push(['sdk', limit, minScore]); return [] }]
  ], async () => {
    for (const local of [false, true]) {
      await discoveryToolResult('find_intent_function', 'need', 0, undefined, undefined, undefined, SEARCH_MIN_SCORE, local)
      await discoveryToolResult('find_sdk_function', 'need', 0, undefined, undefined, undefined, SEARCH_MIN_SCORE, local)
    }
  })
  assert.deepEqual(asked, [
    ['intent', 16, SEARCH_MIN_SCORE], ['sdk', 16, SEARCH_MIN_SCORE],
    ['intent', 8, SEARCH_MIN_SCORE], ['sdk', 8, SEARCH_MIN_SCORE]
  ])
}

async function transportChecks() {
  configureCloud()
  let client = null
  await patched([[globalThis, '__veraHttp', () => {
    client = fakeClient(c => streamReply(c, ['Hi', {content: ' there', reasoning_content: 'why'},
      {tool_calls: [{index: 0, id: 'call-1', function: {name: 'find_sdk_function', arguments: '{"need":'}}]},
      {tool_calls: [{index: 0, function: {arguments: '"battery"}'}}]}]))
    return client
  }]], async () => {
    const endpoint = new ChatEndpoint('https://api.deepseek.com/', 'sk-test', 'deepseek-flash', 'DeepSeek', 'deepseek', 'low')
    const transport = new ChatCompletionsTransport(endpoint)
    const pieces = []
    const options = new InferenceOptions(100, true)
    options.temperature = 0.3
    options.tools = [{type: 'function', function: {name: 'find_sdk_function'}}]
    options.toolChoice = 'none'
    options.topLogprobs = 5
    options.observer = {onText: p => pieces.push(p), onReasoning: () => {}, onActivity: () => {}}
    const suffix = await transport.complete(InferencePrompt.withSystemUser('SYS', 'USER'), options)
    const sent = JSON.parse(client.options.extraData)
    assert.equal(client.url, 'https://api.deepseek.com/chat/completions')
    assert.equal(sent.stream, true); assert.equal(sent.stream_options.include_usage, true)
    assert.equal(sent.model, 'deepseek-flash'); assert.equal(sent.temperature, 0.3); assert.equal(sent.max_tokens, 100)
    assert.equal(sent.thinking.type, 'enabled'); assert.equal(sent.reasoning_effort, 'low')
    assert.equal(sent.tool_choice, 'none'); assert.equal(sent.logprobs, true); assert.equal(sent.top_logprobs, 5)
    assert.deepEqual(pieces, ['Hi', ' there'])
    assert.equal(suffix.text, 'Hi there'); assert.equal(suffix.reasoning, 'why'); assert.equal(suffix.finishReason, 'stop')
    assert.equal(suffix.toolCalls.length, 1); assert.equal(suffix.toolCalls[0].id, 'call-1')
    assert.equal(suffix.toolCalls[0].name, 'find_sdk_function'); assert.equal(suffix.toolCalls[0].arguments, '{"need":"battery"}')
    assert.equal(suffix.spend.usage.inputTokens, 4); assert.equal(suffix.spend.usage.outputTokens, 2); assert.equal(suffix.spend.usage.cachedTokens, 1)
    assert.ok(suffix.spend.timings.firstReasoningAt > 0); assert.ok(suffix.spend.timings.lastReasoningAt >= suffix.spend.timings.firstReasoningAt)
    assert.ok(suffix.spend.timings.firstReasoningAt <= suffix.spend.timings.firstContentAt)
    assert.equal(client.destroyed, 1); assert.equal(client.detached, 1)
  })
  // Aggregate spending sums request time without counting gaps between calls as model time.
  {
    const aggregate = new ModelCallSpend()
    const one = new ModelCallSpend(); one.calls = 1; one.timings.sentAt = 100; one.timings.endAt = 150
    const two = new ModelCallSpend(); two.calls = 1; two.timings.sentAt = 1000; two.timings.endAt = 1100
    aggregate.merge(one); aggregate.merge(two)
    assert.equal(aggregate.calls, 2)
    assert.equal(aggregate.durationMs(), 150)
    assert.equal(aggregate.timings.totalMs(), 1000)
    const snapshot = aggregate.clone()
    snapshot.usage.inputTokens = 99; snapshot.timings.endAt = 5000; snapshot.calls = 9; snapshot.modelMs = 77
    assert.equal(aggregate.usage.inputTokens, -1); assert.equal(aggregate.timings.endAt, 1100)
    assert.equal(aggregate.calls, 2); assert.equal(aggregate.modelMs, 150)
    assert.deepEqual(snapshot.timings.firstReasoningAt, aggregate.timings.firstReasoningAt)
  }
  // HTTP failures retain status and body for caller decisions.
  await patched([[globalThis, '__veraHttp', () => fakeClient(c => {
    const body = Buffer.from(JSON.stringify({error: {message: 'The parameters `logprobs` is not supported'}}))
    c.data(body.buffer.slice(body.byteOffset, body.byteOffset + body.length))
    return 400
  })]], async () => {
    const transport = new ChatCompletionsTransport(new ChatEndpoint('https://x.invalid', 'k', 'm', 'Cloud', 'compatible', ''))
    const error = await transport.complete(InferencePrompt.withSystemUser('s', 'u'), new InferenceOptions(5, false)).then(() => null, e => e)
    assert.ok(error instanceof ChatHttpError); assert.equal(error.status, 400); assert.match(error.message, /logprobs/)
  })
  // Cancellation destroys the transport and rejects promptly; late transport settlement is ignored.
  {
    const pending = deferred(), owner = new OperationController()
    let created = null
    await patched([[globalThis, '__veraHttp', () => {
      created = fakeClient(c => pending.promise)
      return created
    }]], async () => {
      const transport = new ChatCompletionsTransport(new ChatEndpoint('https://x.invalid', 'k', 'm', 'Cloud', 'compatible', ''))
      const result = observe(transport.complete(InferencePrompt.withSystemUser('s', 'u'), new InferenceOptions(5, false), owner))
      await until(() => created !== null, 'transport start')
      owner.cancel()
      await cancelled(result, 'transport cancellation')
      assert.equal(created.destroyed, 1); assert.equal(created.detached, 1)
      pending.resolve(200)
      await new Promise(r => setImmediate(r))
      assert.equal(created.destroyed, 1)
    })
  }
  // Cancelling inside a streamed callback stops the rest of the same chunk.
  {
    const owner = new OperationController(); const pieces = []
    await patched([[globalThis, '__veraHttp', () => fakeClient(c => streamReply(c, ['first', 'second', 'third']))]], async () => {
      const transport = new ChatCompletionsTransport(new ChatEndpoint('https://x.invalid', 'k', 'm', 'Cloud', 'compatible', ''))
      const options = new InferenceOptions(5, false)
      options.observer = {onText: p => { pieces.push(p); owner.cancel() }, onReasoning: () => {}, onActivity: () => {}}
      await cancelled(observe(transport.complete(InferencePrompt.withSystemUser('s', 'u'), options, owner)), 'callback cancellation')
      assert.deepEqual(pieces, ['first'])
    })
  }
  // 429 retries are bounded by options.retryLimit.
  {
    const timers = []
    await patched([
      [globalThis, '__veraHttp', () => fakeClient(c => 429)],
      [globalThis, 'setTimeout', (callback, ms) => { const item = {callback, ms, cleared: false}; timers.push(item); return item }],
      [globalThis, 'clearTimeout', item => { item.cleared = true }]
    ], async () => {
      const transport = new ChatCompletionsTransport(new ChatEndpoint('https://x.invalid', 'k', 'm', 'Cloud', 'compatible', ''))
      const options = new InferenceOptions(5, false); options.retryLimit = 2
      const result = observe(transport.complete(InferencePrompt.withSystemUser('s', 'u'), options))
      await until(() => timers.length === 1, 'first retry timer')
      assert.equal(timers[0].ms, 500); timers[0].callback()
      await until(() => timers.length === 2, 'second retry timer')
      assert.equal(timers[1].ms, 1000); timers[1].callback()
      const resultValue = await result
      assert.equal(resultValue.error.status, 429)
      assert.equal(timers.length, 2)
    })
  }
  // Unsupported controls are refused before creating a client.
  {
    await patched([[globalThis, '__veraHttp', () => assert.fail('unsupported control opened a client')]], async () => {
      const transport = new ChatCompletionsTransport(new ChatEndpoint('https://x.invalid', 'k', 'm', 'Cloud', 'compatible', ''))
      const options = new InferenceOptions(5, false); options.grammar = 'root ::= "x"'
      await assert.rejects(transport.complete(InferencePrompt.withSystemUser('s', 'u'), options), error => error instanceof InferenceUnsupportedError)
    })
  }
}

async function gatewayChecks() {
  configureCloud()
  let cloudCalls = 0
  const gateway = new ModelGateway(new SettingsModelView(settings))
  const owner = new OperationController()
  const options = new InferenceOptions(10, false); options.label = 'Plan of needs'
  await patched([[globalThis, '__veraHttp', () => fakeClient(c => {
    cloudCalls++
    return streamReply(c, ['ok'], 'stop', {prompt_tokens: 7, completion_tokens: 2})
  })]], async () => {
    const cloudResult = await gateway.completeCloud(InferencePrompt.withSystemUser('s', 'u'), options, owner)
    assert.equal(cloudResult.error, undefined); assert.equal(cloudResult.suffix.text, 'ok')
    assert.equal(cloudCalls, 1)
    assert.equal(cloudResult.suffix.spend.label, 'Plan of needs')
    assert.equal(cloudResult.suffix.spend.onPhone, false)
    assert.equal(cloudResult.suffix.spend.usage.inputTokens, 7); assert.equal(cloudResult.suffix.spend.usage.outputTokens, 2)
    await patched([[settings, 'useLocalModel', () => true]], async () => {
      const preferred = await gateway.complete(InferencePrompt.withSystemUser('s', 'u'), options, owner)
      assert.match(preferred.error, /No on-device model/)
      assert.equal(preferred.suffix.spend.onPhone, true)
      assert.equal(cloudCalls, 1, 'preferred local request does not open HTTP')
      const forced = await gateway.completeCloud(InferencePrompt.withSystemUser('s', 'u'), options, owner)
      assert.equal(forced.error, undefined); assert.equal(forced.suffix.spend.onPhone, false); assert.equal(cloudCalls, 2)
    })
  })
  // Failure is returned in the result, labelled, and cancellation is thrown before any server call.
  const unsupported = new InferenceOptions(5, false); unsupported.grammar = 'root ::= "x"'
  await patched([[globalThis, '__veraHttp', () => assert.fail('unsupported control opened a client')]], async () => {
    await assert.rejects(() => gateway.completeCloud(InferencePrompt.withSystemUser('s', 'u'), unsupported, owner),
      error => error instanceof InferenceUnsupportedError && /constrained decoding/.test(error.message))
    const cancelledOwner = new OperationController(); cancelledOwner.cancel()
    await cancelled(observe(gateway.completeCloud(InferencePrompt.withSystemUser('s', 'u'), new InferenceOptions(5, false), cancelledOwner)), 'gateway pre-cancel')
  })
}

async function codeGenerationChecks() {
  configureCloud()
  // A tool round and then the final program: both requests stream, the tool result is replayed, and the final answer is extracted.
  await patched([
    [capabilities, 'searchReady', async () => {}],
    [sdkEmbedding, 'findSdkFunctionByEmbedding', async () => []],
    [intentEmbedding, 'findIntentFunctionByEmbedding', async () => []],
    [globalThis, '__veraHttp', () => fakeClient(c => {
      const decoded = JSON.parse(c.options.extraData)
      const followed = decoded.messages.some(m => m.role === 'tool')
      if (!followed) return streamReply(c, [{tool_calls: [{index: 0, id: 'call-1', function: {name: 'find_sdk_function', arguments: '{"need":"battery"}'}}]}], 'tool_calls')
      return streamReply(c, ['```vera\nprogram\n```'])
    })]
  ], async () => {
    const gateway = new ModelGateway(new SettingsModelView(settings))
    const generation = new CodeGenHarness(gateway, false)
    const tokens = []
    const result = await generation.run(request('write a program'), t => tokens.push(t))
    assert.equal(result.text, 'program'); assert.equal(result.toolRounds, 1); assert.equal(tokens.join(''), '```vera\nprogram\n```')
  })
  // Four tool rounds force a tools-off final answer with the lookup note.
  const toolState = { count: 0 }
  await patched([
    [capabilities, 'searchReady', async () => {}],
    [sdkEmbedding, 'findSdkFunctionByEmbedding', async () => []],
    [intentEmbedding, 'findIntentFunctionByEmbedding', async () => []],
    [globalThis, '__veraHttp', () => fakeClient(c => {
      toolState.count++
      if (toolState.count <= 4) return streamReply(c, [{tool_calls: [{index: 0, id: 'call-' + toolState.count, function: {name: 'find_sdk_function', arguments: '{"need":"x"}'}}]}], 'tool_calls')
      return streamReply(c, ['done'])
    })]
  ], async () => {
    const gateway = new ModelGateway(new SettingsModelView(settings))
    const generation = new CodeGenHarness(gateway, false)
    const result = await generation.run(request('x'), () => {})
    assert.equal(result.toolRounds, 4); assert.equal(result.text, 'done'); assert.equal(result.finishReason, 'stop')
  })
  // A plain generation request goes through the gateway and maps usage into the conversation result.
  {
    const gateway = new ModelGateway(new SettingsModelView(settings))
    const generation = new CodeGenHarness(gateway, false)
    let body = null
    await patched([[globalThis, '__veraHttp', () => fakeClient(c => {
      body = JSON.parse(c.options.extraData)
      return streamReply(c, ['from gateway'], 'stop', {prompt_tokens: 3, completion_tokens: 1})
    })]], async () => {
      const result = await generation.run(request('typed generation'), () => {})
      assert.equal(result.text, 'from gateway'); assert.equal(result.spend.usage.inputTokens, 3); assert.equal(result.spend.usage.outputTokens, 1)
      assert.equal(body.messages.at(-1).content, 'typed generation')
    })
  }
  // An observer failure does not abort the loop or lose its result.
  {
    const gateway = new ModelGateway(new SettingsModelView(settings))
    const generation = new CodeGenHarness(gateway, false)
    let reported = 0
    await patched([[globalThis, '__veraHttp', () => fakeClient(c => streamReply(c, ['still works']))]], async () => {
      const result = await generation.run(request('observer failure'), () => {}, () => {
        reported++
        throw Error('observer failed')
      })
      assert.equal(result.text, 'still works')
      assert.ok(reported > 0)
    })
  }
}

async function main() {
  await discoveryChecks()
  await transportChecks()
  await gatewayChecks()
  await codeGenerationChecks()
  console.log('deepseek-guard-check: discovery, transport, gateway and generation guards ok')
  console.log('deepseek-guard-check: ok (4 suites)')
}

main().catch(error => { console.error(error); process.exitCode = 1 })
