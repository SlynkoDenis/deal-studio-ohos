'use strict'
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const {AsyncLocalStorage} = require('node:async_hooks')
const active = new Map()

function loadAddon() {
  const file = process.env.VERA_DEALER_ADDON
  if (!file || path.extname(file) !== '.node') {
    throw Error('Set VERA_DEALER_ADDON to a native .node file built with tools/dealer-host/build.sh')
  }
  return require(path.resolve(file))
}

// N-API dispatches HTTP on a shared queue, outside the requesting Node async context.
const methods = {
  dealerInit: (dir, send) => loadAddon().dealerInit(dir, (exchange, call, request) => {
    const resume = active.get(call)
    if (resume) resume(send, exchange, call, request)
    else send(exchange, call, request)
  })
}
for (const name of ['dealerAsk', 'dealerDecide', 'dealerSessionStep']) {
  methods[name] = async (call, ...args) => {
    const addon = loadAddon()
    active.set(call, AsyncLocalStorage.snapshot())
    try { return await addon[name](call, ...args) } finally { active.delete(call) }
  }
}

// Importing the bridge should not require a native build unless the check calls it.
const dealerModule = new Proxy(methods, {get: (target, name) => Object.hasOwn(target, name) ? target[name] : loadAddon()[name]})

function tempDealerDir() {
  loadAddon()
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vera-dealer-'))
  process.on('exit', () => fs.rmSync(dir, {recursive: true, force: true}))
  fs.mkdirSync(path.join(dir, 'vera'))
  return dir
}

// Dealer's native callback keeps Node alive after a check; flush any report before exiting.
function finish() { process.stdout.write('', () => process.exit(process.exitCode ?? 0)) }

module.exports = {loadAddon, dealerModule, tempDealerDir, finish}
