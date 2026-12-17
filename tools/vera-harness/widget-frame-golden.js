'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const crypto = require('node:crypto')
const { loadVera } = require('./source-loader')

const baselinePath = path.join(__dirname, 'fixtures/widget-frame-baseline.json')
const fixtures = [
  { name: 'widget-counter', field: 'count', title: 'Widget counter' },
  { name: 'widget-drum-motion', field: 'hits', title: 'Motion drum' },
  { name: 'widget-rich', field: 'taps', title: 'Surface effects' }
]
const dimensions = [2, 3, 4]
const versions = ['v1', 'v2']
const ignoredFrameFields = ['metadata', 'actions']
const determinism = { now: 1700000000000, randomSeed: 439041101 }
const comparison = 'Exact compactFrame render data, including tokens, identity, node.action and node.pointer. Only root metadata and actions are omitted to permit future non-render builder output; no other fields are ignored.'
const limitations = [
  'Host execution of current ArkTS sources; no native ArkUI layout, device, SDK validation or performance assertions.',
  'Empty means no saved state (init runs); typical restores a tagged state with the visible numeric field set to 7.',
  'Large restores the visible numeric field at 123456789 plus a synthetic unused _goldenPayload string exceeding 16000 encoded characters; existing scalar fixture schemas have no naturally large collection.',
  'Frames only: no tap execution, settling, refresh, effects, persistence, rejection cases or size-aware widget(state, size) program branches.',
  'Observed pre-extraction behavior is a regression baseline, not an independent correctness oracle.'
]

function deterministic(run) {
  const now = Date.now, random = Math.random
  let seed = determinism.randomSeed
  Date.now = () => determinism.now
  Math.random = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return seed / 4294967296
  }
  try { return run() } finally { Date.now = now; Math.random = random }
}

function canonical(value) {
  if (Array.isArray(value)) return value.map(canonical)
  if (value !== null && typeof value === 'object') {
    return Object.fromEntries(Object.keys(value).sort().map(key => [key, canonical(value[key])]))
  }
  return value
}

function sha256(value) {
  return crypto.createHash('sha256').update(value).digest('hex')
}

function renderOutput(frame) {
  assert(frame && !Array.isArray(frame) && typeof frame === 'object', 'expected a compact frame object')
  const output = Object.fromEntries(Object.entries(frame).filter(([key]) => !ignoredFrameFields.includes(key)))
  return canonical(JSON.parse(JSON.stringify(output)))
}

function frameHash(frame) {
  return sha256(JSON.stringify(renderOutput(frame)))
}

function compareFrame(expected, actual, label = 'widget frame') {
  assert.deepEqual(renderOutput(actual), renderOutput(expected), label + ': compact render output changed')
}

function prepare() {
  const { compileVeraSource } = loadVera('VeraCompiler')
  const { WidgetSession } = loadVera('VeraLiveWidget')
  return fixtures.map(fixture => {
    const source = 'examples/' + fixture.name + '.vera'
    const text = fs.readFileSync(path.join(__dirname, source), 'utf8').replace(/\r\n/g, '\n')
    const vbc2 = compileVeraSource(text).vbc2
    const initial = new WidgetSession(vbc2, 'v1', '').encodedState()
    const stateWith = (value, large) => {
      const encoded = JSON.parse(initial)
      assert.equal(encoded[0], 'o', fixture.name + ': expected tagged object state')
      const field = encoded[2].find(([name]) => name === fixture.field)
      assert(field && field[1][0] === 'n', fixture.name + ': expected numeric field ' + fixture.field)
      field[1][1] = value
      if (large) encoded[2].push(['_goldenPayload', ['s', 'golden-state-'.repeat(1400)]])
      return JSON.stringify(encoded)
    }
    const typical = stateWith(7, false), large = stateWith(123456789, true)
    assert(large.length > 16000, fixture.name + ': large state must exceed the binding budget')
    const states = [
      { name: 'empty', saved: '', encodedState: initial },
      { name: 'typical', saved: typical, encodedState: typical },
      { name: 'large', saved: large, encodedState: large }
    ]
    for (const state of states) {
      assert.equal(new WidgetSession(vbc2, 'v1', state.saved).encodedState(), state.encodedState)
    }
    return { name: fixture.name, source, sourceSha256: sha256(text), bytecodeSha256: sha256(vbc2), states, vbc2, title: fixture.title }
  })
}

function casesFor(prepared) {
  return prepared.flatMap(fixture => dimensions.flatMap(dimension => versions.flatMap(versionId =>
    fixture.states.map(state => ({
      id: [fixture.name, dimension, versionId, state.name].join('/'),
      fixture: fixture.name, dimension, versionId, state: state.name,
      projectId: 'golden-' + fixture.name, title: fixture.title, icon: 'W',
      vbc2: fixture.vbc2, saved: state.saved, encodedState: state.encodedState
    })))))
}

function createCases() {
  return deterministic(() => casesFor(prepare()))
}

function renderSession(input) {
  const { WidgetSession, compactFrame } = loadVera('VeraLiveWidget')
  const session = new WidgetSession(input.vbc2, input.versionId, input.saved)
  const frame = compactFrame(session.frame(input.projectId, input.title, input.icon, input.dimension))
  assert.equal(session.encodedState(), input.encodedState, input.id + ': frame mutated state')
  return frame
}

function collect(renderer = renderSession) {
  return deterministic(() => {
    const prepared = prepare()
    const cases = casesFor(prepared).map(input => {
      const frame = renderOutput(renderer(input))
      assert.equal(frame.live, true, input.id + ': expected a live frame')
      assert.equal(frame.dimension, input.dimension, input.id + ': wrong dimension')
      assert.equal(frame.versionId, input.versionId, input.id + ': wrong version')
      assert(JSON.stringify(frame).length <= 8000, input.id + ': compact frame exceeds binding budget')
      return { id: input.id, fixture: input.fixture, dimension: input.dimension, versionId: input.versionId,
        state: input.state, sha256: frameHash(frame), frame }
    })
    assert.equal(new Set(cases.map(item => item.id)).size, cases.length)
    return { schema: 'vera-widget-frame-baseline-v1', comparison, ignoredFrameFields, determinism, limitations,
      fixtures: prepared.map(({ vbc2, title, ...fixture }) => ({ ...fixture, title })), cases }
  })
}

function readBaseline() {
  const baseline = JSON.parse(fs.readFileSync(baselinePath, 'utf8'))
  assert.equal(baseline.schema, 'vera-widget-frame-baseline-v1')
  assert.equal(baseline.cases.length, fixtures.length * dimensions.length * versions.length * 3)
  assert.equal(new Set(baseline.cases.map(item => item.id)).size, baseline.cases.length)
  for (const item of baseline.cases) assert.equal(frameHash(item.frame), item.sha256, item.id + ': corrupt golden hash')
  return baseline
}

function compare(renderer = renderSession) {
  const expected = readBaseline(), actual = collect(renderer)
  assert.deepEqual({ ...actual, cases: undefined }, { ...expected, cases: undefined }, 'golden inputs or contract changed')
  for (let index = 0; index < expected.cases.length; index++) {
    const before = expected.cases[index], after = actual.cases[index]
    assert.deepEqual({ ...after, frame: undefined, sha256: undefined }, { ...before, frame: undefined, sha256: undefined })
    compareFrame(before.frame, after.frame, before.id)
    assert.equal(after.sha256, before.sha256, before.id + ': golden hash mismatch')
  }
  return actual.cases.length
}

function main(args) {
  assert(args.length === 0 || (args.length === 1 && args[0] === '--capture'),
    'usage: node tools/vera-harness/widget-frame-golden.js [--capture]')
  if (args[0] === '--capture') {
    const baseline = collect()
    fs.writeFileSync(baselinePath, JSON.stringify(baseline, null, 2) + '\n')
    console.log('Captured ' + baseline.cases.length + ' pre-extraction widget frames: ' + baselinePath)
  } else {
    console.log('Widget frame golden: ' + compare() + ' cases match (read-only)')
  }
}

module.exports = { fixtures, dimensions, versions, ignoredFrameFields, deterministic, createCases, renderSession,
  renderOutput, frameHash, compareFrame, collect, readBaseline, compare }

if (require.main === module) main(process.argv.slice(2))
