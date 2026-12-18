// On-device model configuration, download validation and managed prompt preparation. Native inference is
// covered by tools/qwen-template-test.cpp (Templates/parser) and the device build; the host Dealer addon is
// compiled with a local stub, so this check never asserts a generated token.
'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const rawfile = name => fs.readFileSync(path.join(__dirname, '../../entry/src/main/resources/rawfile', name), 'utf8')

const downloads = {push() {}}
globalThis.__veraModules = {
  '@kit.BasicServicesKit': {request: {downloadFile: async (_context, config) => {
    const task = {config, on_: {}, deleted: false, on(event, cb) { task.on_[event] = cb }, delete: async () => { task.deleted = true; return true }}
    downloads.push(task)
    return task
  }}},
  '@kit.CoreFileKit': {fileIo: {
    statSync: file => {
      const m = modelConfig.LOCAL_MODEL, a = m.adapters.find(x => String(file).endsWith('/' + x.file))
      return {size: a ? a.bytes : m.bytes}
    },
    mkdirSync() {}, unlinkSync() {}
  }},
  '@kit.ArkTS': {util: {generateRandomUUID: require('node:crypto').randomUUID, TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s) } }, TextDecoder: {create: () => { const d = new TextDecoder(); return {decodeToString: (bytes, o) => d.decode(bytes, o)} }}}},
}

const {loadVera} = require('./source-loader')
const {tempDealerDir, finish} = require('./dealer-addon')
const {dealer} = loadVera('DealerBridge')
dealer.init(tempDealerDir())
const {settings} = loadVera('SettingsStore')
const local = loadVera('LocalModel')
const modelConfig = loadVera('LocalModelConfig')
assert.equal(modelConfig.useLocalModelConfig(rawfile('local-model.json')), '', 'the bundled description is one the code takes')
const {localRequest, prepareLocalRequest, selectLocalAdapter} = loadVera('LocalRequest')
const lp = loadVera('LocalPrompt')
const S = loadVera('LocalSignatures')
const {OperationController} = loadVera('OperationCancellation')

settings.model = 'deepseek-flash'
settings.baseUrl = 'https://api.deepseek.com'
settings.apiKey = ''
settings.loaded = true
settings.root = ''
settings.localModel = '1'
assert.equal(settings.useLocalModel(), true)
assert.equal(settings.hasApiKey(), true, 'the on-device model needs no cloud key')
assert.equal(settings.getModel(), 'vera-v2-qwen3.5-0.8b-base')
local.initLocalModel('/data/files')
assert.equal(local.localModelPresent(), true)
assert.equal(local.localModelSize(), '570 MB')
const native = local.localModelNativeConfig()
assert.equal(native.nCtx, modelConfig.LOCAL_MODEL.nCtx)
assert.equal(native.template, 'qwen3.5')
assert.ok(native.modelPath.endsWith('/models/' + modelConfig.LOCAL_MODEL.name + '.gguf'))
assert.deepEqual(native.adapters.map(a => a.name), ['refine', 'repair'])
assert.ok(native.adapters[0].path.endsWith('-refine.gguf'))

const L = 'LANG head\nUI constructors (all return ui.View):\n  ui.Column\nClock -- time.\nLANG tail'
assert.equal(lp.localSystem(L + '\n\nNow you do not write a whole program.', 'Request: x', [L]), 'Now you do not write a whole program.')
assert.equal(lp.localSystem(L, 'The program: ...\nAdd a button', [L]), lp.EDIT_SYSTEM)
assert.equal(lp.localSystem(L, 'The program: ...\nWrite the whole program again with the change made', [L]), lp.REWRITE_SYSTEM)
assert.equal(lp.localSystem('LANG head\nUI constructors (all return ui.View):\n  card parts\nClock -- time.\nLANG tail', 'The program:', [L]),
  'UI constructors (all return ui.View):\n  card parts')
assert.equal(lp.localSystem('You turn a request into a JSON plan', 'Tip calculator', [L]), 'You turn a request into a JSON plan')
lp.noteLocalLanguage(L)
{
  const prepared = prepareLocalRequest(L + '\n\nNow you do not write a whole program.', 'Request: x')
  assert.equal(prepared.system, 'Now you do not write a whole program.')
  assert.equal(prepared.user, 'Request: x')
  assert.equal(prepared.adapter, '')
  const edit = prepareLocalRequest(lp.EDIT_SYSTEM, 'The program:\nx\n\nThe change asked for now: Rename it')
  assert.equal(edit.adapter, 'refine')
  const repair = prepareLocalRequest(lp.EDIT_SYSTEM, 'The program:\nx\n\nThe change asked for now: Rename it\n\nfailed validation:\n3:1 E2019 no\n\nRepair the failed source')
  assert.equal(repair.adapter, 'repair')
  assert.equal(selectLocalAdapter(lp.EDIT_SYSTEM, 'Add a section'), '')
}
{
  const messages = [{role: 'system', content: lp.EDIT_SYSTEM}, {role: 'user', content: 'The program:\nx\n\nThe change asked for now: add a button to edit an entry'}]
  S.setRequestIndexText('{"version":"v","names":["ui.Button"],"requests":[["let me edit an entry",[0]]]}')
  assert.equal(modelConfig.LOCAL_MODEL.requestsV2, true)
  assert.equal(modelConfig.LOCAL_MODEL.requestIndex, JSON.parse(rawfile('local-requests.json')).version)
  const v1 = JSON.parse(rawfile('local-model.json'))
  delete v1.requestsV2; delete v1.requestIndex
  assert.equal(modelConfig.parseLocalModelConfig(JSON.stringify(v1)).requestsV2, false)
  assert.equal(localRequest(messages, false)[1].content, messages[1].content)
  assert.ok(localRequest(messages, true)[1].content.includes('ui.Button('))
  S.setRequestIndex(null)
}

// A download that ends in no 'complete' and no 'fail' is given up and can be asked for again.
async function downloadChecks() {
  const tasks = []
  const fsStub = globalThis.__veraModules['@kit.CoreFileKit'].fileIo
  const statSync = fsStub.statSync
  fsStub.statSync = () => { throw Error('absent') }
  local.setDownloadStallMs(30)
  tasks.length = 0
  // capture tasks via a local queue on downloads.push? The stub pushes using the module's own downloads array,
  // so observe the task list through config side effects by replacing push.
  const originalPush = downloads.push.bind(downloads)
  let captured = []
  downloads.push = t => { captured.push(t); originalPush(t) }
  assert.equal(await local.downloadLocalModel({}, () => {}), false, 'nothing came')
  assert.equal(captured[0].config.enableMetered, false)
  assert.ok(captured[0].deleted, 'the task is not left running')
  const removed = local.downloadLocalModel({}, () => {})
  await new Promise(r => setTimeout(r, 5))
  captured[1].on_.remove()
  assert.equal(await removed, false)
  assert.ok(/was removed/.test(local.localModelStatus()))
  const paused = local.downloadLocalModel({}, () => {})
  await new Promise(r => setTimeout(r, 5))
  captured[2].on_.pause()
  assert.equal(await paused, false)
  assert.ok(/paused/.test(local.localModelStatus()))
  local.setDownloadStallMs(local.DOWNLOAD_STALL_MS)
  downloads.push = originalPush
  fsStub.statSync = statSync
}

async function configChecks() {
  const good = rawfile('local-model.json')
  const m = modelConfig.parseLocalModelConfig(good)
  assert.deepEqual([m.name, m.template, m.nCtx, m.rewrites, m.adapters.length], ['vera-v2-qwen3.5-0.8b-base', 'qwen3.5', 16384, false, 2])
  const bad = (change, why) => { const o = JSON.parse(good); change(o); assert.throws(() => modelConfig.parseLocalModelConfig(JSON.stringify(o)), why) }
  bad(o => { o.template = 'llama3' }, /template "llama3" is not one of qwen2.5, qwen3.5/)
  bad(o => { o.files.style = o.files.refine }, /files has "style": the adapters are refine, repair/)
  bad(o => { delete o.files.base }, /files.base is missing/)
  bad(o => { o.files.base.url = 'http://example.com/m.gguf' }, /files.base.url must be https/)
  bad(o => { o.files.refine.sha256 = 'AB' }, /files.refine.sha256 must be 64 lowercase hex digits/)
  bad(o => { o.files.repair.bytes = 0 }, /files.repair.bytes must be a positive whole number/)
  bad(o => { o.nctx = 8192 }, /unknown field "nctx"/)
  bad(o => { delete o.nCtx }, /nCtx must be a positive whole number/)
  bad(o => { o.name = '../model' }, /name may hold only/)
  bad(o => { delete o.requestIndex }, /requestIndex must be a non-empty string/)
  bad(o => { o.requestsV2 = false }, /requestIndex is for a model with requestsV2/)
  bad(o => { o.rewrites = 'yes' }, /rewrites must be true or false/)
  assert.throws(() => modelConfig.parseLocalModelConfig('{'), /not JSON/)
  const adapterless = JSON.parse(good)
  delete adapterless.files.refine; delete adapterless.files.repair
  assert.deepEqual(modelConfig.parseLocalModelConfig(JSON.stringify(adapterless)).adapters, [])
  assert.match(modelConfig.useLocalModelConfig('{"name": "x"}'), /^local-model.json: /)
  assert.equal(modelConfig.LOCAL_MODEL.name, '')
  assert.equal(local.localModelPresent(), false)
  let said = ''
  assert.equal(await local.downloadLocalModel({}, s => { said = s }), false)
  assert.match(said, /^No on-device model: local-model.json: /)
  assert.equal(modelConfig.useLocalModelConfig(good), '')
  assert.equal(modelConfig.localModelConfigError(), '')
  assert.equal(settings.getModel(), 'vera-v2-qwen3.5-0.8b-base')
}

;(async () => {
  await downloadChecks()
  await configChecks()
  settings.localModel = ''
  await local.releaseLocalModel()
  settings.localModel = '1'
  const cancellation = new OperationController()
  await assert.rejects(local.localChat({messages: [{role: 'user', content: 'x'}]}, () => {}, cancellation), /no llama\.cpp|on-device|no on-device/i)
  console.log('local-model: configuration, request preparation, downloads and release pass')
})().catch(error => { console.error(error); process.exitCode = 1 }).finally(finish)
