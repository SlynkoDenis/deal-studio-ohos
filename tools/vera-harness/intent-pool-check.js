// The pool find_intent_function searches (VeraIntentIndex.allEntries): the hand-checked catalogue, celia's entries the
// phone has and the rest of the registry, ranked together by similarity. celia's or the registry's copy of an intent is
// left out only when a catalogue row is the same call: no fixed parameters and no defaults, every key the live entry
// declares, the live target, a declared mode. A row for one case of an intent (itemName "bluetooth", fixed or by default),
// one that leaves out a declared key, or one at an address an update has moved is offered beside the live entry. A
// row's fixed parameters and defaults (through its valueMap) are written into its call, escaped, target and mode
// included; an intent known to answer "ok" and ignore what it was sent (tier 'ignored') and an app that does nothing it
// is asked (unreachableTarget) are never offered, from any tier. A key a row declares 'int' is sent as a number.
'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const executed = []
globalThis.__veraModules = Object.assign(globalThis.__veraModules || {}, {'@kit.AbilityKit': {
  insightIntentDriver: {execute: async param => { executed.push(param); return {code: 0, result: null} }},
  insightIntent: {ExecuteMode: {UI_ABILITY_FOREGROUND: 0, UI_ABILITY_BACKGROUND: 1}}
}})
const reg = loadVera('VeraIntentRegistry')
const celia = loadVera('VeraCeliaIntentIndex')
const catalog = loadVera('VeraIntentCatalog')

function entry(bundle, intentName, modes, moduleName = 'entry', ability = 'EntryAbility', params = []) {
  const e = new reg.RegistryEntry()
  Object.assign(e, {target: bundle + '/' + moduleName + '/' + ability + '/' + intentName, bundle, intentName, modes, params})
  return e
}
const SETTINGS = ['phone_settings', 'DefaultIntentBackgroundUiAbility']
reg.registryEntries = () => [
  // Both declare their keys: a row that names only some of them does not stand in for the live entry.
  entry('com.huawei.hmos.notepad', 'CreateNote', 'foreground', 'entry', 'EntryAbility', ['title', 'content']),
  entry('com.huawei.hmos.notepad', 'EditNote', 'foreground', 'entry', 'EntryAbility', ['content']),
  entry('com.huawei.hmos.maps.app', 'StartNavigate', 'foreground'),
  entry('com.huawei.hmos.maps.app', 'ViewSearchPageLocal', 'foreground'),
  entry('com.huawei.hmos.clock', 'CreateTimer', 'background'),
  entry('com.huawei.hmos.settings', 'SetSettingSwitch', 'background', ...SETTINGS),
  entry('com.huawei.hmos.settings', 'GetSettingSeekBar', 'background', ...SETTINGS),
  // A firmware update moved PlayMusicList to another ability: the row's MainAbility is stale.
  entry('com.huawei.hmsapp.music', 'PlayMusicList', 'foreground background', 'phone', 'NewMainAbility'),
  // Same address, but the row's foreground is no longer declared.
  entry('com.huawei.hmsapp.music', 'JumpFunctionPage', 'background', 'phone', 'MainAbility'),
  // Same address and mode as searchInMusic: the row is the same call.
  entry('com.huawei.hmsapp.music', 'ViewSearchPageLocal', 'foreground', 'phone', 'MainAbility')
]
function celiaEntry(bundle, intentName, name, description) {
  const c = new celia.CeliaIntentEntry()
  Object.assign(c, {bundle, intentName, name, description})
  return c
}
const navigate = celiaEntry('com.huawei.hmos.maps.app', 'StartNavigate', 'navigate', 'starts navigation')
const search = celiaEntry('com.huawei.hmos.maps.app', 'ViewSearchPageLocal', 'map_search', 'searches the map')
const seekBar = celiaEntry('com.huawei.hmos.settings', 'GetSettingSeekBar', 'get_volume', 'reads a slider setting')
const settingSwitch = celiaEntry('com.huawei.hmos.settings', 'SetSettingSwitch', 'set_switch',
  'turns a setting on or off: battery saving, colour inversion, auto-brightness')
celia.celiaIntentIndexEntries = () => [navigate, search, seekBar, settingSwitch]
// A row from the phone's own file (VeraCatalogFile), with the constant that makes it specific.
catalog.INTENT_CATALOG.push(new catalog.IntentSpec('setBluetooth', 'com.huawei.hmos.settings', ...SETTINGS,
  'SetSettingSwitch',
  [new catalog.IntentParam('on', 'string', 'switchFlag', ['0', '1'])], 'turns Bluetooth on or off', 'probed',
  'background', 'intent', new Map([['itemName', 'bluetooth']])))
// A file row whose field has a default the target needs, a fixed key a param also names, and text that needs escaping.
catalog.INTENT_CATALOG.push(new catalog.IntentSpec('readVolume', 'com.huawei.hmos.settings', ...SETTINGS,
  'GetSettingSeekBar',
  [new catalog.IntentParam('item', 'string', 'itemName', [], new Map(), 'media_volume'),
   new catalog.IntentParam('flag', 'string', 'switchFlag', ['0', '1'])],
  'reads the media volume', 'probed', 'background', 'intent', new Map([['switchFlag', '1'], ['note', 'say "hi"\\n']])))
// The same slider with no fixed key, only a default: still one case of it, so it hides nothing.
catalog.INTENT_CATALOG.push(new catalog.IntentSpec('mediaVolume', 'com.huawei.hmos.settings', ...SETTINGS,
  'GetSettingSeekBar', [new catalog.IntentParam('item', 'string', 'itemName', [], new Map(), 'media_volume')],
  'reads the media volume', 'probed', 'background', 'intent', new Map()))
// A row that names one of CreateNote's two declared keys, and one that names EditNote's only key by a dotted path.
catalog.INTENT_CATALOG.push(new catalog.IntentSpec('noteTitle', 'com.huawei.hmos.notepad', 'entry', 'EntryAbility',
  'CreateNote', [new catalog.IntentParam('title', 'string', 'title', [])], 'creates a note with a title', 'probed',
  'foreground', 'intent', new Map()))
catalog.INTENT_CATALOG.push(new catalog.IntentSpec('noteEdit', 'com.huawei.hmos.notepad', 'entry', 'EntryAbility',
  'EditNote', [new catalog.IntentParam('text', 'string', 'content.text', [])], 'changes the text of a note', 'probed',
  'foreground', 'intent', new Map()))
// A default that is a program-level word: the call and the description carry the platform's own literal.
catalog.INTENT_CATALOG.push(new catalog.IntentSpec('goHome', 'com.huawei.hmos.maps.app', 'entry', 'EntryAbility',
  'StartNavigate', [new catalog.IntentParam('destination', 'string', 'dstLocationType', ['home', 'work'],
    new Map([['home', '家'], ['work', '公司']]), 'home')],
  'starts navigation home', 'probed', 'foreground', 'intent', new Map()))
// A target from the file with a quote in it, and an 'int' field.
catalog.INTENT_CATALOG.push(new catalog.IntentSpec('setBrightness', 'com.example.odd', 'm', 'Odd"Ability', 'SetLevel',
  [new catalog.IntentParam('level', 'int', 'value', []), new catalog.IntentParam('label', 'string', 'label', [])],
  'sets the screen brightness', 'probed', 'background', 'intent', new Map()))

assert.equal(catalog.ignoredIntent('com.huawei.hmos.maps.app', 'ViewSearchPageLocal'), true)
assert.equal(catalog.ignoredIntent('com.huawei.hmsapp.music', 'ViewSearchPageLocal'), false)
assert.equal(catalog.unreachableTarget('com.huawei.hmos.clock/entry/EntryAbility/CreateTimer'), true)
assert.equal(catalog.unreachableTarget('com.huawei.hmos.notepad'), false)

const index = loadVera('VeraIntentIndex')
const pool = index.allEntries()
const kinds = pool.map(e => e.kind + ' ' + e.name)
assert.deepEqual(kinds, [
  'catalog playMusicList', 'catalog startNavigate', 'catalog navigateTo', 'catalog openMusicPage',
  'catalog openCalendar', 'catalog searchInMusic', 'catalog setBluetooth', 'catalog readVolume', 'catalog mediaVolume',
  'catalog noteTitle', 'catalog noteEdit', 'catalog goHome',
  'catalog setBrightness',
  'celia com.huawei.hmos.settings/phone_settings/DefaultIntentBackgroundUiAbility/GetSettingSeekBar',
  'celia com.huawei.hmos.settings/phone_settings/DefaultIntentBackgroundUiAbility/SetSettingSwitch',
  'raw com.huawei.hmos.notepad/entry/EntryAbility/CreateNote',
  'raw com.huawei.hmsapp.music/phone/NewMainAbility/PlayMusicList',
  'raw com.huawei.hmsapp.music/phone/MainAbility/JumpFunctionPage'
], kinds.join('\n'))
// StartNavigate and the music search are the same calls as fixed-less rows at the live address, so celia's and the
// registry's copies are left out; the embedding search scores celia's corpus itself, and the same rule drops them there.
assert.equal(index.celiaEntryIfInstalled(navigate), null)
// A Bluetooth row does not hide the general switch, nor a media-volume row the general slider, fixed or defaulted.
assert.notEqual(index.celiaEntryIfInstalled(settingSwitch), null)
assert.notEqual(index.celiaEntryIfInstalled(seekBar), null)
const byName = name => pool.find(e => e.name === name)
// The probed destination keys, which celia's own schema spells dstLoaction.
assert.match(byName('navigateTo').description, /dstLocation\.locationName \(string\), dstLocation\.latitude/)
assert.equal(byName('openCalendar').callHint, 'sdk.call("com.huawei.hmos.calendar/phone/MainAbility", [], "yourHandlerName")')
assert.equal(byName('startNavigate').callHint, 'sdk.call("com.huawei.hmos.maps.app/entry/EntryAbility/StartNavigate", ' +
  '["dstLocationType", "家", "trafficType", "Drive"], "yourHandlerName", "foreground")')
assert.equal(byName('setBluetooth').callHint, 'sdk.call("com.huawei.hmos.settings/phone_settings/' +
  'DefaultIntentBackgroundUiAbility/SetSettingSwitch", ["itemName", "bluetooth", "switchFlag", "0"], "yourHandlerName", "background")')

assert.equal(byName('readVolume').callHint, 'sdk.call("com.huawei.hmos.settings/phone_settings/' +
  'DefaultIntentBackgroundUiAbility/GetSettingSeekBar", ["switchFlag", "1", "note", "say \\"hi\\"\\\\n", "itemName", "media_volume"], ' +
  '"yourHandlerName", "background")')
assert.match(byName('readVolume').description, /itemName \(string, default media_volume\)\. Always sent: switchFlag=1, note=/)
assert.doesNotMatch(byName('readVolume').description, /switchFlag \(one of/)
assert.equal(byName('goHome').callHint, 'sdk.call("com.huawei.hmos.maps.app/entry/EntryAbility/StartNavigate", ' +
  '["dstLocationType", "家"], "yourHandlerName", "foreground")')
assert.match(byName('goHome').description, /one of: home=家 work=公司, default 家\)/)
assert.equal(byName('setBrightness').callHint, 'sdk.call("com.example.odd/m/Odd\\"Ability/SetLevel", [], "yourHandlerName", ' +
  '"background")')
assert.equal(index.intentCallHint('a/b/C"/D', [Object.assign(new reg.CallParam(), {name: 'x"y', kind: 'string'})], 'background'),
  'sdk.call("a/b/C\\"/D", ["x\\"y", "<string>"], "yourHandlerName", "background")')
assert.equal(index.veraString('a"b\\c\nd'), '"a\\"b\\\\c\\nd"')

// What a call may still reach (poolTargetsIfBuilt, the targets a changed section is allowed to keep): the pool, less a
// catalogue row whose intent this registry does not name. The rows are hand-probed constants, so being in the pool is no
// evidence the app is still installed; the celia and raw tiers are built from the registry and need no check. A 'launch'
// row names no intent and has nothing in the registry to be found by, so it stays.
{
  const targets = index.poolTargetsIfBuilt()
  assert.ok(targets.has('com.huawei.hmsapp.music/phone/MainAbility/ViewSearchPageLocal'))
  assert.ok(targets.has('com.huawei.hmos.settings/phone_settings/DefaultIntentBackgroundUiAbility/SetSettingSwitch'))
  assert.ok(targets.has('com.huawei.hmos.calendar/phone/MainAbility'), 'a launch row stays')
  assert.ok(!targets.has('com.example.odd/m/Odd"Ability/SetLevel'), 'a row whose intent the registry does not name goes')
}

// 'int' as a number at the row's own target only; text that is not a whole number, and any other target, as written.
const intents = loadVera('VeraIntents')
const run = async (target, pairs) => {
  executed.length = 0
  assert.equal(await intents.runRawIntent(target, new Map(pairs), 'background'), 'ok')
  return executed[0].insightIntentParam
}
;(async () => {
  assert.deepEqual(await run('com.example.odd/m/Odd"Ability/SetLevel', [['value', '32'], ['label', '7']]), {value: 32, label: '7'})
  assert.deepEqual(await run('com.example.odd/m/Odd"Ability/SetLevel', [['value', 'high']]), {value: 'high'})
  assert.deepEqual(await run('com.example.other/m/A/SetLevel', [['value', '32']]), {value: '32'})
  console.log('intent-pool-check: ok')
})().catch(e => { console.error(e); process.exit(1) })
