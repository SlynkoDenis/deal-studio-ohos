// Vera.Live.fetch (VeraLive.ets): a live figure read off a web search each time a program asks, the fallback when no public API was
// found for it. Against canned search results and model replies: how the model's reading is checked against the results, the
// answer's lines, and that a figure or an address the search did not contain is never shown as found. No network.
'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {compileVeraSource} = loadVera('VeraCompiler')
const live = loadVera('VeraLive')
const search = loadVera('VeraWebSearch')
const {settings} = loadVera('SettingsStore')

const HITS = [
  {title: 'Bank of Russia official rates', url: 'https://www.cbr.ru/currency_base/daily/?x=1', snippet: 'USD 92,45 EUR 100,10 as of today'},
  {title: 'Some blog', url: 'https://blog.example.com/fx', snippet: 'My guess: the dollar will reach 120 next year, 99.99 now; in 2025 it rose'},
  {title: 'Rates', url: 'http://rates.example.com', snippet: 'USD 1234.56 rub; rate 92.45 RUB.; costs $5 each'},
  {title: 'History', url: 'example.org/path', snippet: 'In 2025 and 25 more; one, 5, and 6; it was 11.25 then, or 11,25; it cost 7.'}
]

// ---- the compiler lets this one host address through even when the SDK index knows nothing of it, and still refuses another
// "Vera." one; its parameters are written out, as Vera.Source.fetch's (E2114) ---------------------------------------------------
globalThis.__sdkTargetHook = () => false
{
  const program = 'import * as ui from "std/ui"\nimport * as sdk from "std/sdk"\n@jsonable class AppState { v: string; }\n' +
    'function init(): AppState { return {v: ""}; }\n' +
    'function refresh(state: AppState, ignored: number): AppState { sdk.call("Vera.Live.fetch", ["query", "usd rub today", "labels", "USD/RUB"], "onLive"); return state; }\n' +
    'function onLive(state: AppState, answer: string): AppState { return {v: answer}; }\n' +
    'function view(state: AppState): ui.View { return ui.Column("default", [ui.Text("body", state.v), ui.Button("primary", "Refresh", "refresh", 0, true)]); }\n'
  compileVeraSource(program)
  assert.throws(() => compileVeraSource(program.replace('Vera.Live.fetch', 'Vera.Live.fetchh')), e => e.diagnostics.some(d => d.code === 'E2110'))
  assert.throws(() => compileVeraSource(program.replace('"usd rub today"', 'state.v')), e => e.diagnostics.some(d => d.code === 'E2114'))
}

// ---- the host function end to end, with a canned search and a canned model ---------------------------------------------------------
;(async () => {
  settings.hasExaKey = () => true; settings.hasApiKey = () => true; settings.getApiKey = () => 'k'; settings.getBaseUrl = () => 'https://m'; settings.getCloudModel = () => 'm'
  let searches = []
  search.webSearchHits = async q => { searches.push(q); return {hits: HITS, error: ''} }
  let request
  let modelCalls = 0
  const model = (reply, ...failures) => { globalThis.__veraHttp = () => ({on() {}, destroy() {}, request: async (_url, options) => {
    modelCalls++
    request = options
    return failures.shift() || {responseCode: 200, result: JSON.stringify({choices: [{message: {content: reply}}]})}
  }}) }
  const params = (query, labels = 'USD/RUB||') => new Map([['query', query], ['labels', labels]])
  model('1|1|92,45\n2|1|100,10')
  const answer = await live.liveFetch(params('usd rub today', 'USD/RUB|EUR/RUB'))
  const lines = answer.split('\n')
  assert.deepEqual(lines.slice(0, -1), ['ok', '92,45', '100,10', '', `source\tcbr.ru\t${HITS[0].url}`])
  assert.match(lines.at(-1), /^asof\t\d\d:\d\d:\d\d$/)
  assert.deepEqual(searches, ['usd rub today'])
  const liveBody = JSON.parse(request.extraData)
  assert.deepEqual([request.connectTimeout, request.readTimeout, liveBody.stream, liveBody.temperature, liveBody.max_tokens, liveBody.thinking],
    [5000, 15000, false, 0, 200, {type: 'disabled'}])

  // Uncached prompts count against the limit; an immediate repeat does not.
  const {askText} = loadVera('VeraAsk')
  const realNow = Date.now
  const start = realNow()
  let now = start
  Date.now = () => now
  try {
    model('  Three ideas.  ')
    const before = modelCalls
    const askFor = i => askText(new Map([['prompt', `Ideas for prompt ${i}`], ['maxWords', '20']]))
    assert.equal(await askFor(0), 'Three ideas.')
    const askBody = JSON.parse(request.extraData)
    assert.deepEqual([request.connectTimeout, request.readTimeout, askBody.stream, askBody.temperature, askBody.max_tokens, askBody.thinking, askBody.enable_thinking],
      [5000, 30000, false, 0.7, 90, undefined, undefined])
    assert.equal(await askFor(0), 'Three ideas.')
    for (let i = 1; i < 6; i++) {
      now++
      assert.equal(await askFor(i), 'Three ideas.')
    }
    now = start + 59999
    assert.equal(await askFor(6), 'error: asked too often, try again in a minute')
    assert.equal(modelCalls - before, 6, 'neither the cached answer nor the rejected call reached the model')
    now++
    assert.equal(await askFor(6), 'Three ideas.', 'the oldest request leaves the rolling window after one minute')
    assert.equal(modelCalls - before, 7)
  } finally { Date.now = realNow }

  // Compare only against the named result, while preserving the original value and the real source address.
  for (const [query, reply, labels, values, domain, hit] of [
    ['comma in model reply, dot in result', '1|3|92,45', 'A', ['92,45', '', ''], 'rates.example.com', 2],
    ['dot in model reply, comma in result', '3|1|92.45', '||C', ['', '', '92.45'], 'cbr.ru', 0],
    ['spaces, case, and currency units', '1|3|1 234,56 RUB\n2|3|92.45 RUB\n3|3|$5\n4|3|$5', 'A|B|C|D',
      ['1 234,56 RUB', '92.45 RUB', '$5'], 'rates.example.com', 2],
    ['later whole occurrence, list comma, full stop', '1|4|25\n2|4|5\n3|4|7', 'A|B|C', ['25', '5', '7'], 'example.org', 3],
    ['first answer for a label wins', '1|2|99.99\n1|1|92,45', 'A', ['99.99', '', ''], 'blog.example.com', 1],
  ]) {
    model(reply)
    const lines = (await live.liveFetch(params(query, labels))).split('\n')
    assert.deepEqual(lines.slice(0, -1), ['ok', ...values, `source\t${domain}\t${HITS[hit].url}`], query)
    assert.match(lines.at(-1), /^asof\t\d\d:\d\d:\d\d$/, query)
  }
  const noFigures = 'error: the figures were not in the search results'
  for (const [query, reply, error] of [
    ['value missing from the result', '1|1|93.00', `${noFigures} (the model gave 1 that were not)`],
    ['right value, wrong result', '1|2|92,45', `${noFigures} (the model gave 1 that were not)`],
    ['partial numbers', '1|2|5\n2|4|1.2\n3|4|1,2', `${noFigures} (the model gave 3 that were not)`],
    ['invalid result, dash, junk and unasked label', '1|9|92,45\n2|1|-\n2|1|\nnonsense\n4|1|92,45', noFigures],
  ]) {
    model(reply)
    assert.equal(await live.liveFetch(params(query, 'A|B|C')), error, query)
  }
  const temporary = {responseCode: 429, result: '{"error":{"message":"Too many requests"}}'}
  let before = modelCalls
  model('1|1|92,45', {...temporary, header: {'rEtRy-AfTeR': '0'}})
  assert.match(await live.liveFetch(params('temporary model throttle')), /^ok\n92,45\n/)
  assert.equal(modelCalls - before, 2)

  for (const [query, failure] of [
    ['retry date beyond Live deadline', {...temporary, header: {'Retry-After': new Date(Date.now() + 30000).toUTCString()}}],
    ['retry seconds beyond Live deadline', {...temporary, header: {'rEtRy-AfTeR': '30'}}],
    ['quota error', {...temporary, result: '{"error":{"code":"insufficient_quota","message":"Quota exhausted"}}', header: {'Retry-After': '0'}}],
    ['billing error', {...temporary, result: '{"error":{"type":"billing_hard_limit_reached"}}', header: {'Retry-After': '0'}}],
    ['model error', {responseCode: 500, result: ''}],
  ]) {
    before = modelCalls
    model('1|1|92,45', failure)
    assert.equal(await live.liveFetch(params(query)), 'error: the model did not answer', query)
    assert.equal(modelCalls - before, 1, query)
  }
  settings.getBaseUrl = () => 'https://api.z.ai/api/paas/v4'
  for (const [code, expectedAttempts] of [['1113', 1], [1309, 1], ['1302', 2]]) {
    before = modelCalls
    model('1|1|92,45', {...temporary, result: JSON.stringify({error: {code}}), header: {'Retry-After': '0'}})
    const answer = await live.liveFetch(params(`Z.AI 429 code ${code}`))
    if (expectedAttempts === 1) assert.equal(answer, 'error: the model did not answer')
    else assert.match(answer, /^ok\n92,45\n/)
    assert.equal(modelCalls - before, expectedAttempts, `Z.AI 429 code ${code}`)
  }
  settings.getBaseUrl = () => 'https://api.z.ai:fixture@proxy.example.test/v1'
  before = modelCalls
  model('1|1|92,45', {...temporary, result: '{"error":{"code":"1113"}}', header: {'Retry-After': '0'}})
  assert.match(await live.liveFetch(params('429 code 1113 from a different host')), /^ok\n92,45\n/)
  assert.equal(modelCalls - before, 2, 'Z.AI quota codes apply to the hostname, not URL credentials')
  settings.getBaseUrl = () => 'https://m'
  search.webSearchHits = async () => ({hits: [], error: 'search answered HTTP 401'})
  assert.equal(await live.liveFetch(params('search error')), 'error: search answered HTTP 401')
  assert.equal(await live.liveFetch(params('', 'A||')), 'error: nothing to look up')
  assert.equal(await live.liveFetch(params('no labels', '||')), 'error: nothing to look up')
  settings.hasExaKey = () => false
  assert.match(await live.liveFetch(params('missing search key')), /^error: no search key/)
  settings.hasExaKey = () => true; settings.hasApiKey = () => false
  assert.match(await live.liveFetch(params('missing model key')), /^error: no model key/)
  // Repeating the same query and labels uses the cached answer without searching or asking the model again.
  settings.hasApiKey = () => true
  searches = []; modelCalls = 0
  search.webSearchHits = async q => { searches.push(q); return {hits: HITS, error: ''} }
  model('1|1|92,45')
  const repeated = params('reuse')
  const first = await live.liveFetch(repeated)
  assert.match(first, /^ok\n/)
  assert.equal(await live.liveFetch(repeated), first)
  assert.equal(searches.length, 1); assert.equal(modelCalls, 1, 'the second call did not search or ask the model')
  await live.liveFetch(params('reuse', 'EUR/RUB||'))
  assert.equal(searches.length, 2, 'other labels are another question')
  // An error is not kept: it is tried again.
  searches = []
  search.webSearchHits = async q => { searches.push(q); return {hits: [], error: 'no results'} }
  const missing = params('no results')
  assert.equal(await live.liveFetch(missing), 'error: no results')
  assert.equal(await live.liveFetch(missing), 'error: no results')
  assert.equal(searches.length, 2, 'an error is asked again')
  delete globalThis.__veraHttp
  console.log('live-check: ok')
})().catch(e => { console.error(e); process.exit(1) })
