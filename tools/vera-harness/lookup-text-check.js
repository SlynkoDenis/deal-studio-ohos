// lookupText (agent/AgentHost.ets): the phone functions a writer is shown for a need. The SDK's results come first, then the
// intents', within LOOKUP_CHARS, each cut after the last result that fits whole. The
// SDK's answer leaves room for the first LOOKUP_MIN_INTENTS intents (at most half the window), so it never hides them all.
// Each result is one line (recordLine) that says all its record does without the JSON.
'use strict'
const assert = require('node:assert/strict')
const {loadVera} = require('./source-loader')
const {lookupText, recordLine, LOOKUP_CHARS, LOOKUP_MIN_INTENTS} = loadVera('agent/AgentHost')
const {foundTargets} = loadVera('codewriter/pipelines/section/SectionRules')
const {sdkCallExample, sdkCallShape, callShowsParams} = loadVera('SdkCallShape')

// The call shape: the `>` of a function type's `=>` closes nothing, so an object type after it is one parameter, not split
// at its inner comma; brackets that do not pair up leave the list to be shown beside the call.
{
  const params = 'callback: (err: Error) => void, options: {a: number, b: string}'
  const shape = sdkCallShape('K.m.f', params)
  assert.equal(shape.call, 'sdk.call("K.m.f", ["callback", "<(err: Error) => void>", "options", "<{a: number, b: string}>"], "onAnswer")')
  assert.ok(shape.complete)
  assert.ok(callShowsParams('K.m.f', params, shape.call))
  assert.equal(sdkCallShape('K.m.f', 'callback: (data: Record<string, Object>) => Record<string, Object>').call,
    'sdk.call("K.m.f", ["callback", "<(data: Record<string, Object>) => Record<string, Object>>"], "onAnswer")')
  for (const odd of ['a: Array<string, b: int', 'a: string>, b: {x: int}']) {
    assert.equal(sdkCallShape('K.m.f', odd).complete, false, odd)
  }
}

// Records as the searches give them: an SDK function with its call made from its parameters, an intent with its call.
const sdkRecord = (i, size) => ({target: 'Kit.m.f' + i, params: 'a: int', returnType: 'boolean', description: 'x'.repeat(size),
  call: sdkCallExample('Kit.m.f' + i, 'a: int')})
const intentRecord = (i, size) => ({kind: 'raw', description: 'y'.repeat(size), call: 'sdk.call("com.e/entry/A/I' + i + '", [], "yourHandlerName", "foreground")'})
const answer = (n, size, make) => JSON.stringify({results: Array.from({length: n}, (_, i) => make(i, size))})
const sdk = (n, size) => answer(n, size, sdkRecord)
const intent = (n, size) => answer(n, size, intentRecord)
const parts = text => Object.fromEntries(text.split(/\n(?=find_intent_function:\n)/).map(p => {
  const at = p.indexOf(':\n'); return [p.slice(0, at), p.slice(at + 2).split('\n')]
}))

// Both fit: both shown whole, SDK first, one line a result.
let t = lookupText(sdk(3, 50), intent(2, 50))
assert.ok(t.startsWith('find_sdk_function:\n'))
assert.deepEqual(Object.keys(parts(t)), ['find_sdk_function', 'find_intent_function'])
assert.equal(parts(t).find_sdk_function.length, 3)
assert.equal(parts(t).find_intent_function.length, 2)

// The cut falls in the intents: the SDK whole, the intents up to the last whole line, never past the limit.
t = lookupText(sdk(16, 300), intent(16, 300))
assert.ok(t.length <= LOOKUP_CHARS)
assert.equal(parts(t).find_sdk_function.length, 16)
const intents = parts(t).find_intent_function.length
assert.ok(intents >= LOOKUP_MIN_INTENTS && intents < 16)
assert.ok(t.length + 380 > LOOKUP_CHARS, 'one more line would not have fit')

// An SDK answer longer than the window: cut so that the first intents still fit, and all of a short intent answer.
t = lookupText(sdk(16, 700), intent(4, 50))
assert.ok(t.length <= LOOKUP_CHARS)
assert.ok(parts(t).find_sdk_function.length < 16)
assert.equal(parts(t).find_intent_function.length, 4)
t = lookupText(sdk(16, 700), intent(16, 500))
assert.ok(t.length <= LOOKUP_CHARS)
assert.ok(parts(t).find_sdk_function.length > 0)
assert.ok(parts(t).find_intent_function.length >= LOOKUP_MIN_INTENTS)

// The room kept for intents is at most half the window: very long intents do not push the SDK out.
t = lookupText(sdk(16, 700), intent(4, 3000))
assert.ok(t.length <= LOOKUP_CHARS)
assert.ok(parts(t).find_sdk_function.length >= Math.floor(LOOKUP_CHARS / 2 / 760) - 1)
assert.equal(parts(t).find_intent_function.length, 1)

// A short SDK answer leaves the rest of the window to the intents.
t = lookupText(sdk(1, 50), intent(16, 300))
assert.ok(parts(t).find_intent_function.length >= 16 - 1)

// An answer with nothing shown is left out rather than shown as found nothing.
const oneIntent = 'find_intent_function:\n' + recordLine(intentRecord(0, 10))
assert.equal(lookupText('{"results":[]}', intent(1, 10)), oneIntent)
assert.equal(lookupText(sdk(1, LOOKUP_CHARS), intent(1, 10)), oneIntent)
assert.equal(lookupText('{"results":[]}', '{"results":[]}'), '')

// '' (a lookup cache's miss) or text that is not records does not throw: '' is left out, an error is shown as it is.
assert.equal(lookupText(sdk(1, 10), ''), 'find_sdk_function:\n' + recordLine(sdkRecord(0, 10)))
assert.equal(lookupText('', ''), '')
assert.equal(lookupText('not json', ''), 'find_sdk_function:\nnot json')
const failed = JSON.stringify({error: 'The phone\'s functions cannot be searched right now (the search model did not load).'})
assert.equal(lookupText(failed, failed), 'find_sdk_function:\n' + failed + '\nfind_intent_function:\n' + failed)

// A line loses nothing its record says: every value is in it, except an SDK result's target (the call's first argument)
// and its "implemented" mark (find_sdk_function returns only functions that are).
const records = [
  {kind: 'celia', description: 'Lists the notification categories an app supports., parameters -- appBundleNames: string -- the apps\' bundle names (required)',
    call: 'sdk.call("com.ohos.sceneboard/phone_sceneboard/ScbIntentUIAbility/GetAppNotifyCategoryType", ["appBundleNames", "<string>"], "yourHandlerName", "background")'},
  {kind: 'catalog', description: 'starts navigation to a named place. Platform fields: dstLocationType (one of: home=家 work=公司)',
    call: 'sdk.call("com.huawei.hmos.maps.app/entry/EntryAbility/StartNavigate", ["dstLocationType", "家"], "yourHandlerName", "foreground")'},
  // An adapter's contract: its call is its own, its parameters say what the call does not.
  {target: 'CameraKit.CameraManager.setTorchMode', params: 'mode: OFF|ON|AUTO|ALWAYS_OPEN (0-3 also accepted)', returnType: 'string',
    description: 'Switches the torch.', implemented: true, call: 'sdk.call("CameraKit.CameraManager.setTorchMode", ["mode", "ON"], "onTorch")'},
  // Optional parameters the made call leaves out.
  {target: 'CalendarKit.Calendar.getEvents', params: 'calendarId?: string, start?: epoch string', returnType: 'string', description: 'Reads events.',
    call: sdkCallExample('CalendarKit.Calendar.getEvents', 'calendarId?: string, start?: epoch string')},
  // A call made from its parameters, which shows them all.
  {target: 'TelephonyKit.sms.getSmscAddr', params: 'slotId: int', returnType: 'Promise<string>', description: 'Gets the message center address.',
    call: sdkCallExample('TelephonyKit.sms.getSmscAddr', 'slotId: int')},
  {target: 'ConnectivityKit.ranging.isRangingSupported', params: '', returnType: 'boolean', description: 'Checks ranging.',
    call: sdkCallExample('ConnectivityKit.ranging.isRangingSupported', '')},
]
for (const r of records) {
  const line = recordLine(r)
  assert.ok(!line.includes('\n') && !line.startsWith('{'), 'one line, not JSON: ' + line)
  for (const [key, value] of Object.entries(r)) {
    if (key === 'implemented' || (key === 'target' && r.call.includes('"' + value + '"'))) continue
    if (key === 'params') {
      // Left out only when the call shows every parameter by name and type.
      if (!line.includes(value)) for (const p of value.split(', ').filter(Boolean)) {
        const [name, type] = p.split(': ')
        assert.ok(r.call.includes('"' + name + '", "<' + type + '>"'), key + ' of ' + r.target + ' is in its call')
      }
      continue
    }
    assert.ok(line.includes(String(value)), key + ' is in the line: ' + line)
  }
}
assert.ok(recordLine(records[2]).includes('Parameters: mode: OFF|ON|AUTO|ALWAYS_OPEN'), 'a contract\'s values stay')
assert.ok(recordLine(records[3]).includes('Parameters: calendarId?: string, start?: epoch string'), 'optional parameters stay')
assert.ok(!recordLine(records[4]).includes('Parameters:'), 'a call that shows them all needs no list')
// A line break in a text (an example in a parameter's description) is a space: a result is one line, and a section's
// request tells its needs apart by the blank line before each.
assert.equal(recordLine({kind: 'celia', call: 'sdk.call("a/b", [], "onAnswer")', description: 'Shares it, e.g. `{\n    "uid": "4"\n  }`.'}),
  '[celia] sdk.call("a/b", [], "onAnswer") -- Shares it, e.g. `{ "uid": "4" }`.')
// The targets a section may call are the same read off the lines as off the JSON.
const json = 'find_sdk_function:\n' + JSON.stringify({results: records.filter(r => r.target)}) + '\nfind_intent_function:\n' + JSON.stringify({results: records.filter(r => r.kind)})
const lines = lookupText(JSON.stringify({results: records.filter(r => r.target)}), JSON.stringify({results: records.filter(r => r.kind)}))
assert.deepEqual(foundTargets(lines).sort(), foundTargets(json).sort())
assert.equal(foundTargets(lines).length, records.length)
// A record of another shape is shown as its JSON, whole.
assert.equal(recordLine({target: 'X', d: 'y'}), JSON.stringify({target: 'X', d: 'y'}))

// host-lookup.js --check compares what the answers name: an SDK result's target, an intent result's address.
const {answerTargets} = require('./host-lookup')
const intentAnswer = names => JSON.stringify({results: names.map(n => ({kind: 'raw', description: n, call: 'sdk.call("com.example/entry/A/' + n + '", [], "onAnswer", "foreground")'}))})
assert.deepEqual(answerTargets(intentAnswer(['Open', 'Close'])), ['raw:com.example/entry/A/Open', 'raw:com.example/entry/A/Close'])
assert.notDeepEqual(answerTargets(intentAnswer(['Open', 'Close'])), answerTargets(intentAnswer(['Close', 'Send'])), 'different rankings differ')
assert.deepEqual(answerTargets(JSON.stringify({results: [{target: 'Kit.camera.setTorchMode'}]})), ['Kit.camera.setTorchMode'])
assert.deepEqual(answerTargets(''), [])
assert.deepEqual(answerTargets(JSON.stringify({error: 'unavailable'})), [])

console.log('lookup-text-check: ok')
