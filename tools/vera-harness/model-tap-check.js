'use strict'
const assert = require('node:assert/strict')
const tap = require('./model-tap')
const {said} = require('./http-fixture')
const {loadVera} = require('./source-loader')
const {tempDealerDir, finish} = require('./dealer-addon')
const {dealer, DealerStep, DealerWatch} = loadVera('DealerBridge')
const {settings} = loadVera('SettingsStore')
const {OperationController} = loadVera('OperationCancellation')
dealer.init(tempDealerDir())
Object.assign(settings, {getApiKey: () => 'fixture', getCloudModel: () => 'fixture', getBaseUrl: () => 'https://fixture.invalid'})

tap.install()
let requestStarted
const started = new Promise(resolve => { requestStarted = resolve })
globalThis.fetch = async (url, options) => {
  assert.equal(url, 'https://fixture.invalid/chat/completions')
  const prompt = JSON.parse(options.body).messages.at(-1).content
  if (prompt === 'cancel') {
    requestStarted(options.signal)
    return new Promise((_, reject) => options.signal.addEventListener('abort', () => reject(options.signal.reason), {once: true}))
  }
  return new Response(said('Réponse to ' + prompt), {headers: {'content-type': 'text/event-stream'}})
}

;(async () => {
  await Promise.all(['one', 'two'].map(async task => {
    const log = {task, asks: [], seq: 0}
    const reply = await tap.run(log, () => dealer.ask('check', '', task, new DealerStep(), new DealerWatch()))
    assert.equal(reply.text, 'Réponse to ' + task)
    assert.equal(log.asks.length, 1)
    const [ask] = log.asks
    assert.equal(ask.task, task)
    assert.equal(ask.request.messages.at(-1).content, task)
    assert.equal(ask.reply.content, reply.text)
    assert.equal(ask.reply.finish, 'stop')
  }))
  const owner = new OperationController()
  const cancelled = assert.rejects(dealer.ask('check', '', 'cancel', new DealerStep(), new DealerWatch(), owner), {name: 'OperationCancelledError'})
  const signal = await started
  owner.cancel()
  assert.equal(signal.aborted, true)
  await cancelled
  console.log('model-tap: overlapping native requests retain their own logs; stop aborts fetch')
})().catch(error => { console.error(error); process.exitCode = 1 }).finally(finish)
