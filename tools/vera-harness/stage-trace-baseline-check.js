'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const {spawn} = require('node:child_process')
const {normalize, artifact, compare, parseArgs, captureFile, compareFile} = require('./stage-trace-baseline')
const posix = process.platform !== 'win32'

const clone = value => JSON.parse(JSON.stringify(value))
const raw = [
  {session: 72, at: 100, event: 'EFFECT_REQUEST', attributes: {id: 91, generation: 8, rawTarget: 'target-hash', params: 'params-hash'}},
  {session: 72, at: 101, event: 'TICK_SKIPPED', attributes: {reason: 'PENDING_EDIT', tickerId: 'ticker-hash'}},
  {session: 72, at: 102, event: 'DRAW', attributes: {nodeId: 7, result: 'OK'}},
  {session: 72, at: 103, event: 'SNAPSHOT', attributes: {digest: 'state-hash'}},
  {session: 72, at: 104, event: 'EFFECT_RESULT', attributes: {id: 91, generation: 8, outcome: 'OK'}},
  {session: 72, at: 105, event: 'EFFECT_REQUEST', attributes: {id: 91, generation: 10}},
  {session: 99, at: 106, event: 'FRAME', attributes: {treeHash: 'tree-hash'}},
  {session: 72, at: 107, event: 'EXECUTE', attributes: {id: 42}}
]
const before = clone(raw), normalized = normalize(raw)
assert.deepEqual(raw, before)
assert.equal(normalized[0].attributes.id, normalized[4].attributes.id)
assert.equal(normalized[5].attributes.generation, 2)
assert.equal(normalized[2].attributes.nodeId, 7)
assert.equal(normalized[7].attributes.id, 42)
assert.equal(normalized[6].session, 'session-2')
assert(normalized.every(record => record.at === 0))
const shifted = raw.map(record => ({...record, session: record.session + 500, at: record.at + 3000,
  attributes: {...record.attributes, ...(record.attributes.generation !== undefined ? {generation: record.attributes.generation + 30} : {}),
    ...(/^EFFECT_/.test(record.event) ? {id: record.attributes.id + 800} : {})}}))
assert.deepEqual(normalize(shifted), normalized)
const expected = artifact([{name: 'fixture', segments: [raw]}])
for (const mutate of [
  events => { [events[1], events[2]] = [events[2], events[1]] },
  events => { events.splice(1, 1) },
  events => { events.push(clone(events[0])) },
  events => { events[1].attributes.reason = 'COMPOSING' },
  events => { events[3].attributes.digest = 'wrong-content' },
  events => { events[6].attributes.treeHash = 'wrong-tree' },
  events => { events[0].attributes.params = 'wrong-params' },
  events => { events[2].attributes.nodeId = 8 },
  events => { events[4].attributes.id = 'effect-2' },
  events => { events[5].attributes.generation = 1 }
]) {
  const actual = clone(expected)
  mutate(actual.scenarios[0].segments[0])
  assert.throws(() => compare(expected, actual), /full normalized trace mismatch/)
}
for (const mutate of [
  records => { [records[1], records[2]] = [records[2], records[1]] },
  records => { records.splice(1, 1) },
  records => { records[1].attributes.reason = 'COMPOSING' },
  records => { records[3].attributes.digest = 'wrong-content' },
  records => { records[4].attributes.id = 92 },
  records => { records[5].attributes.generation = 9 },
  records => { records[2].attributes.nodeId = 8 }
]) {
  const changed = clone(raw); mutate(changed)
  assert.throws(() => compare(expected, artifact([{name: 'fixture', segments: [changed]}])), /full normalized trace mismatch/)
}
const renamed = clone(expected); renamed.scenarios[0].name = 'wrong scenario'
assert.throws(() => compare(expected, renamed))
const alternate = artifact([{name: 'fixture', segments: [raw, raw]}])
assert.throws(() => compare(expected, alternate))
assert.equal(parseArgs([]), null)
assert.equal(parseArgs(['--capture', '--output', '/tmp/file']).mode, 'capture')
assert.equal(parseArgs(['--compare', '--output', '/tmp/file']).mode, 'compare')
for (const args of [['--output', '/tmp/file'], ['--capture'], ['--compare'], ['--capture', '--compare', '--output', '/tmp/file'],
  ['--capture', '--output', '/tmp/file', '--force'], ['--capture', '--output', '--compare']]) assert.throws(() => parseArgs(args), /usage:/)

const temporary = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'vera-stage-trace-test-'))
async function main() {
  try {
    const file = path.join(temporary, 'baseline.json'), missing = path.join(temporary, 'missing.json')
    const link = fs.linkSync
    let published = false
    fs.linkSync = (source, target) => {
      assert(!fs.existsSync(target))
      if (posix) {assert.equal(fs.statSync(source).mode & 0o777, 0o600)}
      assert.deepEqual(JSON.parse(fs.readFileSync(source, 'utf8')), expected)
      published = true
      return link(source, target)
    }
    try { captureFile(file, expected) } finally { fs.linkSync = link }
    assert(published, 'publish only the fully written temporary file')
    const raced = path.join(temporary, 'raced.json')
    fs.linkSync = (source, target) => { fs.writeFileSync(target, 'competitor', {flag: 'wx'}); return link(source, target) }
    try { assert.throws(() => captureFile(raced, expected), /EEXIST/) } finally { fs.linkSync = link }
    assert.equal(fs.readFileSync(raced, 'utf8'), 'competitor')
    if (posix) assert.equal(fs.statSync(file).mode & 0o777, 0o600)
    const bytes = fs.readFileSync(file), stat = fs.statSync(file)
    compareFile(file, clone(expected))
    assert.throws(() => compareFile(file, alternate))
    assert.deepEqual(fs.readFileSync(file), bytes)
    assert.equal(fs.statSync(file).mtimeMs, stat.mtimeMs)
    assert.equal(fs.statSync(file).ino, stat.ino)
    assert.throws(() => compareFile(missing, expected), /ENOENT/)
    assert(!fs.existsSync(missing))
    assert.throws(() => captureFile(file, alternate), /existing output/)
    const hardlink = path.join(temporary, 'hardlink.json')
    fs.linkSync(file, hardlink)
    assert.throws(() => captureFile(hardlink, alternate), /existing output/)
    assert.throws(() => captureFile(temporary, expected))
    assert.throws(() => captureFile(path.join(temporary, 'absent-parent', 'new.json'), expected), /ENOENT/)
    if (posix) {
      const symlink = path.join(temporary, 'link.json'), dangling = path.join(temporary, 'dangling.json')
      fs.symlinkSync(file, symlink); fs.symlinkSync(missing, dangling)
      for (const link of [symlink, dangling]) assert.throws(() => captureFile(link, expected), /existing output/)
      assert.throws(() => compareFile(symlink, expected))
      const directoryLink = path.join(temporary, 'directory-link')
      fs.symlinkSync(temporary, directoryLink)
      assert.throws(() => captureFile(path.join(directoryLink, 'new.json'), expected), /ancestor/)
      assert.throws(() => compareFile(path.join(directoryLink, 'baseline.json'), expected), /ancestor/)
    }
    for (const target of [__filename, path.join(__dirname, 'stage-trace-baseline.js'), path.join(__dirname, 'never-write.json'),
      path.resolve(__dirname, '../../CLAUDE.md')]) assert.throws(() => captureFile(target, expected), /outside repository/)
    assert.deepEqual(fs.readFileSync(file), bytes)
    assert(!fs.existsSync(missing))
    assert.throws(() => captureFile(path.join(temporary, 'not-created.json'), {invalid: 1n}))
    assert(!fs.existsSync(path.join(temporary, 'not-created.json')))
    assert(!fs.readdirSync(temporary).some(name => name.startsWith('.vera-stage-trace-')))
    const originalSourceRoot = process.env.VERA_SOURCE_ROOT
    process.env.VERA_SOURCE_ROOT = temporary
    try { assert.throws(() => captureFile(path.join(temporary, 'input.json'), expected), /outside repository and source inputs/) }
    finally {
      if (originalSourceRoot === undefined) delete process.env.VERA_SOURCE_ROOT
      else process.env.VERA_SOURCE_ROOT = originalSourceRoot
    }
    const stageTrace = path.join(__dirname, 'stage-trace-check.js')
    const timeout = 120000, maxOutput = 1024 * 1024
    const run = (args, expectedStatus = 0) => new Promise((resolve, reject) => {
      const context = `stage-trace-check.js ${args.length ? args.join(' ') : '(default)'}`
      const child = spawn(process.execPath, [stageTrace, ...args], {stdio: ['ignore', 'pipe', 'pipe']})
      let failure
      const stop = reason => {
        if (failure) return
        failure = reason
        child.kill('SIGKILL')
      }
      const collect = name => {
        const chunks = []
        let size = 0
        child[name].on('data', chunk => {
          if (failure) return
          size += chunk.length
          if (size > maxOutput) stop(`${name} exceeded ${maxOutput} bytes`)
          else chunks.push(chunk)
        })
        return () => Buffer.concat(chunks).toString('utf8')
      }
      const readStdout = collect('stdout'), readStderr = collect('stderr')
      const timer = setTimeout(() => stop(`timed out after ${timeout} ms`), timeout)
      child.on('error', error => { failure ??= error.message })
      child.on('close', (status, signal) => {
        clearTimeout(timer)
        const stdout = readStdout(), stderr = readStderr()
        const diagnostic = `${context}: exit status ${status}, signal ${signal}\n${stdout}\n${stderr}`
        if (failure || status !== expectedStatus) {
          reject(new Error(`${failure || `expected exit status ${expectedStatus}`}\n${diagnostic}`))
        } else resolve({stdout, stderr, diagnostic})
      })
    })
    const runTogether = async (...runs) => {
      const results = await Promise.allSettled(runs)
      return results.map(result => {
        if (result.status === 'rejected') throw result.reason
        return result.value
      })
    }
    const filesBeforeDefault = fs.readdirSync(temporary).sort()
    const defaultRun = await run([])
    assert.match(defaultRun.stdout, /0 failed/, defaultRun.diagnostic)
    assert(!defaultRun.stdout.includes('MOCKED capture '), defaultRun.diagnostic)
    assert.deepEqual(fs.readdirSync(temporary).sort(), filesBeforeDefault, 'default run must not write files')
    const first = path.join(temporary, 'first.json'), second = path.join(temporary, 'second.json')
    const [, , implicit] = await runTogether(
      run(['--capture', '--output', first]), run(['--capture', '--output', second]),
      run(['--output', missing], 1)
    )
    assert.match(implicit.stderr, /usage:/, implicit.diagnostic)
    assert(!fs.existsSync(missing))
    assert.deepEqual(fs.readdirSync(temporary).sort(),
      [...filesBeforeDefault, path.basename(first), path.basename(second)].sort())
    assert.deepEqual(fs.readFileSync(first), fs.readFileSync(second), 'two independent runs must be byte-identical')
    const full = JSON.parse(fs.readFileSync(first, 'utf8'))
    assert.equal(full.environment, 'MOCKED')
    assert.deepEqual(full.scenarios.map(scenario => scenario.name), [
      'real renderer load/action order, reveal and payload privacy',
      'real previews have independent sessions and disabled rendering never hashes',
      'real renderer traps clear effects, stop timers and never commit input',
      'real field-action queue blocks composition, applies in order and drops stale actions',
      'real ticker gates preserve elapsed time and trace delivered/skipped ticks',
      'real surface gates, frame execution and draw keep effects fenced',
      'real effect requests/results route current replies and gate stale callbacks',
      'resume reports both reload decisions without extra store loads',
      'surface summaries follow actual save gates and executed draws after effects and view',
      'effect requests forward raw mode and generation through consent and direct calls',
      'field cancellation traces only removed actions with the existing reasons',
      'MOCKED fixed-step fast ticker defers pending edits and retains elapsed gap',
      'MOCKED preview-mode transitions and dark callbacks redraw without persistence',
      'MOCKED consent queue blocks followers then routes out-of-order replies by effect identity',
      'MOCKED corrupt-state recovery commits before publishing a fresh state',
      'MOCKED save failure rolls back input without publishing or changing durable state',
      'MOCKED stale-revision reload fails closed when generation publication cannot be saved',
      'MOCKED view and draw failures preserve commit policy and effect fencing',
      'MOCKED resolved effect failure strings retain classified outcomes and payload hashes'
    ])
    const rendererLoad = full.scenarios.find(scenario => scenario.name === 'real renderer load/action order, reveal and payload privacy')
    assert.equal(rendererLoad.segments[0][0].event, 'TIMERS_STOPPED', 'capture must include setup events even if check clears its local array')
    assert(rendererLoad.segments[0].some(record => record.event === 'STATE_COMMIT_OK'))
    const firstBytes = fs.readFileSync(first), firstStat = fs.statSync(first)
    if (posix) fs.chmodSync(first, 0o400)
    const corrupted = clone(full)
    const reasonRecord = corrupted.scenarios.flatMap(scenario => scenario.segments.flat()).find(record => record.attributes.reason === 'PENDING_EDIT')
    assert(reasonRecord); reasonRecord.attributes.reason = 'WRONG_REASON'
    const bad = path.join(temporary, 'bad.json'); captureFile(bad, corrupted)
    // A good and a corrupted compare are independent, so run them together.
    const [, failed] = await runTogether(
      run(['--compare', '--output', first]),
      run(['--compare', '--output', bad], 1)
    )
    assert.deepEqual(fs.readFileSync(first), firstBytes)
    assert.equal(fs.statSync(first).mtimeMs, firstStat.mtimeMs)
    if (posix) assert.equal(fs.statSync(first).mode & 0o777, 0o400)
    assert.match(failed.stderr, /full normalized trace mismatch/, failed.diagnostic)
    assert.deepEqual(JSON.parse(fs.readFileSync(bad, 'utf8')), corrupted)
    console.log('stage-trace-baseline-check: PASS normalization, full-sequence mutations, safe atomic 0600 capture, read-only compare, two-run MOCKED determinism (' + full.scenarios.length + ' scenarios)')
  } finally { fs.rmSync(temporary, {recursive: true, force: true}) }
}
main().catch(error => { console.error(error); process.exitCode = 1 })
