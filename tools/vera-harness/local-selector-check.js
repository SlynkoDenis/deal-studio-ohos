// App-boundary tests: generation and structural edits, no keys, no real model/network.
'use strict'
const assert = require('node:assert/strict')
const {loadVera, loadSource, sourceRoot} = require('./source-loader')
const {client} = require('./http-fixture')
const {tempDealerDir, finish} = require('./dealer-addon')
loadVera('DealerBridge').dealer.init(tempDealerDir())
const trust = loadSource(require('node:path').join(sourceRoot,'components/LaunchTrust.ets'))
assert.ok(trust.DEV_PARAMETER_NAMES.includes('localJev'))
assert.ok(trust.startedByApp({parameters:{localJev:'1','ohos.aafwk.param.callerBundleName':'untrusted.app'}}))
assert.equal(trust.startedByApp({parameters:{localJev:'1','ohos.aafwk.param.callerNativeName':'aa'}}),false)
const {settings} = loadVera('SettingsStore')
const {localJev} = loadVera('LocalJev')
const dealer = loadVera('DealerBridge').dealer
const {OperationController} = loadVera('OperationCancellation')
const C = loadVera('VeraComposition')
const {askJev} = loadVera('VeraCompose')
const {askSelector} = loadVera('VeraSelector')
const {installLocalSelector} = require('../local-jev/host-selector')
const seen = []
let queries = 0, network = 0, fail = false, release
const stream = {
  async warm() {}, close() {},
  async query(body) {
    queries++
    if (fail) throw Error('worker failed')
    if (release) await release.promise
    const request = JSON.parse(body)
    const answers = {}
    for (const [id,q] of Object.entries(request.questions)) {
      const choice = id === 'edit.op' ? C.OP_REMOVE : id === 'edit.target' ? 'note' :
        id === 'edit.kind' ? 'none' : Object.keys(q.criteria || {}).sort()[0]
      answers[id] = q.type === 'noul' ? {noul:0.03} : {choice,probabilities:{[choice]:1}}
    }
    return {response:{answers,local:{status:'diagnostic',diagnostic:true,productionAllowed:false,calibrated:false}},
      source:{id:'fixture'},timings:{},requestId:'fixture'}
  },
}
// Fake native load to test routing without any weights. Real worker integration is separate.

let localReady = false
let allowPrepare = true
localJev.prepare = async () => { if (allowPrepare) localReady = true }
localJev.isReady = () => localReady
localJev.statusNote = () => localReady ? 'experimental / uncalibrated' : 'archive_not_linked'
localJev.identity = () => JSON.stringify({ready:localReady,abi:1,productionAllowed:false})
dealer.decideLocalJev = async (body, cancellation) => {
  if (!localReady) return JSON.stringify({answers:{},local:{status:'uncertain',reason:'archive_not_linked',productionAllowed:false}})
  try {
    const result = await stream.query(body)
    seen.push({body, request: JSON.parse(body), response: result.response})
    return JSON.stringify(result.response)
  } catch (_e) {
    return JSON.stringify({answers:{},local:{status:'uncertain',reason:'local_inference_failed',productionAllowed:false}})
  }
}
const adapter = installLocalSelector({loadVera,stream,onEvent:e=>seen.push(e)})
globalThis.__veraLocalJev.status = async () => JSON.stringify({ready:true,abi:1,productionAllowed:false})
globalThis.__veraHttp = () => client(async () => {
  network++
  return {responseCode:200,result:JSON.stringify({model:'jev-latest',answers:{part:{type:'choice',choice:'b',confidence:1,probabilities:{a:0,b:1}}},usage:{input_tokens:1,output_tokens:1}})}
})
settings.setSelectorKey('')
settings.setJevProxy('1') // Even a configured proxy cannot steal local requests.
const body = JSON.stringify({model:'jev-latest',state:'A checklist',questions:{part:{type:'choice',instructions:'Choose',criteria:{a:'checklist',b:'timer'}}}})
;(async () => {
  assert.equal(settings.hasSelector(), false, 'not ready yet, despite proxy')
  await adapter.prepare()
  assert.equal(settings.hasSelector(), true)
  assert.equal(JSON.parse(await askJev(body,'' )).answers.part.choice,'a')
  assert.equal(network,0)
  const composition = new C.Composition()
  composition.blocks.push(new C.Block('checklist',new Map(),new Map()))
  composition.blocks.push(new C.Block('note',new Map(),new Map()))
  const edit = await C.selectEdit('Remove the note',composition,'')
  assert.equal(edit.op,C.OP_REMOVE)
  assert.equal(edit.target,'note')
  assert.equal(seen.length,2)
  assert.ok(seen[1].request.questions['edit.op'])
  assert.equal(network,0)

  fail=true
  const uncertain = JSON.parse(await askSelector(body,'even-with-cloud-key'))
  assert.deepEqual(uncertain.answers,{})
  assert.equal(uncertain.local.status,'uncertain')
  const declined = await C.selectEdit('Remove the note',composition,'')
  assert.equal(declined.op,C.OP_NONE)
  assert.equal(network,0,'failure must not use proxy or TypeSafe')
  fail=false

  const before = queries, controller = new OperationController()
  controller.cancel()
  await assert.rejects(askSelector(body,'',controller),{name:'OperationCancelledError'})
  assert.equal(queries,before)
  let resolve
  release={promise:new Promise(r=>{resolve=r})}
  const pendingController=new OperationController()
  const pending=askSelector(body,'',pendingController)
  await new Promise(r=>setImmediate(r))
  pendingController.cancel();resolve()
  await assert.rejects(pending,{name:'OperationCancelledError'})
  release=null

  settings.setLocalSelector(false)
  settings.setJevProxy('')
  assert.equal(await askSelector(body,''),'')
  assert.equal(JSON.parse(await askSelector(body,'cloud-key')).answers.part.choice,'b')
  assert.equal(network,1,'TypeSafe default preserved')
  adapter.close()
  // Unavailable local model: no inference or fallback.
  settings.setLocalSelector(true)
  allowPrepare = false
  localReady = false
  const unavailable = JSON.parse(await askSelector(body, 'even-with-cloud-key'))
  settings.setLocalSelector(false)
  assert.equal(unavailable.local.reason, 'archive_not_linked')
  assert.equal(network, 1, 'unavailable local model must not fall back')
  console.log('local-selector-check ok: generation, structural edit, readiness, uncertainty, cancellation, cloud defaults')
})().catch(error=>{adapter.close();console.error(error);process.exitCode=1}).finally(finish)
