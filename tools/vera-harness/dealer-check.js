// DealerBridge.ets over libdealer.so: what it sends, what it makes of the answers, and that a call stops when asked to.
// Requires the production Dealer addon; only NetworkKit is replaced with canned responses.
'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs'), path = require('node:path')
const {loadVera} = require('./source-loader')
const {settings} = loadVera('SettingsStore')
const {dealer, DealerStep, DealerWatch, DealerError} = loadVera('DealerBridge')
const {OperationController} = loadVera('OperationCancellation')
const {tempDealerDir, finish, loadAddon} = require('./dealer-addon')
const dealerDir = tempDealerDir(), sessionsDir = path.join(dealerDir, 'vera', 'dealer-sessions')
dealer.init(dealerDir)

let key = 'key-1', base = 'https://api.deepseek.com', deepSeek = true
settings.getApiKey = () => key
settings.getBaseUrl = () => base
settings.getCloudModel = () => 'deepseek-chat'
settings.useLocalModel = () => false
settings.cloudIsDeepSeek = () => deepSeek
settings.getReasoningEffort = () => 'medium'

const requests = [], answers = []
let destroyed = 0
globalThis.__veraHttp = () => {
  const on = {}
  return {
    on(event, handler) { on[event] = handler },
    off(event) { delete on[event] },
    destroy() { destroyed++ },
    async requestInStream(url, options) {
      requests.push({url, header: options.header, body: JSON.parse(options.extraData)})
      const answer = answers.shift()
      if (answer.wait) await new Promise(() => {})
      if (answer.fail) throw Error(answer.fail)
      const bytes = Buffer.from(answer.text)
      if (answer.type) on.headersReceive({'Content-Type': answer.type})
      const emit = piece => on.dataReceive?.(piece.buffer.slice(piece.byteOffset, piece.byteOffset + piece.length))
      const split = answer.finish ? bytes.lastIndexOf('[DONE]') + 3 : bytes.length
      for (let i = 0; i < split; i += 23) {
        emit(bytes.subarray(i, Math.min(i + 23, split)))
        await new Promise(resolve => setImmediate(resolve))
      }
      if (answer.finish) { emit(bytes.subarray(split)); answer.delivered(); await answer.finish }
      return answer.code || 200
    }
  }
}

const usage = {prompt_tokens: 10, completion_tokens: 5, total_tokens: 15, prompt_cache_hit_tokens: 4, prompt_cache_miss_tokens: 6}
const sse = events => ({text: events.map(e => 'data: ' + JSON.stringify(e) + '\n\n').join('') + 'data: [DONE]\n\n', type: 'text/event-stream'})
const says = (text, reason = 'stop') => sse([
  {choices: [{index: 0, delta: {reasoning_content: 'hm'}, finish_reason: null}]},
  {choices: [{index: 0, delta: {content: text.slice(0, 2)}, finish_reason: null}]},
  {choices: [{index: 0, delta: {content: text.slice(2)}, finish_reason: null}]},
  {choices: [{index: 0, delta: {}, finish_reason: reason}], usage}])
const asksFor = calls => sse([
  {choices: [{index: 0, delta: {tool_calls: calls.map(([name, args], index) =>
    ({index, id: 'c' + index, type: 'function', function: {name, arguments: JSON.stringify(args)}}))}, finish_reason: null}]},
  {choices: [{index: 0, delta: {}, finish_reason: 'tool_calls'}], usage}])

const schema = name => ({type: 'function', function: {name, description: 'Looks up ' + name,
  parameters: {type: 'object', properties: {need: {type: 'string'}}, required: ['need']}}})
dealer.defineTools([schema('find_one'), schema('find_two')])

async function rejects(promise) {
  try { await promise } catch (e) { return e }
  assert.fail('expected a rejection')
}

async function asks() {
  answers.push(says('Hello'))
  const watch = new DealerWatch(), seen = []
  watch.onText = piece => seen.push(piece)
  watch.onReasoning = piece => seen.push('(' + piece + ')')
  const step = Object.assign(new DealerStep(), {maxTokens: 50, thinking: true, temperature: 0.5})
  const reply = await dealer.ask('check', 'Be brief.', 'Say hello 👋', step, watch)
  assert.deepEqual([reply.text, reply.reasoning, reply.finishReason, reply.complete], ['Hello', 'hm', 'stop', true])
  assert.deepEqual([reply.inputTokens, reply.outputTokens, reply.cachedTokens], [10, 5, 4])
  assert.deepEqual(seen, ['(hm)', 'Hello'])
  assert.ok(reply.timing.bodyChars > 0 && reply.timing.endAt >= reply.timing.firstContentAt)
  const sent = requests.pop()
  assert.equal(sent.url, 'https://api.deepseek.com/chat/completions')
  assert.equal(sent.header.authorization, 'Bearer key-1')
  const {messages, model, stream, thinking, reasoning_effort, temperature, max_tokens, tool_choice, tools} = sent.body
  assert.deepEqual(messages, [{role: 'system', content: 'Be brief.'}, {role: 'user', content: 'Say hello 👋'}])
  assert.deepEqual({model, stream, thinking, reasoning_effort, temperature, max_tokens, tool_choice, tools},
    {model: 'deepseek-chat', stream: true, thinking: undefined, reasoning_effort: 'medium', temperature: 0.5,
      max_tokens: 50, tool_choice: undefined, tools: undefined})
  assert.equal(destroyed, 1)
}

async function cut() {
  answers.push(says('function vi', 'length'))
  const reply = await dealer.ask('check', '', 'a', new DealerStep(), new DealerWatch())
  assert.deepEqual([reply.text, reply.finishReason], ['function vi', 'length'])
  requests.pop()
}

async function turnsWithTools() {
  answers.push(asksFor([['find_one', {need: 'x'}], ['find_two', {need: 'y'}], ['find_three', {}]]), says('done'))
  const started = []
  const watch = new DealerWatch()
  watch.onToolStarted = name => started.push(name)
  const session = dealer.session('check', watch, 'tool-history')
  const tool = async (name, args) => name + ' found ' + args.need
  session.system('System.')
  session.appendTurn('now')
  session.appendTurn('now')
  const offered = Object.assign(new DealerStep(), {tools: ['find_one', 'find_two'], maxTokens: 9})
  const first = await session.step(offered, tool)
  assert.deepEqual([first.complete, first.calls, first.finishReason], [false, 3, 'tool_calls'])
  assert.deepEqual(started, ['find_one', 'find_two'])
  const sent = requests.pop().body
  assert.deepEqual(sent.messages, [{role: 'system', content: 'System.'}, {role: 'user', content: 'now'}])
  assert.deepEqual(sent.tools, [schema('find_one'), schema('find_two')])
  assert.equal(sent.max_tokens, 9)
  session.close()

  key = 'reopened-key'
  const reopened = dealer.session('check', watch, 'tool-history')
  reopened.user('no more lookups')
  const last = await reopened.step(Object.assign(new DealerStep(), {tools: ['find_two'], toolChoice: 'none'}), tool)
  assert.deepEqual([last.complete, last.text], [true, 'done'])
  const followup = requests.pop()
  assert.equal(followup.header.authorization, 'Bearer reopened-key')
  const again = followup.body
  assert.deepEqual(again.messages.slice(0, 2), sent.messages)
  assert.deepEqual(again.messages[2].tool_calls.map(call => call.id), ['c0', 'c1', 'c2'])
  assert.equal(again.tool_choice, 'none')
  assert.deepEqual(again.tools, [schema('find_two')])
  const results = again.messages.filter(m => m.role === 'tool').map(m => m.tool_call_id + ' ' + m.content).sort()
  assert.equal(results.length, 3)
  assert.deepEqual(results.slice(0, 2), ['c0 find_one found x', 'c1 find_two found y'])
  assert.match(results[2], /^c2 Tool error: /)
  assert.deepEqual(again.messages[again.messages.length - 1], {role: 'user', content: 'no more lookups'})
  reopened.close()
  const history = dealer.history('tool-history')
  assert.deepEqual(history.map(({role, text, finishReason}) => [role, text, finishReason]),
    [['user', 'now', ''], ['assistant', '', 'tool_calls'], ['user', 'no more lookups', ''], ['assistant', 'done', 'stop']])
  assert.ok(history.every((row, i) => row.position > (history[i - 1]?.position || 0)))
  dealer.removeSession('tool-history')
  assert.deepEqual(dealer.history('tool-history'), [])
  key = 'key-1'
}

async function retriesBadResponseOnce() {
  const broken = sse([{choices: [{index: 0, delta: {tool_calls: [{index: 0, id: 'c', type: 'function',
    function: {name: 'find_one', arguments: '{bad'}}]}, finish_reason: null}]},
  {choices: [{index: 0, delta: {}, finish_reason: 'tool_calls'}], usage}])
  const session = dealer.session('check', new DealerWatch())
  const step = Object.assign(new DealerStep(), {tools: ['find_one']})
  session.user('go')
  try {
    answers.push(broken, says('Recovered'))
    assert.equal((await session.step(step, async () => '')).text, 'Recovered')
    assert.equal(requests.splice(0).length, 2, 'Studio retries an invalid response once')
    session.user('try again')
    answers.push(broken, broken)
    assert.equal((await rejects(session.step(step, async () => ''))).status, '5')
    assert.equal(requests.splice(0).length, 2, 'Studio does not retry indefinitely')
  } finally { session.close() }
}

async function httpStatusGatesToolCalls() {
  const {said} = require('./http-fixture')
  for (const code of [200, 429]) {
    const toolRound = asksFor([['find_one', {need: 'x'}]])
    const reply = {...toolRound, text: said('Preview.').split('\n\n')[0] + '\n\n' + toolRound.text}
    let release, delivered, sawText, toolCalls = 0, settled = false
    const chunksDelivered = new Promise(resolve => { delivered = resolve })
    answers.push({...reply, code, delivered, finish: new Promise(resolve => { release = resolve })})
    const watch = new DealerWatch()
    const preview = new Promise(resolve => { sawText = resolve })
    watch.onText = sawText
    const id = 'http-status-' + code, session = dealer.session('check', watch, id)
    session.user('Find x')
    const step = Object.assign(new DealerStep(), {tools: ['find_one']})
    const result = session.step(step, async () => { toolCalls++; return 'Found x' }).then(reply => ({reply}), error => ({error}))
      .finally(() => { settled = true })
    try {
      await chunksDelivered
      let timer
      try {
        assert.equal(await Promise.race([preview, new Promise(resolve => { timer = setTimeout(resolve, 750) })]), 'Preview.')
      } finally { clearTimeout(timer) }
      await new Promise(resolve => setImmediate(resolve))
      assert.deepEqual([toolCalls, settled], [0, false], 'previews cannot commit or execute before HTTP completes')
      release()
      const completed = await result
      if (code === 200) {
        assert.ifError(completed.error)
        assert.deepEqual([completed.reply.text, completed.reply.complete, toolCalls], ['Preview.', false, 1])
      } else {
        assert.deepEqual([completed.error?.httpCode, toolCalls], [429, 0])
      }
    } finally { release(); await result; session.close() }
    const history = dealer.history(id)
    assert.deepEqual(history.map(row => row.role), code === 200 ? ['user', 'assistant'] : ['user'])
    dealer.removeSession(id)
  }
  requests.length = 0
}

async function failures() {
  answers.push({text: '{"error": {"message": "bad key"}}', type: 'application/json', code: 401})
  const refused = await rejects(dealer.ask('check', '', 'a', new DealerStep(), new DealerWatch()))
  assert.ok(refused instanceof DealerError)
  assert.deepEqual([refused.httpCode, JSON.parse(refused.httpBody).error.message], [401, 'bad key'])
  answers.push({fail: 'offline'})
  const offline = await rejects(dealer.ask('check', '', 'a', new DealerStep(), new DealerWatch()))
  assert.match(offline.message, /offline/)
  assert.equal(offline.httpCode, 0)
  const before = destroyed
  answers.push({wait: true})
  const slow = await rejects(dealer.ask('check', '', 'a', new DealerStep(), new DealerWatch(), undefined, 30))
  assert.match(slow.message, /no answer within 30 ms/)
  answers.push({wait: true})
  const owner = new OperationController()
  const stopped = rejects(dealer.ask('check', '', 'a', new DealerStep(), new DealerWatch(), owner))
  setTimeout(() => owner.cancel(), 30)
  assert.equal((await stopped).name, 'OperationCancelledError')
  // A tool that never answers does not hold a stopped step.
  answers.push(asksFor([['find_one', {need: 'x'}]]))
  const held = new OperationController()
  const session = dealer.session('check', new DealerWatch())
  session.user('go')
  const step = rejects(session.step(Object.assign(new DealerStep(), {tools: ['find_one']}), () => new Promise(() => {}), held))
  setTimeout(() => held.cancel(), 100)
  assert.equal((await step).name, 'OperationCancelledError')
  session.close()
  await new Promise(resolve => setTimeout(resolve, 600))
  assert.ok(destroyed >= before + 2, 'an abandoned request is destroyed')
  requests.length = 0
}

async function otherEndpoints() {
  key = 'key-2'
  answers.push(says('a'))
  await dealer.ask('check', '', 'a', new DealerStep(), new DealerWatch())
  const first = requests.pop()
  assert.equal(first.header.authorization, 'Bearer key-2')
  // A DeepSeek model with thinking off disables reasoning through Dealer's reasoning level.
  assert.deepEqual([first.body.thinking, first.body.reasoning_effort], [undefined, 'none'])
  base = 'https://other.example/v1/'
  deepSeek = false
  answers.push(says('a'))
  await dealer.ask('check', '', 'a', new DealerStep(), new DealerWatch())
  const sent = requests.pop()
  assert.equal(sent.url, 'https://other.example/v1/chat/completions')
  assert.deepEqual([sent.body.enable_thinking, sent.body.thinking, sent.body.reasoning_effort], [false, undefined, undefined])
}

async function nonDeepSeekReasoning() {
  const toolRound = asksFor([['find_one', {need: 'x'}]])
  answers.push(says('ready'), {...toolRound, text: 'data: '+JSON.stringify({choices: [{index: 0, delta: {reasoning_content: 'Look it up first.'}, finish_reason: null}]})+'\n\n'+toolRound.text}, says('done'))
  const session = dealer.session('check', new DealerWatch(), 'reasoning-history')
  try {
    session.user('Get ready')
    await session.step(new DealerStep(), async () => '')
    assert.equal(requests.pop().body.enable_thinking, false)
  } finally { session.close() }
  const reopened = dealer.session('check', new DealerWatch(), 'reasoning-history')
  const step = Object.assign(new DealerStep(), {thinking: true, tools: ['find_one']})
  try {
    reopened.user('Find x')
    const first = await reopened.step(step, async () => 'Found x')
    assert.deepEqual([first.reasoning, first.complete], ['Look it up first.', false])
    assert.equal((await reopened.step(step, async () => '')).text, 'done')
    const [initial, continuation] = requests.splice(0).map(request => request.body)
    assert.equal(initial.enable_thinking, undefined)
    assert.equal(initial.thinking, undefined)
    assert.equal(initial.reasoning_effort, 'medium')
    assert.equal(continuation.enable_thinking, undefined)
    assert.equal(continuation.thinking, undefined)
    assert.equal(continuation.reasoning_effort, 'medium')
    const assistant = continuation.messages.find(message => message.tool_calls?.length)
    assert.equal(assistant.reasoning_content, 'Look it up first.')
    assert.equal(assistant.tool_calls[0].id, 'c0')
    assert.deepEqual(continuation.messages.at(-1), {role: 'tool', content: 'Found x', tool_call_id: 'c0'})
  } finally { reopened.close() }
}

async function runStopsAtToolBudget() {
  answers.push(asksFor([['find_one', {need: 'x'}]]))
  let observed = 0
  const session = dealer.session('check', new DealerWatch())
  session.user('go')
  try {
    const reply = await session.run(() => Object.assign(new DealerStep(), {tools: ['find_one'], toolChoice: 'none'}),
      async () => 'found', () => { observed++ })
    assert.deepEqual([reply.complete, reply.calls, observed], [false, 1, 1])
    assert.equal(requests.splice(0).length, 1)
  } finally { session.close() }
}

async function decisions() {
  const body = {model: 'jev-latest', state: 'Request: tips', questions: {
    part: {type: 'choice', instructions: 'Which?', criteria: {a: 'A', b: 'B'}},
    live: {type: 'noul', instructions: 'Live?'},
    size: {type: 'score', instructions: 'How big?', criteria: ['small', 'large']}}}
  answers.push({type: 'application/json', text: JSON.stringify({model: 'jev-1', answers: {
    part: {type: 'choice', choice: 'b', confidence: 0.75, probabilities: {a: 0.25, b: 0.75}},
    live: {type: 'noul', noul: 0.5},
    size: {type: 'score', score: 1, confidence: 0.5, legend: {0: 'small', 1: 'large'}, probabilities: {0: 0.5, 1: 0.5}}},
  usage: {input_tokens: 7, output_tokens: 3}})})
  const answer = JSON.parse(await dealer.decide('https://jev.example/v1/', 'jev-key', JSON.stringify(body)))
  assert.deepEqual(answer, {model: 'jev-1', answers: {
    part: {type: 'choice', choice: 'b', confidence: 0.75, probabilities: {a: 0.25, b: 0.75}},
    live: {type: 'noul', noul: 0.5},
    size: {type: 'score', score: 1, confidence: 0.5, legend: {0: 'small', 1: 'large'}, probabilities: {0: 0.5, 1: 0.5}}},
  usage: {input_tokens: 7, output_tokens: 3}})
  const sent = requests.pop()
  assert.equal(sent.url, 'https://jev.example/v1/systemone')
  assert.equal(sent.header.authorization, 'Bearer jev-key')
  assert.deepEqual(sent.body, body)
  answers.push({text: '{"title": "Typesafe is not available in your region"}', type: 'application/json', code: 451})
  const refused = await rejects(dealer.decide('https://jev.example/v1/', 'jev-key', JSON.stringify(body)))
  assert.equal(refused.httpCode, 451)
  const localDecision = JSON.parse(await dealer.decideLocalJev(JSON.stringify(body)))
  assert.deepEqual(localDecision.answers, {}, 'unavailable local decision leaves answers empty')
  assert.equal(localDecision.local.status, 'uncertain', 'opaque decision metadata is preserved')
}

async function missingSessionOpensNotFound() {
  assert.deepEqual(dealer.history('missing-session'), [])
  const addon = loadAddon()
  assert.equal(addon.dealerSessionOpen('missing-session', () => {}), 0)
  assert.equal(fs.existsSync(path.join(sessionsDir, 'missing-session.jsonl')), false)
}

async function corruptSessionFails() {
  fs.mkdirSync(sessionsDir, {recursive: true})
  fs.writeFileSync(path.join(sessionsDir, 'bad.jsonl'), 'not json\n')
  assert.throws(() => dealer.history('bad'), /Invalid session record/)
  const addon = loadAddon()
  assert.throws(() => addon.dealerSessionOpen('bad', () => {}), /Invalid session record/)
  assert.throws(() => dealer.session('check', new DealerWatch(), 'bad'), /Invalid session record/)
}

async function temporarySessionCleanup() {
  const before = fs.existsSync(sessionsDir) ? new Set(fs.readdirSync(sessionsDir)) : new Set()
  const session = dealer.session('check', new DealerWatch())
  const created = fs.readdirSync(sessionsDir).filter(name => !before.has(name))
  assert.equal(created.length, 1)
  assert.match(created[0], /^temp-.*\.jsonl$/)
  session.close()
  assert.equal(fs.existsSync(path.join(sessionsDir, created[0])), false)
}

async function main() {
  for (const check of [asks, cut, turnsWithTools, retriesBadResponseOnce, failures, httpStatusGatesToolCalls, otherEndpoints, nonDeepSeekReasoning, runStopsAtToolBudget, decisions, missingSessionOpensNotFound, corruptSessionFails, temporarySessionCleanup]) {
    await check()
    console.log('ok ' + check.name)
  }
  assert.equal(answers.length, 0)
}

main().catch(e => { console.error(e); process.exitCode = 1 }).finally(finish)
