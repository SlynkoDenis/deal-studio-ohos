// The signatures the on-device model is shown for a request (LocalSignatures.ets): what a block holds, where it goes, what it
// leaves out, and that every line is what the compiler accepts. No device.
//
//   node tools/vera-harness/local-signatures-check.js
'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const {loadVera} = require('./source-loader')
const S = loadVera('LocalSignatures')
const P = loadVera('LocalPrompt')
const {CATALOG} = loadVera('VeraUiCatalog')
const {compileVeraSource} = loadVera('VeraCompiler')
let checks = 0
const check = (what, body) => { body(); checks++ }

const lines = S.signatureLines()
check('every component has a line', () => { for (const c of CATALOG) assert.ok(lines.has('ui.' + c.name), c.name) })
check('a std function\'s arguments are named when their number agrees with the compiler\'s table', () => {
  assert.equal(lines.get('math.randomBelow'), 'math.randomBelow(seed: number, n: number): number')
  for (const [name, line] of lines) {
    const inside = line.slice(line.indexOf('(') + 1, line.indexOf(')'))
    if (/^(math|strings|time)\./.test(name) && inside) assert.ok(inside.split(', ').every(a => a.includes(':')), line)
  }
})
check('a call with as many arguments as a std line shows compiles, with one fewer it does not', () => {
  const value = {number: '1', string: '"a"', boolean: 'true'}
  for (const [name, line] of lines) {
    if (!/^(math|strings|time)\./.test(name)) continue
    const types = [...line.slice(line.indexOf('(') + 1, line.lastIndexOf('):')).matchAll(/: (\w+)/g)].map(m => m[1])
    const program = n => '@jsonable\nclass AppState { n: number; }\nfunction init(): AppState { return {n: 0}; }\nfunction view(state: AppState): ui.View {\n  ' +
      name + '(' + types.slice(0, n).map(t => value[t]).join(', ') + ');\n  return ui.AppTheme("clean", "", [ui.Text("body", "x")]);\n}\n'
    compileVeraSource(program(types.length))
    if (types.length) assert.throws(() => compileVeraSource(program(types.length - 1)), undefined, name)
  }
})

const index = S.readRequestIndex(JSON.stringify({version: 'v', names: ['ui.Button', 'ui.TextField', 'math.floor', 'ui.Text', 'ui.Nothing'],
  requests: [['let me edit an entry', [1, 0], 'a'], ['show the total', [3, 2], 'b'], ['add a button to edit entries', [0], 'a'], ['show totals per day', [3], 'c']]}))
check('names come from the requests most like it, those already shown left out', () => {
  assert.deepEqual(S.namesFor(index, 'edit an entry', new Set()).slice(0, 2).sort(), ['ui.Button', 'ui.TextField'])
  assert.deepEqual(S.namesFor(index, 'edit an entry', new Set(['ui.Button'])), ['ui.TextField'])
})
check('a family\'s own requests do not vote for its examples', () => {
  assert.deepEqual(S.namesFor(index, 'edit an entry', new Set(), 'a'), [])
})
check('no word in common: nothing', () => assert.deepEqual(S.namesFor(index, 'zzz', new Set()), []))

const edit = 'The program:\nimport * as ui from "std/ui"\nfunction view(state: AppState): ui.View { return ui.Text("body", "x"); }\n\nIt was made for: a log\n\n' +
  'The change asked for now: Let me edit an entry\n\nMake the change asked for, and nothing else'
check('a program edit: the block before the change, without what the program calls', () => {
  const made = S.signaturesFor(index, P.EDIT_SYSTEM, edit)
  assert.deepEqual(made.shown, ['ui.Button', 'ui.TextField'])
  assert.ok(made.user.includes('x"); }\n\nIt was made for: a log\n\n' + S.BLOCK_HEAD + '\n  ui.Button('))
  assert.ok(made.user.indexOf(S.BLOCK_HEAD) < made.user.indexOf('The change asked for now'))
  assert.equal(made.user.split(S.BLOCK_HEAD).length, 2)
})
const section = 'Request: a log\n\nThe section must do:\n- let me edit an entry\n\nThe program so far, which the section joins (do not repeat it):\nfunction x(): void {}'
check('a section: the block before the program, the same in its repair, with the failure\'s names after it', () => {
  const system = 'Now you do not write a whole program. You add ONE section to a VERA-L program'
  const first = S.signaturesFor(index, system, section)
  const again = S.signaturesFor(index, system, section + '\n\nYour section:\n<view>\nui.Button(1)\n</view>\n\nIt failed:\n1:1 E2036 expected 5 arguments\n    line 1: ui.Divider(1)\n\nMend your section by edits')
  assert.deepEqual(first.shown, again.shown)
  const head = first.user.slice(0, first.user.indexOf('The program so far'))
  assert.ok(again.user.startsWith(head))
  assert.deepEqual(again.named, ['ui.Divider'])
  assert.ok(again.user.endsWith(S.signatureLines().get('ui.Divider')))
})
check('a program repair: before its request, the failure\'s names shown even when the program calls them', () => {
  const user = 'The program:\nui.Text(1)\n\nRequest: a log\n\nThe change: edit an entry\n\nThe program above is your previous attempt and it failed validation:\n' +
    '1:1 E2036 expected 2 arguments, found 1\n    1 | ui.Text(1)\n          ^\n\nRepair the failed source'
  const made = S.signaturesFor(index, P.EDIT_SYSTEM, user)
  assert.deepEqual(made.named, ['ui.Text'])
  assert.ok(made.user.indexOf(S.BLOCK_HEAD) < made.user.indexOf('\n\nRequest: a log'))
})
check('what carries no block: a chat, a widget, the plan', () => {
  for (const system of ['You are the assistant in a phone chat.', 'UI constructors (all return ui.View):', 'You turn a request for a small phone app into a JSON plan'])
    assert.equal(S.signaturesFor(index, system, edit), null)
})
check('withSignatures leaves what it is given alone without an index', () => {
  S.setRequestIndex(null)
  const messages = [{role: 'system', content: P.EDIT_SYSTEM}, {role: 'user', content: edit}]
  assert.equal(S.withSignatures(messages), messages)
  S.setRequestIndex(index)
  assert.notEqual(S.withSignatures(messages)[1].content, edit)
  assert.equal(messages[1].content, edit)
})
check('the phone\'s index: only names that have a signature, no family in it', () => {
  const file = path.join(__dirname, '../../entry/src/main/resources/rawfile/local-requests.json')
  const raw = JSON.parse(fs.readFileSync(file, 'utf8'))
  assert.ok(raw.requests.every(r => r.length === 2))
  const unknown = raw.names.filter(n => !lines.has(n))
  assert.deepEqual(unknown, [])
  const real = S.readRequestIndex(fs.readFileSync(file, 'utf8'))
  const started = Date.now()
  for (let i = 0; i < 20; i++) S.namesFor(real, 'let me edit an existing entry instead of only removing it', new Set())
  console.log('   one lookup ' + ((Date.now() - started) / 20).toFixed(1) + ' ms, ' + raw.requests.length + ' requests')
})
check('the index is read the first time it is asked, and a broken one leaves requests as they were', () => {
  const messages = [{role: 'system', content: P.EDIT_SYSTEM}, {role: 'user', content: edit}]
  S.setRequestIndexText('{"version":"v","names":["ui.Button"],"requests":[["let me edit an entry",[0]]]}')
  assert.ok(S.withSignatures(messages)[1].content.includes('ui.Button('))
  const warn = console.warn
  console.warn = () => {}
  S.setRequestIndexText('not json')
  assert.equal(S.withSignatures(messages), messages)
  console.warn = warn
})
async function checkBundledResources() {
  const raw = path.join(__dirname, '../../entry/src/main/resources/rawfile')
  const {useLocalModelConfig} = loadVera('LocalModelConfig')
  const {loadGenerationResources} = loadVera('agent/AppGenerationResources')
  assert.equal(useLocalModelConfig(await fs.promises.readFile(path.join(raw, 'local-model.json'), 'utf8')), '')
  const files = []
  const context = {resourceManager: {getRawFileContent(name) {
    files.push(name)
    return fs.promises.readFile(path.join(raw, name))
  }}}
  const messages = [{role: 'system', content: P.EDIT_SYSTEM}, {role: 'user', content: edit}]
  assert.equal(S.withSignatures(messages), messages)
  const first = loadGenerationResources(context)
  assert.equal(first, loadGenerationResources(context), 'Concurrent pages share the pending load')
  assert.equal(await first, await loadGenerationResources(context), 'Loaded assets are reused')
  assert.deepEqual(files, ['vera-skill.txt', 'local-requests.json'])
  assert.ok(S.withSignatures(messages)[1].content.includes(S.BLOCK_HEAD), 'The first page can use trained signatures')
  checks++
}
checkBundledResources().then(() => console.log('local-signatures-check: ' + checks + ' ok')).catch(error => {
  console.error(error)
  process.exitCode = 1
})
