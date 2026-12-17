'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const crypto = require('node:crypto')
const { spawnSync } = require('node:child_process')
const { loadSource, loadVera, sourceRoot } = require('./source-loader')
const { compileVeraSource } = loadVera('VeraCompiler')
const interpreter = loadVera('VeraInterpreter')
const { UiHostEnvironment } = loadVera('VeraUi')
const { veraStateStamp } = loadVera('VeraStateStamp')
const builder = loadSource(path.join(sourceRoot, 'runtime/WidgetFrameBuilder.ets'))
const { stateDigestOf } = loadSource(path.join(sourceRoot, 'runtime/WidgetFrameDigest.ets'))
const format = loadSource(path.join(sourceRoot, 'runtime/StateFileFormat.ets'))
const card = loadSource(path.join(sourceRoot, 'widget/CardModel.ets'))
const golden = require('./widget-frame-golden')
const digest = text => 'sha256:' + crypto.createHash('sha256').update(text, 'utf8').digest('hex')
const quiet = run => {
  const info = console.info
  console.info = () => {}
  try { return run() } finally { console.info = info }
}
const readExample = name => fs.readFileSync(path.join(__dirname, 'examples', name + '.vera'), 'utf8')
const flatten = nodes => nodes.flatMap(node => [node, ...flatten(node.children)])
const encoded = count => JSON.stringify(['o', 'AppState', [['count', ['n', count]]]])
const source = (expression, extra = '', body = '') => `
import * as ui from "std/ui"
@jsonable class AppState { count: number; }
function init(): AppState { return { count: 999 }; }
function change(state: AppState, value: number): AppState { state.count = state.count + value; return state; }
function widget(state: AppState): ui.View { ${body} return ${expression}; }
function view(state: AppState): ui.View { state.count = 888; return ui.Text("body", "view"); }
${extra}
`
function inputFor(text, state = encoded(7), overrides = {}) {
  const vbc2 = compileVeraSource(text).vbc2
  const program = { appId: 'frame/v1', projectId: 'frame', versionId: 'v1', title: 'Frame', icon: 'W', vbc2, ...overrides }
  const metadata = { vmGeneration: 3, revision: 9, stamp: veraStateStamp(vbc2), stateDigest: stateDigestOf(state) }
  return { program, encodedState: state, metadata }
}
function prepare(input, limits = {}, digestOf = stateDigestOf) {
  return builder.prepareWidgetFrame(input.program, input.encodedState, input.metadata, digestOf,
    { ...(limits.budget ? {} : { now: () => 0 }), ...limits })
}
function renderPrepared(prepared, dimension = 2, limits = {}) {
  return quiet(() => builder.buildWidgetFrame(prepared, dimension, { ...(limits.budget ? {} : { now: () => 0 }), ...limits }))
}
function render(input, dimension = 2, limits = {}) {
  return renderPrepared(prepare(input), dimension, limits)
}
function fromEnvelope(program, envelope, dimension) {
  const saved = format.validateStateFile(envelope, program.appId)
  assert.equal(saved.format, 'FORMAT2')
  const prepared = prepare({ program, encodedState: saved.encodedState,
    metadata: { vmGeneration: saved.vmGeneration, revision: saved.revision, stamp: saved.stamp } })
  const frame = renderPrepared(prepared, dimension)
  return { pid: process.pid, encodedState: saved.encodedState, stateDigest: prepared.stateDigest, frame: card.compactFrame(frame) }
}
function tracePure(run, before = () => {}) {
  const original = interpreter.VirtualMachine.prototype.executePure
  const calls = []
  interpreter.VirtualMachine.prototype.executePure = function(entry, args) {
    const call = { entry, steps: 0, host: this.host, state: args[0] }
    calls.push(call)
    before(entry, calls.length)
    try { return original.call(this, entry, args) } finally { call.steps = this.stepsExecuted() }
  }
  try { return { value: run(), calls } } finally { interpreter.VirtualMachine.prototype.executePure = original }
}

if (process.argv[2] === '--host-child') {
  const input = JSON.parse(fs.readFileSync(0, 'utf8'))
  const result = golden.deterministic(() => fromEnvelope(input.program, input.envelope, input.dimension))
  process.stdout.write(JSON.stringify(result))
} else {
  let passed = 0, failed = 0
  function test(name, run) {
    try { run(); passed++; console.log('PASS ' + name) }
    catch (error) { failed++; console.error('FAIL ' + name + '\n' + error.stack); process.exitCode = 1 }
  }
  const basic = inputFor(source('ui.NumberText("metric", state.count, "", "", 1)'))
  const previous = render(basic)
  const previousJson = JSON.stringify(previous)
  function rejects(input, result, message, dimension = 2, limits = {}) {
    const before = JSON.stringify(input)
    assert.throws(() => render(input, dimension, limits), error => {
      assert(error instanceof builder.WidgetFrameError, 'expected WidgetFrameError, got ' + error)
      assert.equal(error.result, result, error.message)
      if (message) assert.match(error.message, message)
      return true
    })
    assert.equal(JSON.stringify(input), before, 'failed build changed its input')
    assert.equal(JSON.stringify(previous), previousJson, 'failed build changed the previous frame')
  }

  test('render diagnostics contain only metadata and typed results', () => {
    const prepared = prepare(basic)
    const records = [], info = console.info
    console.info = message => records.push(JSON.parse(message))
    try {
      builder.buildWidgetFrame(prepared, 3, { now: () => 0 })
      assert.throws(() => builder.buildWidgetFrame(prepared, 3, { now: () => 0, maxSteps: 1 }),
        error => error.result === 'OVERRUN')
      assert.throws(() => prepare({ ...basic, encodedState: '[' }), error => error.result === 'INVALID_STATE')
    } finally { console.info = info }
    assert.deepEqual(records.map(({durationMs, ...record}) => {
      assert(Number.isFinite(durationMs) && durationMs >= 0)
      return record
    }), [
      {event: 'WIDGET_SNAPSHOT_RENDER', result: 'OK', appId: 'frame/v1', subtype: 3, revision: 9, stage: 'build'},
      {event: 'WIDGET_SNAPSHOT_RENDER', result: 'OVERRUN', appId: 'frame/v1', subtype: 3, revision: 9, stage: 'build'},
      {event: 'WIDGET_SNAPSHOT_RENDER', result: 'INVALID_STATE', appId: 'frame/v1', revision: 9, stage: 'prepare'}
    ])
  })

  test('strict deterministic builder matches all 54 unmodified golden inputs', () => {
    const ts = require(process.env.VERA_TYPESCRIPT_PATH || 'typescript')
    const visited = new Set()
    function checkImports(file) {
      if (visited.has(file)) return
      visited.add(file)
      const { importedFiles } = ts.preProcessFile(fs.readFileSync(file, 'utf8'), true, true)
      for (const { fileName } of importedFiles) {
        assert(fileName.startsWith('./') || fileName.startsWith('../'), `${path.relative(sourceRoot, file)} imports ${fileName}`)
        checkImports(path.resolve(path.dirname(file), fileName + '.ets'))
      }
    }
    checkImports(path.join(sourceRoot, 'runtime/WidgetFrameBuilder.ets'))
    const count = quiet(() => golden.compare(input => {
      const request = { program: { appId: input.projectId + '/' + input.versionId, projectId: input.projectId,
        versionId: input.versionId, title: input.title, icon: input.icon, vbc2: input.vbc2 },
        encodedState: input.encodedState,
        metadata: { vmGeneration: 2, revision: 5, stamp: veraStateStamp(input.vbc2), stateDigest: stateDigestOf(input.encodedState) } }
      const before = JSON.stringify(request)
      const frame = render(request, input.dimension)
      assert.equal(JSON.stringify(request), before, input.id + ': builder mutated input')
      assert.deepEqual(frame.sourceVersion, { ...request.metadata, versionId: input.versionId })
      assert(card.cardFrameBytes(frame) <= 8000, input.id + ': full frame exceeds UTF-8 budget')
      const compact = card.compactFrame(frame)
      assert(Object.hasOwn(compact, 'sourceVersion'))
      const { sourceVersion, ...strictBuilderRender } = compact
      return strictBuilderRender
    }))
    assert.equal(count, 54)
    assert.deepEqual(golden.ignoredFrameFields, ['metadata', 'actions'])
  })

  test('SHA-256 matches Node crypto for ASCII, Unicode, surrogates and padding boundaries', () => {
    const values = ['', 'abc', 'The quick brown fox jumps over the lazy dog', '\u0000\n\r\t',
      '\u72b6\u6001 caf\u00e9 \ud834\udd1e', '\ud800', '\udfff', 'a\ud800b', '\ud800\ud800\udc00\udfff',
      '\u00e9', 'e\u0301', ...[55, 56, 63, 64, 65, 119, 120, 128, 10000].map(n => 'a'.repeat(n))]
    for (const value of values) assert.equal(stateDigestOf(value), digest(value), JSON.stringify(value.slice(0, 80)))
    assert.notEqual(stateDigestOf('\u00e9'), stateDigestOf('e\u0301'), 'no Unicode normalization')
  })

  test('canonical payload digest preserves tagged insertion order and exact UTF-8 bytes', () => {
    const value = ['o', 'AppState', [['z', ['s', '\u72b6\u6001']], ['a', ['n', 7]], ['bad', ['s', '\ud800']]]]
    const payload = format.canonicalPayload(value)
    assert.equal(payload, '["o","AppState",[["z",["s","\u72b6\u6001"]],["a",["n",7]],["bad",["s","\\ud800"]]]]')
    assert.equal(format.STATE_FIELD_ORDER, 'TAGGED_INSERTION_ORDER')
    assert.deepEqual(Buffer.from(format.statePayloadBytes(payload)), Buffer.from(payload, 'utf8'))
    assert.equal(stateDigestOf(payload), digest(payload))
    const spaced = JSON.stringify(value, null, 1)
    const reordered = format.canonicalPayload(['o', 'AppState', [...value[2]].reverse()])
    assert.notEqual(stateDigestOf(payload), stateDigestOf(spaced))
    assert.notEqual(stateDigestOf(payload), stateDigestOf(reordered))
    const bytes = format.statePayloadBytes(payload)
    assert.notEqual(stateDigestOf(payload), format.statePayloadHash(basic.metadata.stamp, bytes), 'envelope hash also includes stamp + NUL')
    assert.equal(format.statePayloadHash(basic.metadata.stamp, bytes), digest(basic.metadata.stamp + '\u0000' + payload))
  })

  test('two independent Node host processes read one real Format2 envelope and produce identical digest and frame', () => {
    const state = format.canonicalPayload(['o', 'AppState', [['count', ['n', 7]], ['note', ['s', '\u72b6\u6001\ud834\udd1e\ud800']]]])
    const envelope = format.assembleStateFile({ appId: basic.program.appId, schemaVersion: 1,
      vmGeneration: 11, revision: 21, stamp: basic.metadata.stamp }, state)
    const input = { program: basic.program, envelope, dimension: 4 }
    const parent = golden.deterministic(() => fromEnvelope(input.program, envelope, 4))
    const children = Array.from({ length: 2 }, () => {
      const child = spawnSync(process.execPath, [__filename, '--host-child'], {
        input: JSON.stringify(input), encoding: 'utf8', env: process.env, timeout: 60000, maxBuffer: 1024 * 1024
      })
      assert.ifError(child.error)
      assert.equal(child.status, 0, child.stderr)
      return JSON.parse(child.stdout)
    })
    assert.equal(new Set([process.pid, ...children.map(child => child.pid)]).size, 3)
    for (const child of children) {
      assert.equal(child.encodedState, state)
      assert.equal(child.stateDigest, digest(state))
      assert.deepEqual(child.frame, parent.frame)
      assert.equal(child.frame.sourceVersion.vmGeneration, 11)
      assert.equal(child.frame.sourceVersion.revision, 21)
    }
  })

  test('preparation hashes once and all dimensions and repeated builds reuse the verified pair', () => {
    const stamps = loadVera('VeraStateStamp'), stamp = stamps.veraStateStamp, tokenDigest = stamps.stateDigest
    const deserialize = interpreter.deserializeVbc2, parse = JSON.parse
    let hashes = 0, modules = 0, states = 0, stampCalls = 0, tokens = 0
    const countedDigest = payload => { hashes++; return stateDigestOf(payload) }
    stamps.veraStateStamp = code => { stampCalls++; return stamp(code) }
    stamps.stateDigest = state => { tokens++; return tokenDigest(state) }
    interpreter.deserializeVbc2 = code => { modules++; return deserialize(code) }
    JSON.parse = (...args) => { if (args[0] === basic.encodedState) states++; return parse(...args) }
    try {
      for (const metadata of [basic.metadata, { ...basic.metadata, stateDigest: undefined }]) {
        const before = hashes, beforeModules = modules, beforeStates = states, beforeStamps = stampCalls, beforeTokens = tokens
        const prepared = prepare({ ...basic, metadata }, {}, countedDigest)
        assert.equal(hashes, before + 1)
        assert.equal(prepared.encodedState, basic.encodedState)
        assert.equal(prepared.stateDigest, digest(basic.encodedState))
        for (const dimension of [2, 3, 4, 2, 3, 4]) {
          const frame = renderPrepared(prepared, dimension)
          assert.deepEqual(frame.sourceVersion, { ...basic.metadata, versionId: basic.program.versionId })
          assert(flatten(frame.nodes).some(node => node.text === '7'))
        }
        assert.equal(hashes, before + 1, 'building a frame must not compute SHA-256')
        assert.equal(modules, beforeModules + 1, 'bytecode is deserialized once')
        assert.equal(states, beforeStates + 1, 'tagged state is parsed once')
        assert.equal(stampCalls, beforeStamps + 1, 'stamp is checked once')
        assert.equal(tokens, beforeTokens, 'Format 2 token reuses the payload digest')
      }
      const before = hashes
      assert.throws(() => prepare({ ...basic, metadata: { ...basic.metadata, stateDigest: digest('other') } }, {}, countedDigest),
        error => error instanceof builder.WidgetFrameError && error.result === 'INVALID_STATE')
      assert.equal(hashes, before + 1, 'mismatched payload must still be checked')
      const legacyTokens = tokens
      const legacy = prepare({ ...basic, metadata: { ...basic.metadata, revision: 0, stateDigest: '' } }, {}, countedDigest)
      for (const dimension of [2, 3, 4]) assert.equal(renderPrepared(legacy, dimension).sourceVersion.stateDigest, '')
      assert.equal(hashes, before + 1, 'LEGACY must not hash its payload')
      assert.equal(tokens, legacyTokens + 1, 'LEGACY token keeps the short digest')
    } finally { interpreter.deserializeVbc2 = deserialize; JSON.parse = parse; stamps.veraStateStamp = stamp; stamps.stateDigest = tokenDigest }
  })

  test('prepared frame owns immutable payload and metadata and rejects forged or copied handles', () => {
    const input = { ...basic, program: { ...basic.program }, metadata: { ...basic.metadata } }
    const prepared = prepare(input)
    assert.equal(prepared.encodedState, basic.encodedState)
    assert.equal(prepared.stateDigest, basic.metadata.stateDigest)
    assert.throws(() => { prepared.encodedState = encoded(99) }, TypeError)
    assert.throws(() => { prepared.stateDigest = digest('other') }, TypeError)
    input.metadata.revision++
    input.metadata.stamp = 'wrong'
    input.metadata.stateDigest = digest('other')
    input.encodedState = encoded(99)
    input.program.vbc2 = 'broken'
    input.program.versionId = 'wrong'
    input.program.title = 'changed'
    const initial = tracePure(() => renderPrepared(prepared))
    const first = initial.value
    initial.calls[0].state.fields.set('count', new interpreter.VeraNumberValue(99))
    const repeated = tracePure(() => renderPrepared(prepared))
    assert.notEqual(initial.calls[0].state, repeated.calls[0].state)
    assert.notEqual(initial.calls[0].host, repeated.calls[0].host)
    assert.deepEqual(repeated.value, first)
    assert.deepEqual(first.sourceVersion, { ...basic.metadata, versionId: basic.program.versionId })
    first.sourceVersion.revision++
    assert.deepEqual(renderPrepared(prepared).sourceVersion, { ...basic.metadata, versionId: basic.program.versionId })
    for (const forged of [{ ...prepared }, Object.create(prepared), { encodedState: encoded(99), stateDigest: prepared.stateDigest }, null]) {
      assert.throws(() => renderPrepared(forged),
        error => error instanceof builder.WidgetFrameError && error.result === 'INVALID_STATE')
    }
    assert.deepEqual({ ...renderPrepared(prepared) }, { ...first, sourceVersion: { ...basic.metadata, versionId: basic.program.versionId } })
  })

  test('different committed revisions prepare independently without replacing earlier verified state', () => {
    const old = prepare(basic)
    const nextState = encoded(8)
    const nextMetadata = { ...basic.metadata, revision: basic.metadata.revision + 1, vmGeneration: basic.metadata.vmGeneration + 1 }
    delete nextMetadata.stateDigest
    const next = prepare({ program: basic.program, encodedState: nextState, metadata: nextMetadata })
    for (const dimension of [2, 3, 4]) {
      const oldFrame = renderPrepared(old, dimension)
      const nextFrame = renderPrepared(next, dimension)
      assert.equal(oldFrame.sourceVersion.revision, basic.metadata.revision)
      assert.equal(nextFrame.sourceVersion.revision, nextMetadata.revision)
      assert.equal(nextFrame.sourceVersion.vmGeneration, nextMetadata.vmGeneration)
      assert.equal(nextFrame.sourceVersion.stateDigest, digest(nextState))
      assert(flatten(oldFrame.nodes).some(node => node.text === '7'))
      assert(flatten(nextFrame.nodes).some(node => node.text === '8'))
    }
  })

  test('preparation checks its own deadline including hashing before returning a reusable handle', () => {
    let now = 0
    const slowDigest = payload => { now += 10; return stateDigestOf(payload) }
    assert.throws(() => prepare(basic, { now: () => now, deadlineMs: 5 }, slowDigest),
      error => error instanceof builder.WidgetFrameError && error.result === 'OVERRUN')
    now = 0
    const budget = builder.createWidgetFrameBudget({ now: () => now, deadlineMs: 15 })
    const prepared = prepare(basic, { budget }, slowDigest)
    assert(tracePure(() => renderPrepared(prepared, 2, { budget }), () => { now += 3 }).value.live)
    assert.throws(() => tracePure(() => renderPrepared(prepared, 3, { budget }), () => { now += 3 }), error => error.result === 'OVERRUN')
    assert(renderPrepared(prepared, 3).live, 'handles are independent of operation budgets')
    for (const forged of [{ ...budget }, Object.create(budget), { deadlineMs: 15 }, null]) {
      assert.throws(() => prepare(basic, { budget: forged }), error => error.result === 'OVERRUN')
    }
    for (const limits of [{ deadlineMs: 0 }, { deadlineMs: -1 }, { deadlineMs: Infinity },
      { now: () => NaN }, { now: () => -1 }, { now: () => { throw Error('clock failed') } },
      { now: (() => { let value = 10; return () => value-- })() }]) {
      assert.throws(() => prepare(basic, limits), error => error instanceof builder.WidgetFrameError && error.result === 'OVERRUN')
    }
  })

  test('render uses saved state only, never init/view/handlers/refresh, and grants no effects capability', () => {
    const input = inputFor(source('ui.Column("default", [ui.NumberText("metric", state.count, "", "", 1), ui.Button("primary", "Change", "change", 1, true)])',
      'function widgetRefresh(state: AppState): AppState { state.count = 777; return state; }'))
    Object.freeze(input.program)
    Object.freeze(input.metadata)
    Object.freeze(input)
    const before = JSON.stringify(input)
    const { value, calls } = tracePure(() => render(input))
    assert.deepEqual(calls.map(call => call.entry), ['widget'])
    assert(flatten(value.nodes).some(node => node.text === '7'))
    assert.deepEqual(value.actions, [{ kind: 'fixed', handler: 'change', value: 1 }])
    for (const call of calls) {
      assert.equal(call.host.effectsAllowed, false)
      assert.deepEqual(call.host.pendingEffects, [])
    }
    assert.equal(JSON.stringify(input), before)
    assert.deepEqual(render(input), value)
  })

  test('pure widget and draw writes/effects fail without changing state or prior frame', () => {
    const surface = 'ui.Surface("default", 100, 100, "draw", "", "")'
    const effect = 'sdk.call("fixture/phone/Ability/action", [], "answer", "foreground");'
    const answer = 'function answer(state: AppState, result: string): AppState { return state; }'
    const cases = [
      source('ui.Text("body", "unsafe")', '', 'state.count = 42;'),
      source(surface, 'function draw(state: AppState): gfx.Shape[] { state.count = 42; return []; }'),
      'import * as sdk from "std/sdk"\n' + source('ui.Text("body", "unsafe")', answer, effect),
      'import * as sdk from "std/sdk"\n' + source(surface, answer + '\nfunction draw(state: AppState): gfx.Shape[] { ' + effect + ' return []; }')
    ]
    for (const text of cases) {
      const input = inputFor(text)
      const hosts = []
      tracePure(() => rejects(input, 'RENDER_ERROR'), entry => { assert(!['init', 'view', 'change', 'answer'].includes(entry)) })
      const invoke = UiHostEnvironment.prototype.invoke
      UiHostEnvironment.prototype.invoke = function(...args) { hosts.push(this); return invoke.apply(this, args) }
      try { rejects(input, 'RENDER_ERROR') } finally { UiHostEnvironment.prototype.invoke = invoke }
      for (const host of hosts) { assert.equal(host.effectsAllowed, false); assert.deepEqual(host.pendingEffects, []) }
    }
  })

  test('missing widget is CARD_LIMIT and reserved draw entries fail without initialization fallbacks', () => {
    rejects(inputFor(source('ui.Text("body", "ok")').replace('function widget(', 'function compact(')), 'CARD_LIMIT', /widget entry required/)
    for (const name of ['init', 'view', 'widgetRefresh']) {
      const input = inputFor(source('ui.Surface("default", 100, 100, "draw", "", "")', 'function draw(state: AppState): gfx.Shape[] { return []; }'))
      const bytecode = JSON.parse(input.program.vbc2)
      const widget = bytecode[2].find(fn => fn[0] === 'widget')
      const literal = widget[4].find(inst => inst[0] === 'push-string' && inst[1] === 'draw')
      assert(literal, 'draw string must be present in compiled widget instructions')
      literal[1] = name
      input.program.vbc2 = JSON.stringify(bytecode)
      input.metadata.stamp = veraStateStamp(input.program.vbc2)
      rejects(input, 'RENDER_ERROR', /invalid widget draw entry/)
    }
  })

  test('ambient time is unavailable in widgets and draw callbacks', () => {
    const prefix = 'import * as time from "std/time"\n'
    rejects(inputFor(prefix + source('ui.NumberText("metric", time.nowMillis(), "", "", 1)')), 'RENDER_ERROR')
    rejects(inputFor(prefix + source('ui.Surface("default", 100, 100, "draw", "", "")',
      'function draw(state: AppState): gfx.Shape[] { return [gfx.circle(time.nowMillis(), 1, 1, "ink")]; }')), 'RENDER_ERROR')
  })

  test('structural decoder limits and nonfinite surface dimensions fail as CARD_LIMIT', () => {
    let expression = 'ui.Text("body", "deep")'
    for (let i = 0; i < 9; i++) expression = 'ui.Column("default", [' + expression + '])'
    rejects(inputFor(source(expression)), 'CARD_LIMIT')
    const draw = 'function draw(state: AppState): gfx.Shape[] { return []; }'
    for (const value of ['math.pow(10, 1000)', 'math.sqrt(-1)']) {
      for (const dimensions of [value + ', 100', '100, ' + value]) {
        rejects(inputFor('import * as math from "std/math"\n' + source('ui.Surface("default", ' + dimensions + ', "draw", "", "")', draw)), 'CARD_LIMIT')
      }
    }
    rejects(inputFor(source('ui.Surface("default", 1 / 0, 100, "draw", "", "")', draw)), 'RENDER_ERROR')
    rejects(inputFor(source('ui.Surface("default", 100, 100, "draw", "", "")',
      'function draw(state: AppState): gfx.Shape[] { return [gfx.repeat(401, 1, 1, 1, [gfx.circle(1, 1, 1, "ink")])]; }')), 'CARD_LIMIT')
  })

  test('malformed tagged state, metadata, stamp and byte-exact digest fail closed', () => {
    for (const state of ['', '{', 'null', '{}', '["n","7"]', '["n",null]', '["z",0]', '["b",1]',
      '["s",2]', '["a",{}]', '["a",[["bad"]]]', '["o",7,[]]', '["o","AppState",[["count",["n",7],0]]]',
      '["o","AppState",[["count",["n",7]],["count",["n",8]]]]']) {
      rejects({ ...basic, encodedState: state }, 'INVALID_STATE')
    }
    for (const patch of [{ stamp: 'wrong' }, { stateDigest: digest('other') }, { stateDigest: '' },
      { revision: -1 }, { revision: 0.5 }, { revision: Number.MAX_SAFE_INTEGER + 1 }, { vmGeneration: -1 }, { vmGeneration: NaN }]) {
      rejects({ ...basic, metadata: { ...basic.metadata, ...patch } }, 'INVALID_STATE')
    }
    const padded = JSON.stringify(JSON.parse(basic.encodedState), null, 1)
    rejects({ ...basic, encodedState: padded }, 'INVALID_STATE')
    const paddedFrame = render({ ...basic, encodedState: padded, metadata: { ...basic.metadata, stateDigest: digest(padded) } })
    assert(paddedFrame.live)
    assert(paddedFrame.token.endsWith(':' + digest(padded)), 'token follows the exact payload bytes')
    assert(render({ ...basic, metadata: { ...basic.metadata, revision: 0, stateDigest: '' } }).live)
    for (const patch of [{ appId: 'other/v1' }, { projectId: '..' }, { versionId: '.' }, { versionId: 'a/b' },
      { projectId: 'a\\b' }, { versionId: 'bad\u0000id' }]) {
      rejects({ ...basic, program: { ...basic.program, ...patch } }, 'INVALID_STATE')
    }
  })

  test('maxSteps is one aggregate widget-plus-all-draw budget, not a fresh budget per VM', () => {
    const input = inputFor(source('ui.Column("default", [ui.Surface("default", 100, 100, "draw", "", ""), ui.Surface("default", 100, 100, "draw", "", "")])',
      'function draw(state: AppState): gfx.Shape[] { let i: number = 0; while (i < 50) { i = i + 1; } return [gfx.circle(50, 50, 10, "accent")]; }'))
    const { calls } = tracePure(() => render(input))
    assert.deepEqual(calls.map(call => call.entry), ['widget', 'draw', 'draw'])
    const total = calls.reduce((sum, call) => sum + call.steps, 0)
    assert(calls.every(call => call.steps > 0 && call.steps < total - 1))
    assert(render(input, 2, { maxSteps: total }).live)
    rejects(input, 'OVERRUN', undefined, 2, { maxSteps: total - 1 })
    rejects(input, 'OVERRUN', undefined, 2, { maxSteps: 0 })
  })

  test('deadline spans widget, every draw and projection using an injected monotonic clock', () => {
    const draw = 'function draw(state: AppState): gfx.Shape[] { return [gfx.circle(50, 50, 10, "accent")]; }'
    const surface = 'ui.Surface("default", 100, 100, "draw", "", "")'
    const one = inputFor(source(surface, draw))
    const two = inputFor(source('ui.Column("default", [' + surface + ', ' + surface + '])', draw))
    for (const [input, expected] of [[one, 'OK'], [two, 'OVERRUN']]) {
      let now = 0
      const calls = tracePure(() => expected === 'OK'
        ? render(input, 2, { now: () => now, deadlineMs: 6 })
        : rejects(input, 'OVERRUN', undefined, 2, { now: () => now, deadlineMs: 6 }),
      entry => { if (entry === 'draw') now += 4 }).calls
      assert.deepEqual(calls.map(call => call.entry), expected === 'OK' ? ['widget', 'draw'] : ['widget', 'draw', 'draw'])
    }
    let ticks = 0
    tracePure(() => render(basic, 2, { now: () => ticks++, deadlineMs: 100000 }))
    rejects(basic, 'OVERRUN', undefined, 2, { now: (() => { let tick = 0; return () => tick++ })(), deadlineMs: ticks - 1 })
    for (const limits of [{ deadlineMs: 0 }, { deadlineMs: -1 }, { deadlineMs: Infinity }, { maxSteps: -1 },
      { maxSteps: 1.5 }, { now: () => NaN }, { now: () => -1 }, { now: () => { throw Error('clock failed') } },
      { now: (() => { let value = 10; return () => value-- })() }]) rejects(basic, 'OVERRUN', undefined, 2, limits)
  })

  test('strict node ceiling is 40 including AppTheme in every card dimension', () => {
    const nodes = n => 'ui.AppTheme("clean", "", [ui.Column("default", [' + Array(n).fill('ui.Spacer("none")').join(',') + '])])'
    const atLimit = inputFor(source(nodes(38)))
    const over = inputFor(source(nodes(39)))
    for (const dimension of card.CARD_DIMENSIONS) {
      assert.equal(flatten(render(atLimit, dimension).nodes).length, 39)
      rejects(over, 'CARD_LIMIT', /40 nodes/, dimension)
    }
  })

  test('depth four and text 256 boundaries apply to expanded nodes, graphics and metadata', () => {
    const nested = levels => {
      let expression = 'ui.Text("body", "ok")'
      for (let i = 1; i < levels; i++) expression = 'ui.Column("default", [' + expression + '])'
      return 'ui.AppTheme("clean", "", [' + expression + '])'
    }
    assert(render(inputFor(source(nested(4)))).live)
    rejects(inputFor(source(nested(5))), 'CARD_LIMIT', /depth 4/)
    assert(render(inputFor(source('ui.Text("body", "' + 'x'.repeat(256) + '")'))).live)
    rejects(inputFor(source('ui.Text("body", "' + 'x'.repeat(257) + '")')), 'CARD_LIMIT', /256/)
    for (const field of ['title', 'icon']) {
      assert(render({ ...basic, program: { ...basic.program, [field]: 'x'.repeat(256) } }).live)
      rejects({ ...basic, program: { ...basic.program, [field]: 'x'.repeat(257) } }, 'CARD_LIMIT', /256/)
    }
    for (const n of [256, 257]) {
      const input = inputFor(source('ui.Surface("default", 100, 100, "draw", "", "")',
        'function draw(state: AppState): gfx.Shape[] { return [gfx.text(0, 20, 12, "left", "ink", "' + 'x'.repeat(n) + '")]; }'))
      if (n === 256) assert(render(input).live)
      else rejects(input, 'CARD_LIMIT', /256/)
    }
    rejects(inputFor(source('ui.Toggle("default", "' + 'x'.repeat(257) + '", true, "set")',
      'function set(state: AppState, value: boolean): AppState { return state; }')), 'CARD_LIMIT', /256/)
    rejects(inputFor(source('ui.NumberText("metric", state.count, "", "", 257)')), 'CARD_LIMIT', /256/)
    const expanded = 'ui.Column("default", [ui.Column("default", [ui.Column("default", [ui.Stat("default", "Label", "7", "")])])])'
    rejects(inputFor(source(expanded)), 'CARD_LIMIT', /depth 4/)
  })

  test('AppTheme is accepted only as the single root', () => {
    assert(render(inputFor(source('ui.AppTheme("clean", "", [ui.Text("body", "ok")])'))).live)
    rejects(inputFor(source('ui.Column("default", [ui.AppTheme("clean", "", [ui.Text("body", "nested")])])')), 'CARD_LIMIT', /AppTheme must be the widget root/)
    rejects(inputFor(source('ui.AppTheme("clean", "", [inner(state)])',
      'function inner(state: AppState): ui.View { return ui.AppTheme("soft", "", [ui.Text("body", "nested")]); }')), 'CARD_LIMIT', /AppTheme must be the widget root/)
    rejects(inputFor(source('ui.Image("default", "fixture.png", "unsafe")')), 'CARD_LIMIT', /Not card-safe: image/)
  })

  test('typed action allowlist uses enabled fixed/switch/surface/TOUCH_ACTION descriptors and deduplicates', () => {
    const expected = {
      'widget-counter': [{ kind: 'fixed', handler: 'change', value: -1 }, { kind: 'fixed', handler: 'change', value: 1 }],
      'widget-drum-motion': [{ kind: 'TOUCH_ACTION' }, { kind: 'fixed', handler: 'hit', value: 1 }],
      'widget-switch': [{ kind: 'switch', handler: 'setFocus' }, { kind: 'switch', handler: 'setDone' }],
      'widget-panda': [{ kind: 'TOUCH_ACTION' }, { kind: 'surface', handler: 'pandaTouch', width: 100, height: 100 }],
      'widget-rich': [{ kind: 'TOUCH_ACTION' }, { kind: 'surface', handler: 'onTouch', width: 100, height: 100 }]
    }
    const { WidgetSession } = loadVera('VeraLiveWidget')
    for (const [name, actions] of Object.entries(expected)) {
      const text = readExample(name)
      const code = compileVeraSource(text).vbc2
      const saved = golden.deterministic(() => new WidgetSession(code, 'v1', '').encodedState())
      assert.deepEqual(render(inputFor(text, saved)).actions, actions, name)
    }
    const duplicate = source('ui.Column("default", [ui.Button("primary", "A", "change", 1, true), ui.Button("secondary", "B", "change", 1, true), ui.Button("primary", "Disabled", "change", 2, false), ui.IconButton("primary", "plus", "Add", "change", 3, true)])')
    assert.deepEqual(render(inputFor(duplicate)).actions, [{ kind: 'fixed', handler: 'change', value: 1 }, { kind: 'fixed', handler: 'change', value: 3 }])
    rejects(inputFor('import * as math from "std/math"\n' + source('ui.Button("primary", "Bad", "change", math.sqrt(-1), true)')), 'CARD_LIMIT', /action value must be a number/)
  })

  test('compatibility frames omit snapshot fields and retain the original 8000-character boundary', () => {
    const { WidgetSession } = loadVera('VeraLiveWidget')
    const session = new WidgetSession(basic.program.vbc2, basic.program.versionId, basic.encodedState)
    const compact = card.compactFrame(session.frame('frame', '', 'W'))
    assert(!Object.hasOwn(compact, 'sourceVersion'))
    assert(!Object.hasOwn(compact, 'actions'))
    const title = 'x'.repeat(8000 - JSON.stringify(compact).length)
    const atLimit = session.frame('frame', title, 'W')
    assert.equal(JSON.stringify(card.compactFrame(atLimit)).length, 8000)
    assert.throws(() => session.frame('frame', title + 'x', 'W'), /widget binding exceeds size budget/)
    assert.deepEqual(card.compactFrame(render(basic)).actions, [])
  })

  test('8000-byte UTF-8 limit reserves delivery IDs and counts compact metadata and actions', () => {
    const frameLimit = 8000 - card.CARD_DELIVERY_RESERVE_BYTES
    const make = n => {
      const texts = Array(8).fill('ui.Text("body", "' + '\u754c'.repeat(256) + '")')
      for (let i = 0; i < 4; i++) texts.push('ui.Text("body", "' + 'x'.repeat(Math.max(0, Math.min(256, n - i * 256))) + '")')
      texts.push('ui.Button("primary", "A", "change", 1, true)')
      return inputFor(source('ui.Column("default", [' + texts.join(',') + '])'))
    }
    let low = 0, high = 1024
    assert(render(make(low)).live, 'lower bound must fit')
    rejects(make(high), 'CARD_LIMIT', /size budget/)
    while (low < high) {
      const middle = Math.ceil((low + high) / 2)
      try { render(make(middle)); low = middle } catch (error) {
        assert.equal(error.result, 'CARD_LIMIT')
        assert.match(error.message, /size budget/)
        high = middle - 1
      }
    }
    const input = make(low)
    const atLimit = render(input)
    const compact = card.compactFrame(atLimit)
    assert.equal(card.cardFrameBytes(atLimit), Buffer.byteLength(JSON.stringify(compact), 'utf8'))
    assert.equal(card.cardFrameBytes(atLimit), 7872, 'fixture must land exactly on reserved byte boundary')
    assert.equal(card.cardFrameBytes(atLimit), frameLimit)
    assert(JSON.stringify(compact).length < frameLimit)
    const { compactWidgetDelivery } = loadSource(path.join(sourceRoot, 'widget/WidgetAction.ets'))
    const delivered = compactWidgetDelivery(atLimit, '18446744073709551615', crypto.randomUUID(), crypto.randomUUID())
    assert.equal(Buffer.byteLength(JSON.stringify(delivered), 'utf8'), card.cardFrameBytes(atLimit) + 112)
    assert(Buffer.byteLength(JSON.stringify(delivered), 'utf8') <= 8000)
    assert.equal(atLimit.formId, '')
    assert.equal(atLimit.seq, '')
    rejects(make(low + 1), 'CARD_LIMIT', /size budget/)
    rejects({ ...input, program: { ...input.program, title: input.program.title + 'x' } }, 'CARD_LIMIT', /size budget/)
    const withoutVersion = { ...compact }
    delete withoutVersion.sourceVersion
    assert(Buffer.byteLength(JSON.stringify(withoutVersion), 'utf8') + 1 <= frameLimit, 'one-byte overflow would fit if metadata were excluded')
    assert.deepEqual(compact.actions, [{ kind: 'fixed', handler: 'change', value: 1 }])
    const withoutActions = { ...compact, actions: [] }
    assert(Buffer.byteLength(JSON.stringify(withoutActions), 'utf8') + 1 <= frameLimit, 'one-byte overflow would fit if actions were excluded')
  })

  test('compact JSON retains readonly sourceVersion and typed actions without aliasing input metadata', () => {
    const input = inputFor(source('ui.Button("primary", "Change", "change", 1, true)'))
    const frame = render(input)
    const expected = { ...input.metadata, versionId: input.program.versionId }
    const modelSource = fs.readFileSync(path.join(sourceRoot, 'widget/CardModel.ets'), 'utf8')
    const versionFields = modelSource.match(/export interface WidgetSourceVersion \{([^}]+)\}/)[1]
    for (const field of Object.keys(expected)) assert.match(versionFields, new RegExp('readonly ' + field + ':'))
    assert.notEqual(frame.sourceVersion, input.metadata)
    input.metadata.revision++
    assert.deepEqual(frame.sourceVersion, expected)
    const restored = JSON.parse(JSON.stringify(card.compactFrame(frame)))
    assert.deepEqual(restored.sourceVersion, expected)
    assert.deepEqual(restored.actions, [{ kind: 'fixed', handler: 'change', value: 1 }])
    assert.deepEqual(card.compactFrame({ ...frame, nodes: card.normalizeNodes(restored.nodes), sourceVersion: restored.sourceVersion, actions: restored.actions }), restored)
  })

  test('uninitialized placeholder has neither sourceVersion nor actionable bindings', () => {
    for (const dimension of [2, 3, 4, 999]) {
      const frame = builder.placeholderFrame(dimension, 'v1')
      const compact = JSON.parse(JSON.stringify(card.compactFrame(frame)))
      assert.equal(frame.live, false)
      assert.equal(frame.status, 'Open app to initialize state')
      assert.equal(frame.versionId, 'v1')
      assert.equal(frame.dimension, card.cardSize(dimension).dimension)
      assert.deepEqual(frame.nodes, [])
      assert.deepEqual(frame.actions, [])
      assert.equal(frame.token, '')
      assert(!Object.hasOwn(compact, 'sourceVersion'))
      assert(!Object.hasOwn(compact, 'actions'))
    }
  })
  console.log('widget-frame-builder-check: ' + passed + ' passed, ' + failed + ' failed; host sources only, not device/ArkTS validation')
}
