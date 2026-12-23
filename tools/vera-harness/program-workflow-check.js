'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {AgentHost} = loadVera('agent/AgentHost')
const {OperationController} = loadVera('OperationCancellation')
const {ProgramEditContext, ProgramRepairResponse, ProgramRewriteRequest, ProgramRewriteResponse, codeRequestKind} = loadVera('codewriter/routing/CodeRequestRouter')
const {ProgramRepairInput, programRepairWorkflow} = loadVera('workflows/ProgramRepairWorkflow')
const {ProgramRewriteInput, programRewriteWorkflow} = loadVera('workflows/ProgramRewriteWorkflow')

const good = `import * as ui from "std/ui"
@jsonable
class AppState { n: number; }
function init(): AppState { return {n: 4}; }
function view(state: AppState): ui.View { return ui.AppTheme("clean", "", [ui.Section("content", "", "", [ui.Text("body", ui.numberToString(16 / (state.n + 4)))])]); }`
const broken = good.replace('state.n + 4', 'state.n - 4')
const fix = '<<<<<<< SEARCH\n16 / (state.n - 4)\n=======\n16 / (state.n + 4)\n>>>>>>> REPLACE'

function fixture(replies) {
  const host = new AgentHost(), calls = [], statuses = []
  host.language = 'language'
  host.status = status => { statuses.push(status) }
  host.cancellation = new OperationController()
  host.lookup = async need => { calls.push(['lookup', need]); return 'phone functions' }
  host.handleCodeRequest = async request => {
    calls.push([codeRequestKind(request), request.attempt, request.thinking])
    const reply = replies.shift()
    assert.notEqual(reply, undefined, 'unexpected extra model request')
    const text = typeof reply === 'function' ? reply(request, host) : reply
    return Object.assign(request instanceof ProgramRewriteRequest
      ? new ProgramRewriteResponse() : new ProgramRepairResponse(), {text})
  }
  return {host, calls, statuses}
}

;(async () => {
  let {host, calls, statuses} = fixture([])
  const settled = await programRepairWorkflow.run(new ProgramRepairInput(good, 'counter'), host)
  assert.ok(settled.accepted)
  assert.ok(settled.vbc2)
  assert.deepEqual(calls, [])
  assert.deepEqual(statuses, [])

  ;({host, calls, statuses} = fixture([request => {
    assert.equal(request.language, 'language')
    assert.equal(request.languageStyle, 'standard')
    assert.equal(request.editContext.source, broken)
    assert.equal(request.editContext.plain, true)
    return 'no edits'
  }, 'no edits']))
  const failed = await programRepairWorkflow.run(new ProgramRepairInput(broken, 'counter'), host)
  assert.equal(failed.accepted, false)
  assert.equal(failed.source, broken, 'retained source does not mean the candidate passed')
  assert.equal(failed.vbc2, '')
  assert.match(failed.errors, /division by zero/)
  assert.equal(failed.repair.rounds, 2)
  assert.deepEqual(statuses, ['Repairing the program...'])

  const custom = new ProgramRepairInput(broken, 'counter')
  const context = new ProgramEditContext()
  custom.check = candidate => candidate === broken ? 'custom check' : ''
  custom.repairLanguage = 'repair guide'
  custom.editContext = context
  custom.languageStyle = 'edit'
  ;({host, calls, statuses} = fixture([request => {
    assert.equal(request.problem, 'custom check')
    assert.equal(request.language, 'repair guide')
    assert.equal(request.editContext, context)
    assert.equal(request.languageStyle, 'edit')
    return fix
  }]))
  assert.ok((await programRepairWorkflow.run(custom, host)).accepted)
  assert.deepEqual(calls, [['programRepair', 0, false]])
  assert.deepEqual(statuses, ['Repairing the program...'])

  const alternative = good.replace('state.n + 4', 'state.n + 5')
  const refix = '<<<<<<< SEARCH\n16 / (state.n + 4)\n=======\n16 / (state.n + 5)\n>>>>>>> REPLACE'
  ;({host, calls, statuses} = fixture([request => {
    assert.equal(request.problem, 'already checked')
    return fix
  }, request => {
    assert.equal(request.source, good)
    assert.equal(request.problem, 'needs another edit')
    return refix
  }]))
  const input = new ProgramRepairInput(broken, 'counter')
  const checked = []
  input.initialError = 'already checked'
  input.check = candidate => { checked.push(candidate); return candidate === alternative ? '' : 'needs another edit' }
  const repaired = await programRepairWorkflow.run(input, host)
  assert.ok(repaired.accepted)
  assert.equal(repaired.checkMs, 0)
  assert.deepEqual(checked, [good, alternative], 'recheck each applied edit, but not the original candidate')
  assert.deepEqual(calls, [['programRepair', 0, false], ['programRepair', 1, false]])
  assert.deepEqual(statuses, [])

  const {NeedsPlan, NeedScreen} = loadVera('NeedsPlan')
  const {checkProgram} = loadVera('workflows/ProgramValidation')
  const shared = new ProgramRepairInput(broken, 'counter with an editor')
  shared.app = new NeedsPlan()
  shared.app.startScreen = 'overview'
  shared.app.screens = ['overview', 'editor'].map(id => Object.assign(new NeedScreen(), {id}))
  shared.initialError = 'already checked'
  ;({host, calls} = fixture([request => {
    assert.equal(request.problem, 'already checked')
    return fix
  }, request => {
    assert.equal(request.source, good)
    assert.equal(request.problem, checkProgram(good, shared.app))
    return null
  }]))
  const rejected = await programRepairWorkflow.run(shared, host)
  assert.equal(rejected.accepted, false, 'a plain program cannot replace the planned screens')
  assert.equal(rejected.source, broken)
  assert.equal(rejected.errors, 'no answer for the repair')
  assert.deepEqual(calls, [['programRepair', 0, false], ['programRepair', 1, false]])

  ;({host, calls} = fixture([request => {
    assert.equal(request.phone, 'phone functions')
    return good
  }]))
  assert.ok((await programRewriteWorkflow.run(new ProgramRewriteInput(broken, 'fix the counter', 'counter'), host)).vbc2)
  assert.deepEqual(calls, [['lookup', 'fix the counter'], ['programRewrite', 0, false]])

  ;({host, calls} = fixture([broken, request => {
    assert.equal(request.source, broken)
    assert.match(request.problem, /division by zero/)
    return fix
  }]))
  const rewritten = await programRewriteWorkflow.run(new ProgramRewriteInput(good, 'change the counter', 'counter'), host)
  assert.equal(rewritten.source, good)
  assert.equal(rewritten.rounds, 1)
  assert.deepEqual(calls, [['lookup', 'change the counter'], ['programRewrite', 0, false], ['programRepair', 0, false]])

  ;({host, calls} = fixture([broken, 'no edits', 'no edits', null]))
  const exhausted = await programRewriteWorkflow.run(new ProgramRewriteInput(good, 'change the counter', 'counter'), host)
  assert.equal(exhausted.source, '')
  assert.equal(exhausted.vbc2, '')
  assert.deepEqual(calls, [['lookup', 'change the counter'], ['programRewrite', 0, false],
    ['programRepair', 0, false], ['programRepair', 1, false], ['programRewrite', 1, true]])

  ;({host, calls} = fixture([broken, (_request, h) => { h.cancellation.cancel(); return 'no edits' }]))
  await assert.rejects(programRewriteWorkflow.run(new ProgramRewriteInput(good, 'change the counter', 'counter'), host), /cancelled/i)
  assert.deepEqual(calls, [['lookup', 'change the counter'], ['programRewrite', 0, false], ['programRepair', 0, false]])
  console.log('PASS repair and rewrite workflows: no unnecessary repair, diagnostic handoff, retry limits and cancellation')
})().catch(error => { console.error(error); process.exitCode = 1 })
