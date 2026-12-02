// Actual form service and stores, with only filesystem/platform boundaries mocked.
const assert = require('node:assert/strict')
const fs = require('node:fs'), path = require('node:path')
const ts = require(process.env.VERA_TYPESCRIPT_PATH || 'typescript')
const { loadVera, sourceRoot } = require('./source-loader')
let readingForm = false
const formOperations = []
function metadataMutation(operation) {
  if (readingForm) formOperations.push({op: operation})
  assert(!readingForm, 'Form must not mutate metadata: ' + operation)
}
const worker = require('./state-io-check').createWorkerFixture('/fixture/vera', event => {
  if (readingForm) formOperations.push(event)
})
const {disk, memory} = worker, cache = new Map()
const formProvider = {}
const context = {filesDir: '/fixture', applicationInfo: {name: 'com.vera.probe.dyn'}}
function platformFilesystem(fixture, mutation = () => {}) {
  const {memory, disk} = fixture
  const api = {OpenMode: fixture.filesystem.OpenMode,
    mkdirSync(file) {
      mutation('mkdir')
      if (!memory.nodes.has(file)) {
        this.mkdirSync(path.dirname(file))
        memory.put(file, '', 'dir')
      }
    },
    openSync(file, flags) {
      if (flags & (this.OpenMode.CREATE | this.OpenMode.WRITE_ONLY | this.OpenMode.TRUNC)) mutation('open-write')
      return memory.openSync(file, flags)
    },
    writeSync(fd, value, options) {
      mutation('write')
      if (typeof value !== 'string') return memory.writeSync(fd, value, options)
      const bytes = new TextEncoder().encode(value)
      return memory.writeSync(fd, bytes.buffer, {offset: 0, length: bytes.byteLength})
    },
    readTextSync(file) {
      if (!disk.has(file)) throw Object.assign(Error('absent'), {code: 13900002})
      return disk.get(file)
    },
    renameSync(from, to) { mutation('rename'); return memory.renameSync(from, to) },
    unlinkSync(file) { mutation('unlink'); return memory.unlinkSync(file) }
  }
  for (const method of ['closeSync', 'statSync', 'lstatSync', 'readSync', 'fsyncSync', 'listFileSync']) {
    api[method] = memory[method].bind(memory)
  }
  for (const method of ['mkdir', 'open', 'write', 'close', 'rename', 'unlink']) {
    api[method] = async (...args) => api[method + 'Sync'](...args)
  }
  return api
}
const filesystem = platformFilesystem(worker, metadataMutation)
const committedFilesystem = {OpenMode: worker.filesystem.OpenMode}
for (const method of ['openSync', 'closeSync', 'statSync', 'lstatSync', 'readSync', 'writeSync', 'fsyncSync', 'renameSync', 'unlinkSync', 'mkdirSync', 'listFileSync']) {
  committedFilesystem[method] = memory[method].bind(memory)
}
const base = path.join(sourceRoot, 'vera')
function load(name, overrides = {}, modules = cache, timers = globalThis) {
  const file = path.resolve(base, name + '.ets')
  if (modules.has(file)) return modules.get(file).exports
  if (['VeraLiveWidget', 'VeraStateStamp', 'VeraSource', 'VeraInterpreter'].includes(path.basename(name))) return loadVera(path.basename(name))
  const module = { exports: {} }; modules.set(file, module)
  const source = fs.readFileSync(file, 'utf8').replace(/^@Concurrent\s*$/gm, '')
  const compiled = ts.transpileModule(source, { fileName: file.replace(/\.ets$/, '.ts'),
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }, reportDiagnostics: true })
  assert.deepEqual((compiled.diagnostics || []).filter(d => d.category === ts.DiagnosticCategory.Error), [])
  new Function('require','module','exports', 'setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', compiled.outputText)(dep => {
    if (Object.hasOwn(overrides, dep)) return typeof overrides[dep] === 'function' ? overrides[dep](file) : overrides[dep]
    if (dep === '@kit.CoreFileKit') return { fileIo: file === path.join(sourceRoot, 'runtime/StateIo.ets') ? committedFilesystem : filesystem }
    if (dep === '@kit.ArkTS') return {util: worker.util, taskpool: worker.taskpool}
    if (dep === '@kit.BasicServicesKit') return {systemDateTime: {TimeType: {STARTUP: 0}, getUptime: () => 10000}}
    if (dep === '@kit.PerformanceAnalysisKit') return {hilog: {info() {}}}
    if (dep === '@kit.CryptoArchitectureKit') return {cryptoFramework: worker.cryptoFramework}
    if (dep === '@ohos.fileio') return {default: worker.legacyFilesystem}
    if (dep === '@kit.FormKit') return { formProvider, formBindingData: { createFormBindingData: value => value } }
    if (dep === '@kit.AbilityKit') return {}
    if (dep === './VeraPermissions') return {AbilityContext: {value: context}}
    if (dep.startsWith('.')) return load(path.relative(base, path.resolve(path.dirname(file), dep)), overrides, modules, timers)
    throw Error(dep)
  }, module, module.exports, timers.setTimeout.bind(timers), timers.clearTimeout.bind(timers),
    timers.setInterval.bind(timers), timers.clearInterval.bind(timers))
  return module.exports
}
const snapshot = () => [...memory.nodes].sort(([a], [b]) => a.localeCompare(b))
  .map(([file, node]) => [file, node.kind, node.id, node.mtime, node.data.toString('hex'), node.owner])
async function readOnly(work) {
  const before = snapshot(), tasks = worker.taskpool.tasks.length, operations = formOperations.length
  readingForm = true
  try { return await work() } finally {
    readingForm = false
    for (const event of formOperations.slice(operations)) {
      assert(['open', 'stat', 'read', 'close', 'list'].includes(event.op), 'Form must not mutate storage: ' + event.op)
      if (event.op === 'open') assert.equal(event.flags & 3, worker.filesystem.OpenMode.READ_ONLY)
    }
    assert.deepEqual(snapshot(), before, 'Form reads/refusals preserve every file and directory')
    assert.equal(worker.taskpool.tasks.length, tasks, 'Form must not submit background writers')
    assert.equal(memory.fds.size, 0)
    assert([...memory.nodes.values()].every(node => node.owner === null))
  }
}
const {assembleStateFile, canonicalPayload} = load('../runtime/StateFileFormat')
const statePath = (projectId, versionId) => '/fixture/vera/' + projectId + '/' + versionId + '.state.json'
function appCommit(projectId, version, encoded, revision = 1) {
  disk.set(statePath(projectId, version.id), assembleStateFile({appId: projectId + '/' + version.id,
    schemaVersion: 1, vmGeneration: 1, revision, stamp: loadVera('VeraStateStamp').veraStateStamp(version.vbc2)}, canonicalPayload(JSON.parse(encoded))))
}
const {store} = load('ProjectStore'), {formBindings} = load('FormBindings')
store.init('/fixture'); formBindings.initForm(context)
const {bindForm, unbindForm, setFormDimension} = load('FormBindingWriter')
const bind = (id, projectId) => bindForm(context, id, projectId)
const unbind = id => unbindForm(context, id)
const size = (id, dimension) => setFormDimension(context, id, dimension)
function bindingFixture({nanoseconds = true} = {}) {
  const fixture = require('./state-io-check').createWorkerFixture('/binding/files/vera')
  const api = platformFilesystem(fixture), modules = new Map(), subscriptions = new Set(), events = []
  if (nanoseconds) for (const method of ['statSync', 'lstatSync']) {
    const stat = api[method]
    api[method] = file => {
      const value = stat(file)
      const node = typeof file === 'string' ? fixture.memory.nodes.get(file) : fixture.memory.descriptor(file).node
      return {...value, mtimeNs: node.mtimeNs ?? BigInt(Math.trunc(value.mtime * 1000000000))}
    }
  }
  const ctx = {filesDir: '/binding/files', applicationInfo: {name: 'fixture.vera'}}
  const registry = ctx.filesDir + '/vera', formsPath = registry + '/forms.json', sizesPath = registry + '/form-sizes.json'
  const timers = new Map(), tasks = [], plans = [], lookups = [], redraws = []
  let nextTimer = 0, elapsed = 10000, depth = 0, writerDepth = 0, serial = 10, dropRequests = false, dropAcks = false, publishError
  const clock = {
    setTimeout(fn, ms) { const id = nextTimer++; timers.set(id, {fn, ms, due: elapsed + ms, repeat: false}); return id },
    setInterval(fn, ms) { const id = nextTimer++; timers.set(id, {fn, ms, due: elapsed + ms, repeat: true}); return id },
    clearTimeout(id) { timers.delete(id) }, clearInterval(id) { timers.delete(id) }
  }
  const pool = {Priority: {MEDIUM: 2}, Task: class {
    constructor(fn, ...args) { this.fn = fn; this.args = args; this.plan = plans.shift() || {}; tasks.push(this) }
    setTransferList(list) { this.transfer = list }
  }, execute(task, priority) {
    assert.equal(priority, 2)
    assert.equal(task.fn.name, 'formRegistryReadTask')
    assert.deepEqual(task.transfer, [])
    assert.equal(task.args.length, 2)
    assert.equal(task.args[0], registry)
    const args = structuredClone(task.args)
    assert.notStrictEqual(args[1], task.args[1])
    return new Promise((resolve, reject) => {
      task.finish = () => {
        depth++
        try {
          if (task.plan.error) throw task.plan.error
          const reply = task.fn(...args)
          task.reply = structuredClone(task.plan.reply ? task.plan.reply(reply) : reply)
          resolve(task.reply)
        } catch (error) { reject(error) } finally { depth-- }
      }
      if (!task.plan.hold) queueMicrotask(task.finish)
    })
  }}
  const provider = {
    infos: [],
    async getPublishedRunningFormInfos() {
      if (this.listError) throw this.listError
      return structuredClone(this.infos)
    },
    async getPublishedRunningFormInfoById(id) {
      lookups.push(id)
      if (this.lookupError) throw this.lookupError
      return structuredClone(this.infos.find(info => info.formId === id) || {})
    },
    async reloadForms(given, moduleName, abilityName, formName) {
      assert.strictEqual(given, ctx)
      assert.deepEqual([moduleName, abilityName, formName], ['entry', 'VeraFormAbility', 'live'])
      if (this.reloadError) throw this.reloadError
    }
  }
  function emit(event, payload, sender = ctx.applicationInfo.name, recipient = {}) {
    const data = typeof payload === 'string' ? payload : JSON.stringify(payload)
    for (const subscriber of [...subscriptions]) {
      if (subscriber.receive && subscriber.info.events.includes(event) &&
          subscriber.info.publisherBundleName === sender) subscriber.receive({event, data, ...recipient})
    }
  }
  const commonEventManager = {
    async createSubscriber(info) {
      assert.equal(info.publisherBundleName, ctx.applicationInfo.name)
      const subscriber = {info}; subscriptions.add(subscriber); return subscriber
    },
    async subscribeToEvent(subscriber, receive) { subscriber.receive = receive },
    unsubscribe(subscriber, callback) { subscriptions.delete(subscriber); callback(null) },
    publish(event, options, callback) {
      assert.equal(options.bundleName, ctx.applicationInfo.name)
      const payload = JSON.parse(options.data)
      events.push({event, payload, forms: fixture.disk.get(formsPath), sizes: fixture.disk.get(sizesPath)})
      if (publishError) { callback(publishError); return }
      callback(null)
      if (!(event.endsWith('_REQUEST') ? dropRequests : dropAcks)) emit(event, payload)
    }
  }
  const mainApi = new Proxy(api, {get(target, key) {
    if (typeof key === 'string' && key.endsWith('Sync')) return () => assert.fail('Main must not call synchronous filesystem: ' + key)
    return target[key]
  }})
  const ioApi = new Proxy(api, {get(target, key) {
    const value = target[key]
    return typeof value === 'function' ? (...args) => {
      assert(depth > 0 || writerDepth > 0, 'Main registry filesystem access must run inside readTask')
      return value.apply(target, args)
    } : value
  }})
  const overrides = {
    '@kit.CoreFileKit': file => ({fileIo: path.basename(file) === 'FormBindingIo.ets' ? ioApi :
      path.basename(file) === 'FormBindingWriter.ets' ? api : mainApi}),
    '@kit.ArkTS': {util: fixture.util, taskpool: pool},
    '@kit.FormKit': {formProvider: provider, formBindingData: {createFormBindingData: value => value}},
    '@kit.BasicServicesKit': {commonEventManager, systemDateTime: {TimeType: {STARTUP: 0}, getUptime(type) {
      assert.equal(type, 0)
      return elapsed
    }}},
    './ProjectStore': {store: {getProject: id => ['target', 'other'].includes(id) ? {id} : null}},
    './VeraPermissions': {AbilityContext: {value: ctx}},
    './FormUpdater': {mainLiveBinding: async projectId => ({projectId})}
  }
  const bindings = load('FormBindings', overrides, modules, clock)
  const writer = load('FormBindingWriter', overrides, modules, clock)
  for (const name of ['bindForm', 'unbindForm', 'setFormDimension', 'readFormBindings', 'readFormDimensions', 'writeFormRegistry']) {
    const apply = writer[name]
    writer[name] = (...args) => { writerDepth++; try { return apply(...args) } finally { writerDepth-- } }
  }
  const contract = load('FormBindingContract', overrides, modules, clock)
  const transport = load('FormBindingTransport', overrides, modules, clock)
  const {FormBindingReceiver} = load('FormBindingReceiver', overrides, modules, clock)
  const receiver = new FormBindingReceiver()
  const reader = new bindings.FormBindings(); reader.init(ctx.filesDir)
  const f = {...fixture, api, ctx, registry, formsPath, sizesPath, bindings, writer, contract, transport,
    receiver, reader, provider, tasks, plans, timers, subscriptions, events, lookups, redraws,
    load: (name, additions = {}) => load(name, {...overrides, ...additions}, modules, clock), emit,
    info(id, extra = {}) { return {formId: id, bundleName: ctx.applicationInfo.name, moduleName: 'entry',
      abilityName: 'VeraFormAbility', formName: 'live', dimension: 2, ...extra} },
    put(file, value) { fixture.disk.set(file, typeof value === 'string' ? value : JSON.stringify(value)); fixture.memory.nodes.get(file).mtime = ++serial },
    seed(forms = {'101': 'target'}, sizes = {'101': 2}) { this.put(formsPath, forms); this.put(sizesPath, sizes) },
    async start() { await receiver.start(ctx, async id => { redraws.push(id) }) },
    async settle() { await new Promise(resolve => setImmediate(resolve)) },
    fire(ms) {
      for (const [id, timer] of [...timers]) if (timer.ms === ms) {
        if (!timer.repeat) timers.delete(id)
        else timer.due = elapsed + timer.ms
        timer.fn()
      }
    },
    async advance(ms) {
      const target = elapsed + ms
      while (true) {
        const next = [...timers].filter(([, timer]) => timer.due <= target)
          .sort((a, b) => a[1].due - b[1].due || a[0] - b[0])[0]
        if (!next) break
        const [id, timer] = next
        elapsed = timer.due
        if (!timer.repeat) timers.delete(id)
        else timer.due += timer.ms
        timer.fn()
        await this.settle()
      }
      elapsed = target
      await this.settle()
    },
    request(operation = 'BIND', extra = {}) {
      return {requestId: 'request-' + ++serial, operation, formId: '101',
        ...(operation === 'BIND' ? {projectId: 'target'} : operation === 'SET_DIMENSION' ? {dimension: 4} : {}), ...extra}
    },
    async send(request, sender, recipient) {
      const before = events.length
      emit(contract.FORM_BINDING_REQUEST, request, sender, recipient)
      await this.settle()
      return events.slice(before).filter(event => event.event === contract.FORM_BINDING_ACK)
    },
    dropRequests(value) { dropRequests = value }, dropAcks(value) { dropAcks = value },
    publishFailure(error) { publishError = error },
    clean() { receiver.stop(); assert.equal(subscriptions.size, 0); assert.equal(timers.size, 0); assert.equal(fixture.memory.fds.size, 0) }
  }
  const originalRead = api.readSync
  api.readSync = (...args) => {
    const task = tasks[tasks.length - 1]
    if (task && depth > 0) assert.equal(task.fn.name, 'formRegistryReadTask')
    return originalRead(...args)
  }
  provider.infos = [f.info('101')]
  return f
}

async function bindingChecks() {
  for (const operation of ['BIND', 'UNBIND', 'SET_DIMENSION']) {
    const f = bindingFixture(); f.seed({'101': 'other', '102': 'other'}, {'101': 3, '102': 2})
    const apply = () => operation === 'BIND' ? f.writer.bindForm(f.ctx, '101', 'target', 4) :
      operation === 'UNBIND' ? f.writer.unbindForm(f.ctx, '101') : f.writer.setFormDimension(f.ctx, '101', 4)
    for (const changed of [true, false]) {
      const start = f.memory.trace.length
      apply()
      const trace = f.memory.trace.slice(start), writes = changed ? (operation === 'SET_DIMENSION' ? 1 : 2) : 0
      assert.deepEqual(trace.filter(event => event.op === 'read').map(event => event.path),
        [f.formsPath, f.sizesPath, ...(changed ? operation === 'BIND' ? [f.formsPath, f.sizesPath] :
          operation === 'UNBIND' ? [f.sizesPath, f.formsPath] : [f.sizesPath] : [])],
        operation + ' reads each registry once plus one writer readback per changed file')
      assert.equal(trace.filter(event => event.op === 'rename').length, writes)
      for (const kind of ['file', 'dir']) {
        assert.equal(trace.filter(event => event.op === 'fsync' && event.kind === kind).length, writes)
      }
      assert.equal(JSON.parse(f.disk.get(f.formsPath))['101'], operation === 'BIND' ? 'target' :
        operation === 'UNBIND' ? undefined : 'other')
      assert.equal(JSON.parse(f.disk.get(f.sizesPath))['101'], operation === 'UNBIND' ? undefined : 4)
    }
    f.clean()
  }
  {
    const f = bindingFixture()
    assert.deepEqual(await f.bindings.formsFor(f.ctx, 'target'), [], 'a fresh missing registry is empty')
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), '')
    await assert.rejects(f.bindings.formDimension(f.ctx, '101'), /not currently bound/)
    assert.equal(f.disk.has(f.formsPath), false)
    assert.equal(f.disk.has(f.sizesPath), false)
    const count = f.tasks.length
    await assert.rejects(f.bindings.boundProject(f.ctx, 'form-1'), /Invalid form ID/)
    await assert.rejects(f.bindings.formsFor(f.ctx, '../target'), /Invalid form project/)
    assert.equal(f.tasks.length, count, 'invalid inputs never schedule I/O')
    f.seed(); f.plans.push({hold: true})
    const first = f.bindings.formsFor(f.ctx, 'target'), second = f.bindings.boundProject(f.ctx, '101')
    await f.settle()
    assert.equal(f.tasks.length, count + 1, 'refreshes for the same root serialize')
    f.tasks.at(-1).finish()
    assert.deepEqual(await first, ['101'])
    assert.equal(await second, 'target')
    assert.equal(f.tasks.length, count + 2)
    f.clean()
  }
  {
    const f = bindingFixture()
    f.seed({'101': 'target', '102': 'target', '103': 'other'}, {'101': 2, '102': 4})
    f.provider.infos = [f.info('101'), f.info('102'), f.info('103'), f.info('104', {bundleName: 'foreign.bundle'}),
      f.info('105', {moduleName: 'other'}), f.info('106', {abilityName: 'OtherAbility'}), f.info('107', {formName: 'widget'})]
    f.plans.push({hold: true})
    const pending = f.bindings.formsFor(f.ctx, 'target')
    assert(pending instanceof Promise)
    await f.settle()
    assert.deepEqual(f.reader.formsFor('target'), [], 'Main must not fill its view before the worker reply')
    assert.equal(f.tasks.length, 1)
    assert.deepEqual(f.tasks[0].args[1].formsStatToken, null)
    assert.deepEqual(f.tasks[0].args[1].formSizesStatToken, null)
    f.tasks[0].finish()
    assert.deepEqual(await pending, ['101', '102'])
    assert.equal(await f.bindings.formDimension(f.ctx, '102'), 4)
    const trace = f.memory.trace.length
    assert.deepEqual(await f.bindings.formsFor(f.ctx, 'target'), ['101', '102'])
    assert.equal(f.memory.trace.slice(trace).filter(event => event.op === 'read').length, 0, 'unchanged independent tokens skip both reads')
    const previous = f.tasks.at(-1).args[1]
    f.put(f.sizesPath, {'101': 3, '102': 4})
    const start = f.memory.trace.length
    assert.equal(await f.bindings.formDimension(f.ctx, '101'), 3)
    assert.deepEqual(f.memory.trace.slice(start).filter(event => event.op === 'read').map(event => event.path), [f.sizesPath])
    assert.deepEqual(f.tasks.at(-1).args[1].formsStatToken, previous.formsStatToken)
    f.put(f.formsPath, {'101': 'other', '102': 'target', '103': 'other', '104': 'target', '105': 'target', '106': 'target', '107': 'target'})
    const formsStart = f.memory.trace.length
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'other')
    assert.deepEqual(f.memory.trace.slice(formsStart).filter(event => event.op === 'read').map(event => event.path), [f.formsPath])
    assert.deepEqual(await f.bindings.formsFor(f.ctx, 'target'), ['102'], 'foreign and non-live cards are excluded')
    const savedForms = f.disk.get(f.formsPath), savedSizes = f.disk.get(f.sizesPath)
    f.provider.infos = []
    assert.deepEqual(await f.bindings.formsFor(f.ctx, 'target'), [])
    assert.equal(await f.bindings.boundProject(f.ctx, '102'), '')
    await assert.rejects(f.bindings.formDimension(f.ctx, '102'), /not currently bound/)
    assert.deepEqual(f.reader.countsByProject(), {})
    assert.equal(f.disk.get(f.formsPath), savedForms)
    assert.equal(f.disk.get(f.sizesPath), savedSizes)
    assert(!f.memory.trace.some(event => ['write', 'rename', 'unlink', 'mkdir'].includes(event.op)), 'Main pruning is in memory only')
    f.writer.bindForm(f.ctx, '108', 'target')
    f.writer.setFormDimension(f.ctx, '108', 4)
    f.provider.infos = [f.info('108', {dimension: 4})]
    assert.equal(f.reader.projectFor('108'), '', 'an external Form addition is not optimistically inserted into Main')
    assert.deepEqual(await f.bindings.formsFor(f.ctx, 'target'), ['108'])
    assert.equal(await f.bindings.formDimension(f.ctx, '108'), 4)
    assert.deepEqual(f.reader.countsByProject(), {target: 1})
    f.clean()
  }
  {
    const f = bindingFixture(); f.seed()
    const stringify = JSON.stringify
    JSON.stringify = (value, ...args) => {
      const reply = f.tasks.at(-1)?.reply
      assert(!reply || (value !== reply.forms && value !== reply.sizes), 'Main must not serialize registry replies')
      return stringify(value, ...args)
    }
    try { await f.bindings.refreshFormBindings(f.ctx) } finally { JSON.stringify = stringify }
    const reply = f.tasks.at(-1).reply
    reply.forms['101'] = 'other'; reply.sizes['101'] = 4
    assert.equal(f.reader.projectFor('101'), 'target', 'Main owns a validated copy of the reply forms')
    assert.equal(f.reader.dimensionFor('101'), 2, 'Main owns a validated copy of the reply dimensions')
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'target')
    assert.equal(await f.bindings.formDimension(f.ctx, '101'), 2)
    f.clean()
  }
  for (const nanoseconds of [false, true]) {
    const f = bindingFixture({nanoseconds})
    f.seed({'101': 'target'}, {'101': 2})
    const original = f.memory.nodes.get(f.formsPath)
    original.mtimeNs = BigInt(original.mtime) * 1000000000n
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'target')
    const start = f.memory.trace.length
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'target')
    assert.deepEqual(f.memory.trace.slice(start).filter(event => event.op === 'read').map(event => event.path),
      nanoseconds ? [] : [f.formsPath, f.sizesPath], 'coarse-only stat metadata deliberately disables read caching')
    const previous = f.tasks.at(-1).args[1].formsStatToken
    assert.deepEqual(Object.keys(previous).sort(), ['missing', 'mtime', 'mtimeNs', 'size'])
    assert.equal(previous.mtimeNs, nanoseconds ? original.mtimeNs.toString() : '')
    f.put(f.formsPath, {'101': 'others'})
    const replacement = f.memory.nodes.get(f.formsPath)
    replacement.mtime = original.mtime
    replacement.mtimeNs = original.mtimeNs + 1n
    assert.equal(replacement.data.length, original.data.length)
    const changed = f.memory.trace.length
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'others', 'same coarse mtime and size must not hide a changed registry')
    assert.deepEqual(f.memory.trace.slice(changed).filter(event => event.op === 'read').map(event => event.path),
      nanoseconds ? [f.formsPath] : [f.formsPath, f.sizesPath])
    await f.bindings.refreshFormBindings(f.ctx)
    const current = f.tasks.at(-1).args[1].formsStatToken
    assert.equal(current.mtime, previous.mtime)
    assert.equal(current.size, previous.size)
    assert.equal(current.mtimeNs, nanoseconds ? replacement.mtimeNs.toString() : '')
    if (nanoseconds) assert.notEqual(current.mtimeNs, previous.mtimeNs)
    f.clean()
  }
  for (const file of ['formsPath', 'sizesPath']) {
    const f = bindingFixture()
    f.seed()
    await f.bindings.refreshFormBindings(f.ctx)
    f.disk.delete(f[file])
    await f.bindings.refreshFormBindings(f.ctx)
    const next = f.tasks.length
    await f.bindings.refreshFormBindings(f.ctx)
    const token = f.tasks[next].args[1][file === 'formsPath' ? 'formsStatToken' : 'formSizesStatToken']
    assert.deepEqual(token, {missing: true, mtime: 0, mtimeNs: '', size: 0})
    if (file === 'formsPath') assert.deepEqual(await f.bindings.formsFor(f.ctx, 'target'), [])
    else assert.equal(await f.bindings.formDimension(f.ctx, '101'), 2)
    f.put(f[file], {})
    await f.bindings.refreshFormBindings(f.ctx)
    f.put(f[file], '')
    await assert.rejects(f.bindings.refreshFormBindings(f.ctx), /JSON|Unexpected/)
    f.put(f[file], {})
    await f.bindings.refreshFormBindings(f.ctx)
    f.clean()
  }
  for (const [file, value] of [
    ['formsPath', '{'], ['formsPath', []], ['formsPath', {'form-1': 'target'}],
    ['formsPath', {'101': '../target'}], ['sizesPath', {'101': 9}], ['sizesPath', {'101': '4'}]
  ]) {
    const f = bindingFixture(); f.seed(); await f.bindings.refreshFormBindings(f.ctx)
    f.put(f[file], value)
    await assert.rejects(f.bindings.formsFor(f.ctx, 'target'))
    assert.equal(f.reader.projectFor('101'), 'target', 'a failed refresh must not partially publish a new view')
    f.seed(); assert.deepEqual(await f.bindings.formsFor(f.ctx, 'target'), ['101'])
    f.clean()
  }
  for (const fault of ['permission', 'symlink', 'directory', 'oversize', 'short-read', 'invalid-utf8', 'changed-stat', 'changed-nanoseconds', 'provider']) {
    const f = bindingFixture(); f.seed(); await f.bindings.refreshFormBindings(f.ctx)
    f.put(f.formsPath, {'101': 'other'})
    const before = f.disk.get(f.formsPath)
    if (fault === 'permission') f.memory.fail('stat', event => event.path === f.formsPath, 13900012)
    if (fault === 'symlink' || fault === 'directory') f.memory.nodes.get(f.formsPath).kind = fault === 'directory' ? 'dir' : 'symlink'
    if (fault === 'oversize') f.memory.nodes.get(f.formsPath).data = Buffer.alloc(1048577)
    if (fault === 'short-read') f.memory.once(event => event.op === 'read', () => 1)
    if (fault === 'invalid-utf8') f.memory.nodes.get(f.formsPath).data = Buffer.from([0xff])
    if (fault === 'changed-stat') f.memory.once(event => event.op === 'read', () => { f.memory.nodes.get(f.formsPath).mtime++ })
    if (fault === 'changed-nanoseconds') f.memory.once(event => event.op === 'read', () => {
      const node = f.memory.nodes.get(f.formsPath)
      node.mtimeNs = BigInt(node.mtime) * 1000000000n + 1n
    })
    if (fault === 'provider') f.provider.listError = Error('form provider failed')
    await assert.rejects(f.bindings.boundProject(f.ctx, '101'))
    assert.equal(f.reader.projectFor('101'), 'target')
    assert.equal(f.memory.fds.size, 0)
    if (!['oversize', 'invalid-utf8'].includes(fault)) assert.equal(f.disk.get(f.formsPath), before)
    f.provider.listError = null; f.seed()
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'target')
    f.clean()
  }
  for (const reply of [
    value => ({...value, requestId: 'wrong-request'}), value => ({...value, extra: true}),
    value => ({...value, formsStatToken: {...value.formsStatToken, size: -1}}),
    ...['formsStatToken', 'formSizesStatToken'].flatMap(key => [
      value => { const token = {...value[key]}; delete token.mtimeNs; return {...value, [key]: token} },
      ...[null, 1, 1n, undefined].map(mtimeNs => value => ({...value, [key]: {...value[key], mtimeNs}})),
      value => ({...value, [key]: {...value[key], extra: true}}),
      value => ({...value, [key]: {missing: true, mtime: 0, mtimeNs: '1', size: 0}})
    ]),
    value => ({...value, forms: null}), value => ({...value, sizes: null}),
    ...['forms', 'sizes'].flatMap(key => [
      ...[[], new Map(), new Date(), new Uint8Array(1)].map(invalid => value => ({...value, [key]: invalid})),
      value => ({...value, [key]: {'bad-id': key === 'forms' ? 'target' : 4}}),
      ...[undefined, null, true, {}, ...(key === 'forms' ? [4, '../escape'] : ['4', 9, NaN, Infinity])]
        .map(invalid => value => ({...value, [key]: {'101': invalid}}))
    ])
  ]) {
    const f = bindingFixture(); f.seed(); f.plans.push({reply})
    await assert.rejects(f.bindings.refreshFormBindings(f.ctx))
    assert.deepEqual(f.reader.formsFor('target'), [])
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'target', 'a rejected task must not poison the refresh queue')
    f.clean()
  }
  await bindingProtocolChecks()
}

async function bindingProtocolChecks() {
  {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      if (f.lookups.length === 1) throw Error('not registered yet')
      if (f.lookups.length === 2) return Promise.reject(Error('still registering'))
      return Promise.resolve(f.info(id, {dimension: 4}))
    }
    const request = f.request()
    assert.deepEqual(await f.send(request), [])
    await f.advance(249)
    assert.equal(f.lookups.length, 1, 'a synchronous lookup failure waits 250ms before retrying')
    await f.advance(1)
    assert.equal(f.lookups.length, 2)
    assert.equal(f.events.length, 0, 'transient lookup failures do not ACK or write')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {})
    await f.advance(250)
    assert.equal(f.lookups.length, 3, 'a rejected lookup Promise also recovers')
    assert.equal(f.events.at(-1).payload.status, 'APPLIED')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {'101': 'target'})
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {'101': 4})
    assert.deepEqual(f.redraws, ['101'])
    f.clean()
  }
  for (const mode of ['sync-failures', 'async-failures', 'hung']) {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    let finish
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      if (mode === 'sync-failures') throw Error('registration unavailable')
      if (mode === 'async-failures') return Promise.reject(Error('registration unavailable'))
      return new Promise(resolve => { finish = resolve })
    }
    const request = f.request()
    assert.deepEqual(await f.send(request), [])
    await f.advance(3999)
    assert.equal(f.events.length, 0, 'lookup remains pending only within its receipt deadline')
    assert.equal(f.lookups.length, mode === 'hung' ? 1 : 16)
    await f.advance(1)
    assert.equal(f.events.length, 1)
    assert.equal(f.events[0].payload.status, 'REJECTED', 'lookup is bounded to 4000ms')
    const before = f.memory.trace.length, lookups = f.lookups.length
    if (finish) { finish(f.info('101')); await f.settle() }
    await f.advance(1000)
    assert.equal(f.lookups.length, lookups, 'expired requests never retry lookup')
    assert.equal(f.events.length, 1, 'late lookup completion cannot send another ACK')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {})
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {})
    assert(!f.memory.trace.slice(before).some(event => ['write', 'rename'].includes(event.op)))
    assert.deepEqual(f.redraws, [])
    assert.equal((await f.send(request))[0].payload.status, 'REJECTED', 'expired completion stays cached')
    assert.equal(f.lookups.length, lookups)
    f.clean()
  }
  for (const mode of ['expired', 'staggered', 'staggered-hung']) {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    let finish
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      if (id === '101') return new Promise(resolve => { finish = resolve })
      return mode === 'staggered-hung' ? new Promise(() => {}) : Promise.resolve(f.info(id))
    }
    const first = f.request(), second = f.request('BIND', {formId: '102'})
    await f.send(first)
    if (mode !== 'expired') await f.advance(1000)
    await f.send(second)
    assert.deepEqual(f.lookups, ['101'], 'queued requests cannot overtake the active lookup')
    await f.advance(mode === 'expired' ? 4000 : 3000)
    if (mode === 'staggered-hung') {
      assert.deepEqual(f.events.map(event => event.payload.requestId), [first.requestId])
      await f.advance(999)
      assert.equal(f.events.length, 1, 'staggered receipt retains only its remaining 1000ms lookup budget')
      await f.advance(1)
    }
    assert.deepEqual(f.events.map(event => [event.payload.requestId, event.payload.status]),
      [[first.requestId, 'REJECTED'], [second.requestId, mode === 'staggered' ? 'APPLIED' : 'REJECTED']])
    assert.deepEqual(f.lookups, mode === 'expired' ? ['101'] : ['101', '102'],
      'each receipt has its own deadline; an expired queued request performs no lookup')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), mode === 'staggered' ? {'102': 'target'} : {})
    const before = f.memory.trace.length
    finish(f.info('101')); await f.settle()
    assert(!f.memory.trace.slice(before).some(event => ['write', 'rename'].includes(event.op)))
    f.clean()
  }
  for (const held of ['redraw', 'ack-publish']) {
    const f = bindingFixture(); f.seed({}, {})
    let release, finishFirst, finishSecond
    if (held === 'ack-publish') {
      const publish = f.contract.publishBindingEvent
      f.contract.publishBindingEvent = async (...args) => {
        await publish(...args)
        if (args[0] === f.contract.FORM_BINDING_ACK && !release) {
          await new Promise(resolve => { release = resolve })
        }
      }
    }
    await f.receiver.start(f.ctx, async id => {
      f.redraws.push(id)
      if (held === 'redraw') await new Promise(resolve => { release = resolve })
    })
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      return new Promise(resolve => {
        if (id === '101') finishFirst = resolve
        else finishSecond = resolve
      })
    }
    const first = f.request(), second = f.request('BIND', {formId: '102'})
    await f.send(first)
    await f.advance(1000)
    await f.send(second)
    assert.deepEqual(f.lookups, ['101'], 'mutation lookup remains serialized')
    await f.advance(2000)
    finishFirst(f.info('101')); await f.settle()
    assert.equal(typeof release, 'function', held + ' must actually remain pending')
    assert.deepEqual(f.lookups, ['101', '102'], held + ' cannot hold the mutation queue')
    await f.send(first)
    await f.advance(1999)
    assert.deepEqual(f.events.map(event => [event.payload.requestId, event.payload.status]), [[first.requestId, 'APPLIED']])
    await f.advance(1)
    assert.deepEqual(f.events.map(event => [event.payload.requestId, event.payload.status]),
      [[first.requestId, 'APPLIED'], [second.requestId, 'REJECTED'], [first.requestId, 'APPLIED']],
      held + ' cannot delay queued receipt expiry or completed duplicate ACK replay')
    assert.deepEqual(f.lookups, ['101', '102'], 'completed replay performs no new lookup')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {'101': 'target'})
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {'101': 2})
    assert.equal(f.timers.size, 0)
    const before = f.memory.trace.length
    release(); finishSecond(f.info('102')); await f.settle()
    assert.deepEqual(f.redraws, ['101'], 'completed replay and late lookup cannot redraw again')
    assert.equal(f.events.length, 3, 'late completion cannot send another ACK')
    assert(!f.memory.trace.slice(before).some(event => ['write', 'rename'].includes(event.op)))
    f.clean()
  }
  for (const complete of [false, true]) {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    let finish
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      return new Promise(resolve => { finish = resolve })
    }
    const request = f.request()
    await f.send(request)
    await f.advance(3000)
    assert.deepEqual(await f.send(request), [], 'an in-flight identical duplicate is coalesced')
    const conflict = await f.send({...request, projectId: 'other'})
    assert.equal(conflict.length, 1)
    assert.equal(conflict[0].payload.status, 'REJECTED', 'a conflicting duplicate is rejected while the original is pending')
    assert.deepEqual(await f.send(request), [], 'a conflict must not replace the active original')
    if (complete) { finish(f.info('101')); await f.settle() }
    else await f.advance(1000)
    const acks = f.events.filter(event => event.event === f.contract.FORM_BINDING_ACK)
    assert.deepEqual(acks.map(event => event.payload.status), ['REJECTED', complete ? 'APPLIED' : 'REJECTED'])
    assert.equal(f.lookups.length, 1, 'duplicates cannot schedule another ownership lookup')
    assert.equal(f.timers.size, 0, 'an identical duplicate cannot extend the original deadline')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), complete ? {'101': 'target'} : {})
    assert.equal((await f.send(request))[0].payload.status, complete ? 'APPLIED' : 'REJECTED')
    assert.equal(f.lookups.length, 1, 'completed duplicate replay retains its outcome')
    if (!complete) { finish(f.info('101')); await f.settle() }
    f.clean()
  }
  for (const lifecycle of ['stop', 'removed', 'resized']) {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      return Promise.reject(Error('registering'))
    }
    await f.send(f.request())
    if (lifecycle === 'stop') f.receiver.stop()
    else f.receiver[lifecycle]('101')
    await f.advance(4000)
    assert.equal(f.lookups.length, 1, 'lifecycle invalidation during retry delay prevents another lookup')
    assert.deepEqual(f.events.map(event => event.payload.status), lifecycle === 'stop' ? [] : ['REJECTED'])
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {})
    assert.deepEqual(f.redraws, [])
    f.clean()
  }
  {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    let finish
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      return new Promise(resolve => { finish = resolve })
    }
    await f.send(f.request())
    f.receiver.stop()
    const before = f.memory.trace.length
    finish(f.info('101')); await f.settle(); await f.advance(4000)
    assert.deepEqual(f.events, [], 'stopped receivers ignore late lookup completion')
    assert(!f.memory.trace.slice(before).some(event => ['write', 'rename'].includes(event.op)))
    assert.deepEqual(f.redraws, [])
    f.clean()
  }
  for (const recipient of [{}, {bundleName: ''}, {bundleName: 'unrelated.recipient'}]) {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    const request = f.request()
    assert.deepEqual(await f.send(request, 'foreign.bundle', {bundleName: f.ctx.applicationInfo.name}), [])
    assert.equal(f.lookups.length, 0, 'recipient metadata cannot bypass the service publisher filter')
    assert.equal((await f.send(request, f.ctx.applicationInfo.name, recipient))[0].payload.status, 'APPLIED',
      'authenticated requests do not require recipient bundle metadata')
    f.dropRequests(true)
    const next = f.request(), pending = f.transport.requestFormBinding(f.ctx, next)
    let settled = false
    pending.then(() => { settled = true })
    await f.settle()
    f.emit(f.contract.FORM_BINDING_ACK, {requestId: next.requestId, status: 'REJECTED'}, 'foreign.bundle',
      {bundleName: f.ctx.applicationInfo.name})
    await f.settle()
    assert.equal(settled, false)
    assert.equal(f.tasks.length, 0, 'outside ACK publishers cannot trigger confirmation readback')
    f.emit(f.contract.FORM_BINDING_ACK, {requestId: next.requestId, status: 'APPLIED'}, f.ctx.applicationInfo.name, recipient)
    await pending
    assert.equal(f.reader.projectFor('101'), 'target', 'authenticated ACKs accept absent or unrelated recipient metadata')
    f.clean()
  }
  for (const readded of [false, true]) {
    const f = bindingFixture(); f.seed(); await f.start()
    let finish
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      return new Promise(resolve => { finish = resolve })
    }
    const request = f.request()
    f.emit(f.contract.FORM_BINDING_REQUEST, request)
    await f.settle()
    assert.equal(typeof finish, 'function', 'the request must be pending in the provider lookup')
    f.receiver.removed('101')
    f.writer.unbindForm(f.ctx, '101')
    if (readded) f.receiver.added('101')
    const before = f.memory.trace.length
    finish(f.info('101'))
    await f.settle()
    assert.equal(f.events.at(-1).payload.status, 'REJECTED', 'a pre-removal lookup cannot revive a removed generation')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {})
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {})
    assert.deepEqual(f.redraws, [])
    assert(!f.memory.trace.slice(before).some(event => ['write', 'rename'].includes(event.op)))
    f.provider.getPublishedRunningFormInfoById = async id => { f.lookups.push(id); return f.info(id) }
    if (!readded) {
      const lookups = f.lookups.length
      assert.equal((await f.send(f.request()))[0].payload.status, 'REJECTED', 'the removal tombstone rejects later requests')
      assert.equal(f.lookups.length, lookups)
      f.receiver.added('101')
    }
    assert.equal((await f.send(f.request()))[0].payload.status, 'APPLIED', 'only a new request for the added generation may bind')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {'101': 'target'})
    assert.deepEqual(f.redraws, ['101'])
    f.clean()
  }
  for (const operation of ['BIND', 'UNBIND', 'SET_DIMENSION']) {
    const f = bindingFixture(); f.seed(); await f.start()
    f.receiver.added('101')
    const request = f.request(operation)
    assert.equal((await f.send(request))[0].payload.status, 'APPLIED')
    f.receiver.removed('101')
    f.writer.unbindForm(f.ctx, '101')
    f.receiver.added('101')
    const before = f.memory.trace.length, lookups = f.lookups.length, redraws = [...f.redraws]
    assert.equal((await f.send(request))[0].payload.status, 'REJECTED',
      'a completed ' + operation + ' cannot replay its ACK in a new form lifetime')
    assert.equal(f.lookups.length, lookups)
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {})
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {})
    assert.deepEqual(f.redraws, redraws)
    assert(!f.memory.trace.slice(before).some(event => ['write', 'rename'].includes(event.op)))
    assert.equal((await f.send(f.request()))[0].payload.status, 'APPLIED', 'a new lifetime accepts a new request ID')
    assert.equal((await f.send(request))[0].payload.status, 'REJECTED', 'the original completion keeps its lifetime')
    f.clean()
  }
  for (const operation of ['BIND', 'SET_DIMENSION', 'UNBIND']) {
    const f = bindingFixture(); f.seed({'101': 'other'}, {'101': 2}); await f.start()
    let finish
    f.provider.getPublishedRunningFormInfoById = id => {
      f.lookups.push(id)
      return new Promise(resolve => { finish = resolve })
    }
    const request = f.request(operation, operation === 'SET_DIMENSION' ? {dimension: 3} : {})
    f.emit(f.contract.FORM_BINDING_REQUEST, request)
    await f.settle()
    assert.equal(typeof finish, 'function', 'the request must await its ownership lookup')
    f.receiver.resized('101')
    f.writer.setFormDimension(f.ctx, '101', 4)
    const before = f.memory.trace.length, forms = f.disk.get(f.formsPath)
    finish(f.info('101', {dimension: 2}))
    await f.settle()
    assert.equal(f.events.at(-1).payload.status, operation === 'UNBIND' ? 'APPLIED' : 'REJECTED')
    if (operation === 'UNBIND') {
      assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {})
      assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {})
    } else {
      assert.equal(f.disk.get(f.formsPath), forms, 'a stale lookup must not rebind the card')
      assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {'101': 4}, 'the newer resize must survive')
      assert.deepEqual(f.redraws, [])
      assert(!f.memory.trace.slice(before).some(event => ['write', 'rename'].includes(event.op)))
      assert.equal((await f.send(request))[0].payload.status, 'REJECTED', 'the rejected request remains idempotent')
      f.provider.getPublishedRunningFormInfoById = async id => f.info(id, {dimension: 4})
      assert.equal((await f.send(f.request(operation)))[0].payload.status, 'APPLIED', 'a fresh lookup can apply')
      assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {'101': 4})
    }
    f.clean()
  }
  {
    const calls = []
    const Ability = load('../formability/VeraFormAbility', {
      '@kit.FormKit': {FormExtensionAbility: class {}},
      '../vera/ProjectStore': {},
      '../vera/FormUpdater': {},
      '../vera/FormBindings': {formBindings: {projectFor: () => 'target'}},
      '../vera/LiveFormService': {},
      '../runtime/trace/StageTrace': {},
      '../vera/FormBindingReceiver': {FormBindingReceiver: class {
        resized(id) { calls.push(['resized', id]) }
      }},
      '../vera/FormBindingWriter': {setFormDimension: (_context, id, dimension) => calls.push(['persist', id, dimension])},
      '../vera/FormBindingIo': {validFormDimension: dimension => dimension === 2 || dimension === 3 || dimension === 4}
    }, new Map()).default
    const ability = new Ability()
    ability.init = () => calls.push(['init'])
    ability.onSizeChanged('101', 4, {})
    assert.deepEqual(calls, [['resized', '101'], ['init'], ['persist', '101', 4]],
      'onSizeChanged must synchronously invalidate pending lookups before persisting dimensions')
    calls.length = 0
    ability.onSizeChanged('101', 1, {})
    assert.deepEqual(calls, [['resized', '101'], ['init']],
      'onSizeChanged must ignore unsupported dimensions without persisting them')
  }
  for (const sizes of ['{', '[]', '{"101":9}', '{"101":"4"}', '{"bad-id":4}']) {
    for (const forms of [{}, {'101': 'other'}]) {
      const f = bindingFixture(); f.seed(forms, sizes); await f.start()
      const before = [f.disk.get(f.formsPath), f.disk.get(f.sizesPath)], request = f.request()
      assert.equal((await f.send(request))[0].payload.status, 'REJECTED', 'BIND must prevalidate the dimension registry')
      assert.deepEqual([f.disk.get(f.formsPath), f.disk.get(f.sizesPath)], before,
        'a malformed dimension registry must not create or replace a project binding')
      assert(!f.memory.trace.some(event => ['write', 'rename'].includes(event.op)))
      assert.deepEqual(f.redraws, [])
      f.clean()
    }
  }
  {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    const request = f.request(), pending = f.transport.requestFormBinding(f.ctx, request)
    assert(pending instanceof Promise)
    await pending
    const ack = f.events.find(event => event.event === f.contract.FORM_BINDING_ACK)
    assert.equal(ack.payload.status, 'APPLIED')
    assert.deepEqual(JSON.parse(ack.forms), {'101': 'target'})
    assert.deepEqual(JSON.parse(ack.sizes), {'101': 2})
    assert.equal(f.reader.projectFor('101'), 'target', 'APPLIED triggers asynchronous disk readback')
    assert.equal(f.tasks.at(-1).args[1].formsStatToken, null, 'BIND ACK forces forms readback')
    assert.equal(f.tasks.at(-1).args[1].formSizesStatToken, null, 'BIND ACK also forces dimensions readback')
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'target')
    await f.settle()
    assert.deepEqual(f.redraws, ['101'])
    const writes = () => f.memory.trace.filter(event => ['write', 'rename'].includes(event.op)).length
    const before = writes(), lookups = f.lookups.length
    assert.equal((await f.send(request))[0].payload.status, 'APPLIED')
    assert.equal(writes(), before)
    assert.equal(f.lookups.length, lookups, 'duplicate receipt reuses its confirmed outcome')
    assert.deepEqual(f.redraws, ['101'])
    assert.equal((await f.send(f.request()))[0].payload.status, 'APPLIED')
    assert.equal(writes(), before, 'a new BIND for the already-persisted value is also a no-op on disk')
    assert.equal((await f.send({...request, projectId: 'other'}))[0].payload.status, 'REJECTED')
    assert.equal(f.disk.get(f.formsPath), ack.forms)
    await f.transport.requestFormBinding(f.ctx, f.request('SET_DIMENSION'))
    assert.notEqual(f.tasks.at(-1).args[1].formsStatToken, null, 'dimension ACK keeps the independent forms token')
    assert.equal(f.tasks.at(-1).args[1].formSizesStatToken, null, 'dimension ACK forces dimensions readback')
    assert.equal(await f.bindings.formDimension(f.ctx, '101'), 4)
    await f.transport.requestFormBinding(f.ctx, f.request('UNBIND'))
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), '')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {})
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {})
    assert.equal(f.timers.size, 0)
    f.clean()
  }
  for (const phase of ['open', 'write', 'fsync-file', 'rename', 'fsync-directory', 'readback', 'readback-mismatch', 'short-write']) {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    const before = f.disk.get(f.formsPath), request = f.request()
    const isTemp = event => event.path.startsWith(f.formsPath + '.') && event.path.endsWith('.tmp')
    if (phase === 'open') f.memory.fail('open', isTemp)
    if (phase === 'write') f.memory.fail('write', isTemp)
    if (phase === 'fsync-file') f.memory.fail('fsync', event => event.kind === 'file')
    if (phase === 'rename') f.memory.fail('rename', event => event.to === f.formsPath)
    if (phase === 'fsync-directory') f.memory.fail('fsync', event => event.kind === 'dir')
    if (phase === 'readback') {
      f.memory.once(event => event.op === 'rename' && event.to === f.formsPath, event => {
        f.memory.once(next => next.op === 'read' && next.path === event.to, () => { throw Error('readback unavailable') })
      })
    }
    if (phase === 'readback-mismatch') {
      f.memory.once(event => event.op === 'rename' && event.to === f.formsPath, event => {
        f.memory.once(next => next.op === 'read' && next.path === event.to, next => {
          const node = f.memory.descriptor(next.fd).node
          node.data = Buffer.from(node.data.toString('utf8').replace('target', 'otherr'))
        })
      })
    }
    if (phase === 'short-write') f.memory.once(event => event.op === 'write' && isTemp(event), () => 1)
    const acks = await f.send(request)
    assert.equal(acks.length, 1, phase)
    assert.equal(acks[0].payload.status, 'REJECTED', phase + ' must not be reported APPLIED')
    assert.deepEqual(f.redraws, [])
    assert.equal(f.reader.projectFor('101'), '')
    if (!['fsync-directory', 'readback', 'readback-mismatch'].includes(phase)) assert.equal(f.disk.get(f.formsPath), before)
    assert.equal(f.memory.fds.size, 0)
    assert(![...f.disk.keys()].some(file => file.endsWith('.tmp')))
    assert(f.memory.rules.every(rule => rule.remaining === 0), 'the persistence fault must actually execute')
    const writes = f.memory.trace.filter(event => event.op === 'write').length
    assert.equal((await f.send(request))[0].payload.status, 'REJECTED', 'the same failed request is idempotent')
    assert.equal(f.memory.trace.filter(event => event.op === 'write').length, writes)
    assert.equal((await f.send(f.request()))[0].payload.status, 'APPLIED', 'a new request can retry persistence')
    f.clean()
  }
  for (const operation of ['BIND', 'UNBIND', 'SET_DIMENSION']) {
    const f = bindingFixture(); f.seed(operation === 'BIND' ? {} : {'101': 'target'}, {'101': 3}); await f.start()
    const request = f.request(operation), destination = operation === 'UNBIND' ? f.formsPath : f.sizesPath
    f.memory.fail('rename', event => event.to === destination)
    await assert.rejects(f.transport.requestFormBinding(f.ctx, request), /binding rejected/)
    assert.equal(f.events.find(event => event.event === f.contract.FORM_BINDING_ACK).payload.status, 'REJECTED',
      'all required registry files must persist before APPLIED')
    assert.deepEqual(f.redraws, [])
    assert.equal(f.tasks.length, 1, 'rejection refreshes the current view without claiming rollback')
    assert.equal(f.reader.projectFor('101'), 'target', 'REJECTED is unconfirmed, not a transactional rollback')
    assert.equal(f.reader.dimensionFor('101'), operation === 'UNBIND' ? 2 : 3)
    if (operation === 'BIND') assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {'101': 'target'}, 'a partial Form commit is not a successful request')
    if (operation === 'UNBIND') {
      assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {})
      assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {'101': 'target'})
    }
    assert.equal((await f.send(f.request(operation)))[0].payload.status, 'APPLIED')
    f.clean()
  }
  for (const extra of [null, undefined, {}, {bundleName: 'foreign.bundle'}, {moduleName: 'other'}, {abilityName: 'OtherAbility'},
    {formName: 'widget'}, {formId: '102'}, {dimension: 9}]) {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    const info = extra === null || extra === undefined || Object.keys(extra).length === 0 ? extra : f.info('101', extra)
    f.provider.getPublishedRunningFormInfoById = async id => { f.lookups.push(id); return info }
    const before = [f.disk.get(f.formsPath), f.disk.get(f.sizesPath)]
    await assert.rejects(f.transport.requestFormBinding(f.ctx, f.request()), /binding rejected/)
    assert.equal(f.lookups.length, 1, 'a successful foreign or invalid lookup rejects immediately without Main preflight or retry')
    assert.equal((await f.send(f.request()))[0].payload.status, 'REJECTED')
    assert.equal(f.lookups.length, 2)
    assert.equal(f.timers.size, 0)
    assert.deepEqual([f.disk.get(f.formsPath), f.disk.get(f.sizesPath)], before,
      'BIND ownership and dimension validation precede either registry mutation')
    assert.equal(f.memory.trace.filter(event => event.op === 'write').length, 0)
    f.clean()
  }
  {
    const f = bindingFixture(); f.seed({}, {}); await f.start()
    const malformed = [f.request('BIND', {formId: 'form-1'}), f.request('BIND', {projectId: '../target'}),
      f.request('BIND', {extra: true}), f.request('SET_DIMENSION', {dimension: 9}),
      f.request('UNBIND', {projectId: 'target'}), '{', 'x'.repeat(2049)]
    for (const request of malformed) assert.deepEqual(await f.send(request), [])
    assert.deepEqual(await f.send(f.request(), 'foreign.bundle'), [])
    assert.equal(f.lookups.length, 0)
    assert.equal((await f.send(f.request('BIND', {projectId: 'missing'})))[0].payload.status, 'REJECTED')
    assert.equal((await f.send(f.request('SET_DIMENSION')))[0].payload.status, 'REJECTED', 'an unbound card cannot be sized')
    assert.equal(f.memory.trace.filter(event => event.op === 'write').length, 0)
    f.clean()
  }
  {
    const f = bindingFixture(); f.seed({}, {}); f.dropRequests(true)
    const request = f.request(), pending = f.transport.requestFormBinding(f.ctx, request)
    let settled = false
    const timeout = assert.rejects(pending, /acknowledgement timed out/).then(() => { settled = true })
    await f.settle()
    for (const [payload, bundle] of [
      [{requestId: request.requestId, status: 'APPLIED'}, 'foreign.bundle'],
      [{requestId: 'another-request', status: 'APPLIED'}, f.ctx.applicationInfo.name],
      [{requestId: request.requestId, status: 'APPLIED', extra: true}, f.ctx.applicationInfo.name],
      [{requestId: request.requestId, status: 'UNKNOWN'}, f.ctx.applicationInfo.name],
      ['{', f.ctx.applicationInfo.name], ['x'.repeat(1025), f.ctx.applicationInfo.name]
    ]) f.emit(f.contract.FORM_BINDING_ACK, payload, bundle)
    await f.settle()
    assert.equal(settled, false, 'untrusted or mismatched ACKs cannot settle the request')
    assert.equal(f.reader.projectFor('101'), '')
    assert.equal(f.tasks.length, 0, 'Main must not refresh as though a request were applied')
    assert.equal(f.lookups.length, 0, 'Main transport never performs an ownership preflight lookup')
    const sends = f.events.length
    f.fire(250); await f.settle()
    assert.equal(f.events.length, sends + 1)
    assert.deepEqual(f.events.at(-1).payload, request, 'retry preserves the request ID and payload')
    f.fire(6000); await timeout
    assert.equal(f.tasks.length, 1, 'timeout performs a best-effort asynchronous registry refresh')
    assert.equal(f.reader.projectFor('101'), '')
    assert.equal(f.tasks[0].args[1].formsStatToken, null)
    assert.equal(f.tasks[0].args[1].formSizesStatToken, null)
    assert.equal(f.timers.size, 0)
    assert.equal(f.subscriptions.size, 0)
    assert.equal(f.memory.trace.filter(event => ['write', 'rename', 'unlink'].includes(event.op)).length, 0)
    f.clean()
  }
  {
    const f = bindingFixture(); f.seed({}, {}); f.dropRequests(true); f.provider.infos = []
    const publisher = f.load('LiveWidgetPublish')
    f.bindings.boundProject = () => assert.fail('bindLiveForm must not postcheck boundProject after APPLIED')
    for (const [id, projectId] of [['form-1', 'target'], ['101', '../target']]) {
      await assert.rejects(publisher.bindLiveForm(id, projectId))
    }
    assert.equal(f.events.length, 0, 'invalid bind inputs are rejected locally before event transport')
    assert.equal(f.tasks.length, 0)
    assert.equal(f.subscriptions.size, 0)
    const pending = publisher.bindLiveForm('101', 'target')
    assert(pending instanceof Promise)
    await f.settle()
    assert.equal(f.lookups.length, 0, 'bindLiveForm and transport delegate ownership validation to Form')
    assert.equal(f.tasks.length, 0, 'bindLiveForm does not preflight the registry')
    const requests = f.events.filter(event => event.event === f.contract.FORM_BINDING_REQUEST)
    assert.equal(requests.length, 1)
    assert.deepEqual({...requests[0].payload, requestId: 'generated'},
      {requestId: 'generated', operation: 'BIND', formId: '101', projectId: 'target'})
    f.emit(f.contract.FORM_BINDING_ACK, {requestId: requests[0].payload.requestId, status: 'APPLIED'})
    assert.equal(await pending, undefined, 'APPLIED retains the Promise<void> API without requiring registry membership')
    assert.equal(f.tasks.length, 1, 'APPLIED still refreshes the current card status exactly once')
    assert.equal(f.reader.projectFor('101'), '')
    assert.equal(f.lookups.length, 0)
    assert.equal(f.memory.trace.filter(event => event.op === 'write').length, 0)
    f.clean()
  }
  for (const mode of ['rejected', 'readback-error', 'lost-ack', 'publish-error', 'reload-error']) {
    const f = bindingFixture(); f.seed({}, {})
    const request = f.request()
    if (mode === 'lost-ack') { await f.start(); f.dropAcks(true) }
    else f.dropRequests(true)
    const failure = Error(mode)
    if (mode === 'publish-error') f.publishFailure(failure)
    if (mode === 'reload-error') f.provider.reloadError = failure
    const pending = f.transport.requestFormBinding(f.ctx, request)
    const rejected = assert.rejects(pending, error => {
      if (mode === 'readback-error') {
        assert(error instanceof f.transport.FormBindingRefreshError)
        assert.equal(error.message, 'Form binding applied, but current card status could not be refreshed')
      } else {
        assert(!(error instanceof f.transport.FormBindingRefreshError), 'unconfirmed outcomes must not be classified as applied')
        if (mode === 'rejected') assert.match(error.message, /binding rejected/)
        else if (mode === 'lost-ack') assert.match(error.message, /timed out/)
        else assert.strictEqual(error, failure)
      }
      return true
    })
    await f.settle()
    if (mode === 'rejected' || mode === 'readback-error') {
      if (mode === 'readback-error') f.plans.push({error: failure})
      const sent = f.events.find(event => event.event === f.contract.FORM_BINDING_REQUEST).payload
      f.emit(f.contract.FORM_BINDING_ACK, {requestId: sent.requestId, status: mode === 'rejected' ? 'REJECTED' : 'APPLIED'})
    }
    if (mode === 'lost-ack') {
      assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {'101': 'target'}, 'Form may have applied before ACK loss')
      assert.equal(f.reader.projectFor('101'), '', 'Main still waits for acknowledgement, not event publication')
      f.fire(6000)
    }
    await rejected
    assert.equal(f.reader.projectFor('101'), mode === 'lost-ack' ? 'target' : '',
      'failure refresh reflects persisted state without turning an unconfirmed request into success')
    if (mode !== 'lost-ack') assert.equal(f.memory.trace.filter(event => event.op === 'write').length, 0)
    assert.equal(f.tasks.length, 1, 'rejection, timeout and transport errors perform bounded asynchronous readback')
    if (mode === 'lost-ack') {
      assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'target', 'timeout refresh already discovers the persisted external change')
    }
    f.clean()
  }
  for (const status of ['APPLIED', 'REJECTED']) for (const refresh of ['failed', 'timed-out']) {
    const f = bindingFixture(); f.seed(); f.dropRequests(true)
    f.plans.push(refresh === 'failed' ? {error: Error('refresh unavailable')} : {hold: true})
    const request = f.request(), pending = f.transport.requestFormBinding(f.ctx, request)
    const rejected = assert.rejects(pending, error => {
      assert(error instanceof Error)
      assert.equal(error instanceof f.transport.FormBindingRefreshError, status === 'APPLIED',
        'only APPLIED followed by a failed or timed-out refresh has the applied classification')
      assert.equal(error.message, status === 'APPLIED' ?
        'Form binding applied, but current card status could not be refreshed' : 'Form binding rejected')
      return true
    })
    await f.settle()
    f.emit(f.contract.FORM_BINDING_ACK, {requestId: request.requestId, status})
    await f.settle()
    assert.equal(f.tasks.length, 1)
    if (refresh === 'timed-out') {
      assert.equal(f.subscriptions.size, 0, 'receipt subscription is closed before best-effort refresh')
      assert.equal(f.timers.size, 1, 'best-effort refresh has its own bounded timeout')
      f.fire(6000)
    }
    await rejected
    assert.equal(f.reader.projectFor('101'), '', 'failed refresh cannot fabricate a confirmed binding')
    assert.equal(f.timers.size, 0)
    if (refresh === 'timed-out') {
      f.tasks[0].finish()
      await f.settle()
      assert.equal(f.reader.projectFor('101'), 'target', 'a late read may update the view but cannot change the rejected outcome')
    }
    assert.equal(f.memory.trace.filter(event => event.op === 'write').length, 0)
    f.clean()
  }
  {
    const f = bindingFixture(); f.seed({}, {}); await f.start(); f.provider.infos = []
    const publisher = f.load('LiveWidgetPublish')
    let creationWant
    f.provider.isRequestPublishFormSupported = async () => true
    f.provider.requestPublishForm = async (want, binding) => {
      creationWant = structuredClone(want)
      assert.equal(want.bundleName, f.ctx.applicationInfo.name)
      assert.equal(want.abilityName, 'VeraFormAbility')
      assert.equal(want.parameters.projectId, 'target')
      assert.equal(want.parameters['ohos.extra.param.key.form_name'], 'live')
      assert.equal(binding.projectId, 'target')
      assert.equal(f.reader.projectFor('101'), '')
      return '101'
    }
    assert.equal(await publisher.publishLiveWidget('target'), publisher.WIDGET_ADDED)
    assert.deepEqual(f.lookups, [], 'publication must not wait for the new card to enter the running list')
    assert.deepEqual(f.events, [], 'requestPublishForm success must not send a second BIND request')
    assert.equal(f.tasks.length, 0, 'publication does not query Main binding status')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {}, 'Main publication must leave binding writes to onAddForm')
    const {FormBindings: FormProcessBindings} = load('FormBindings', {'@kit.CoreFileKit': {fileIo: f.api}}, new Map())
    const formReader = new FormProcessBindings(); formReader.initForm(f.ctx)
    const added = []
    const Ability = f.load('../formability/VeraFormAbility', {
      '@kit.FormKit': {FormExtensionAbility: class {}},
      '../vera/ProjectStore': {store: {getProject: id => id === 'target' ? {id} : null}},
      '../vera/FormUpdater': {},
      '../vera/FormBindings': {formBindings: formReader},
      '../vera/LiveFormService': {liveBinding: (projectId, formId) => ({projectId, formId})},
      '../runtime/trace/StageTrace': {StateLifecycleDiag: {emit() {}}},
      '../vera/FormBindingReceiver': {FormBindingReceiver: class {added(id) { added.push(id) }}},
      '../vera/FormBindingWriter': f.writer,
      '../vera/FormBindingIo': f.load('FormBindingIo')
    }).default
    const ability = new Ability(); ability.context = f.ctx; ability.init = () => {}
    creationWant.parameters['ohos.extra.param.key.form_identity'] = '101'
    assert.deepEqual(ability.onAddForm(creationWant), {projectId: 'target', formId: '101'})
    assert.deepEqual(added, ['101'])
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {'101': 'target'}, 'actual onAddForm persists the requested project')
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {'101': 2}, 'actual onAddForm persists the creation dimension')
    assert.equal(f.memory.trace.filter(event => event.op === 'rename').length, 2, 'onAddForm uses the real atomic registry writer')
    assert.deepEqual(f.lookups, [])
    assert.deepEqual(f.events, [])
    assert.equal(f.reader.projectFor('101'), '', 'a missing running-list entry does not invalidate successful creation')
    f.provider.isRequestPublishFormSupported = async () => false
    let manager = 0
    f.provider.openFormManager = want => { manager++; assert.equal(want.parameters.projectId, 'other') }
    assert.match(await publisher.publishLiveWidget('other'), /launcher opened its widget list/)
    assert.equal(manager, 1)
    assert.deepEqual(JSON.parse(f.disk.get(f.registry + '/form-offer.json')).projectId, 'other')
    for (const method of ['isRequestPublishFormSupported', 'requestPublishForm']) {
      for (const asynchronous of [false, true]) {
        const previous = f.provider[method], failure = Object.assign(Error(method), {code: 16500050})
        f.provider.isRequestPublishFormSupported = async () => true
        f.provider[method] = () => { if (asynchronous) return Promise.reject(failure); throw failure }
        await assert.rejects(publisher.publishLiveWidget('target'), error => error === failure)
        f.provider[method] = previous
      }
    }
    f.provider.isRequestPublishFormSupported = async () => false
    const failure = Error('open manager')
    f.provider.openFormManager = () => { throw failure }
    await assert.rejects(publisher.publishLiveWidget('target'), error => error === failure)
    f.clean()
  }
}

async function updaterChecks(version, saved) {
  function fixture(count = 1) {
    const entries = Object.fromEntries(Array.from({length: count}, (_, i) => [String(101 + i), {projectId: 'target', dimension: 2}]))
    const f = {entries, latest: {...version}, refreshes: 0, loads: 0, sent: [],
      loadState: async () => saved, send: async () => {}}
    const cached = {
      formsFor: projectId => Object.keys(entries).filter(id => entries[id].projectId === projectId),
      projectFor: id => entries[id]?.projectId || '', dimensionFor: id => entries[id]?.dimension || 2
    }
    f.updater = load('FormUpdater', {
      './FormBindings': {formBindings: cached, async refreshFormBindings(given) {
        assert.strictEqual(given, context); f.refreshes++
      }},
      './ProjectStore': {STATE_MAX_BYTES: load('ProjectStore').STATE_MAX_BYTES, store: {
        getProject: id => id === 'target' ? {id, createdAt: 1, name: 'Counter', icon: ''} : null,
        getLatestVersion: () => f.latest, runtimeFlags: () => store.runtimeFlags(),
        async loadState(...args) { f.loads++; return f.loadState(...args) }
      }},
      './LiveFormService': {liveBinding() { assert.fail('Main must use the actual mainLiveBinding') }},
      '@kit.FormKit': {formBindingData: {createFormBindingData: value => value}, formProvider: {
        getPublishedRunningFormInfos: async () => Object.keys(entries).map(formId => ({formId, formName: 'live'})),
        async updateForm(id, data) { f.sent.push({id, data}); await f.send(id, data) }
      }}
    }, new Map())
    return f
  }
  for (const count of [1, 4]) for (const method of ['refreshProjectCards', 'refreshForms']) {
    const f = fixture(count)
    if (method === 'refreshProjectCards') await f.updater.refreshProjectCards('target', '', true)
    else await f.updater.refreshForms()
    assert.equal(f.refreshes, 1, method + ' refreshes the registry once regardless of card count')
    assert.equal(f.loads, count)
    assert.deepEqual(f.sent.map(item => item.id), Object.keys(f.entries))
    assert(f.sent.every(item => item.data.live && item.data.projectId === 'target'))
  }
  for (const formId of ['', '101']) {
    const f = fixture(), data = await f.updater.mainLiveBinding('target', formId)
    assert.equal(f.refreshes, 0, 'mainLiveBinding never refreshes, including initial publication without a form identity')
    assert.equal(f.loads, 1)
    assert(data.live); assert.equal(data.formId, formId)
    assert.equal(f.sent.length, 0)
  }
  const mutations = {
    binding: f => { f.entries['101'].projectId = 'other' },
    dimension: f => { f.entries['101'].dimension = 4 },
    version: f => { f.latest = {...f.latest, id: f.latest.id + '-new'} }
  }
  for (const [mode, mutate] of Object.entries(mutations)) {
    const f = fixture()
    let release, entered
    const loading = new Promise(resolve => { entered = resolve })
    f.loadState = () => { entered(); return new Promise(resolve => { release = resolve }) }
    const pending = f.updater.refreshProjectCards('target', '', true)
    await loading
    assert.equal(f.sent.length, 0)
    mutate(f)
    release(saved)
    await pending
    assert.equal(f.refreshes, 1)
    assert.equal(f.sent.length, 0, mode + ' cache update during loadState prevents a stale send')
  }
  for (const [mode, mutate] of Object.entries(mutations)) {
    const f = fixture()
    let release, entered
    const sending = new Promise(resolve => { entered = resolve }), held = new Promise(resolve => { release = resolve })
    f.send = async () => { entered(); await held }
    const first = f.updater.refreshProjectCards('target', '', true)
    await sending
    const second = f.updater.refreshProjectCards('target', '', true)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(f.loads, 2, 'the second frame is rendered while publication waits')
    assert.equal(f.sent.length, 1, 'publication remains queued behind the in-flight send')
    mutate(f)
    release()
    await Promise.all([first, second])
    assert.equal(f.refreshes, 2, 'each refresh entry reads the registry only once')
    assert.equal(f.sent.length, 1, mode + ' cache update invalidates an already rendered queued frame')
  }
}

const project = store.createProject('Counter','🔢')
const source = fs.readFileSync(path.join(__dirname,'examples/widget-counter.vera'),'utf8')
;(async () => {
const version = await store.createVersion(project.id,source,loadVera('VeraCompiler').compileVeraSource(source).vbc2,'Counter')
bind('101',project.id); bind('102',project.id)
assert.deepEqual(formBindings.formsFor(project.id), ['101','102'])
const {FormBindings} = load('FormBindings'), other = new FormBindings(); other.initForm(context)
assert.equal(other.projectFor('101'), project.id)
const service = load('LiveFormService'), {veraStateStamp} = load('VeraStateStamp')
const absent = await readOnly(() => service.liveFrame(project.id))
assert(!absent.live); assert.equal(absent.status, 'Open app to initialize state')
assert.equal(await store.loadState(project.id,version.id,veraStateStamp(version.vbc2)), '')
const {WidgetSession} = loadVera('VeraLiveWidget')
appCommit(project.id, version, new WidgetSession(version.vbc2,version.id,'').encodedState())
const initial = await readOnly(() => service.liveFrame(project.id))
assert(initial.live)
const tap = async (token, value) => readOnly(() => service.liveFormTap('101', JSON.stringify({action:'message',handler:'change',token,value})))
const updated = await tap(initial.token,1)
assert(updated.live); assert.equal(updated.formId,'101'); assert.equal(updated.token,initial.token)
assert.equal(updated.status, 'Open app to interact; widget actions unavailable')
const saved = await store.loadState(project.id,version.id,veraStateStamp(version.vbc2))
const stale = await tap('stale-token',1)
assert.equal(stale.status, updated.status)
assert.equal(await store.loadState(project.id,version.id,veraStateStamp(version.vbc2)),saved)
const forged = await tap(updated.token,999)
assert.equal(forged.status, updated.status)
// A refused tap gives back the seq of the frame the card showed: the card is not drawn again, so a touched Motion does not play.
const refused = await readOnly(() => service.liveFormTap('101', JSON.stringify({handler:'change',token:updated.token,seq:'shown-seq',value:999})))
assert.equal(refused.status, updated.status); assert.equal(refused.seq, 'shown-seq'); assert.equal(refused.token, updated.token)
assert.equal(await store.loadState(project.id,version.id,veraStateStamp(version.vbc2)),saved)
assert.equal(store.listVersions(project.id).length,1)
assert(![...disk.keys()].some(file=>file.endsWith('.tmp')))
assert.equal((await readOnly(() => service.liveBinding(project.id,'102'))).token, updated.token)
const second = await readOnly(() => service.liveFormTap('102', JSON.stringify({handler:'change',token:updated.token,value:-1})))
assert.equal(second.token,updated.token)
assert.equal(second.status, updated.status)
assert.equal((await tap(updated.token,1)).status, updated.status)
assert.equal(await store.loadState(project.id,version.id,veraStateStamp(version.vbc2)),saved)
// Additive refinement publishes saved state before the new version is discoverable.
const nextSource = source + '\nfunction widgetHelper(): number { return 1; }'
const nextCode = loadVera('VeraCompiler').compileVeraSource(nextSource).vbc2
const carried = await store.loadState(project.id,version.id,veraStateStamp(version.vbc2))
const publishing = store.createVersion(project.id,nextSource,nextCode,'Make widget','','','','','',null,carried,veraStateStamp(nextCode))
assert(publishing instanceof Promise)
assert.equal(store.getLatestVersion(project.id).id, version.id)
const nextVersion = await publishing
assert.equal(await store.loadState(project.id,nextVersion.id,veraStateStamp(nextCode)),carried)
assert.equal(await store.loadState(project.id,version.id,veraStateStamp(version.vbc2)),carried)
bind('101','missing-project')
assert.equal(service.liveFrame(formBindings.projectFor('101')).title,'App removed')
bind('101',project.id)
assert.equal(service.liveBinding(project.id,'101').formId,'101')
assert.equal(formBindings.dimensionFor('102'), 2, 'a card that never said its size is 2x2')
size('102', 4); assert.equal(other.dimensionFor('102'), 4, 'the size is shared with the other process')
assert.equal(service.liveBinding(project.id, '102').dimension, 4, 'and the card is fitted to it')
assert.throws(() => size('102', 9), /Invalid form dimension/)
assert.equal(formBindings.dimensionFor('102'), 4, 'an invalid size cannot overwrite the persisted dimension')
size('102', 3)
unbind('101'); assert.equal(formBindings.projectFor('101'),''); assert.equal(formBindings.projectFor('102'),project.id); assert.equal(formBindings.dimensionFor('101'), 2, 'a removed card forgets its size')
assert.equal(service.liveBinding('', '999').formId, '999')
const {refreshLedger} = load('FormBindings'); refreshLedger.init('/fixture')
const dailySource = fs.readFileSync(path.join(__dirname,'examples/widget-daily.vera'),'utf8')
const daily = store.createProject('Daily','📅')
const dailyVersion = await store.createVersion(daily.id,dailySource,loadVera('VeraCompiler').compileVeraSource(dailySource).vbc2,'Daily')
const dailyStamp = veraStateStamp(dailyVersion.vbc2)
bind('201',daily.id); bind('202',daily.id)
const withFields = (count, day) => { const s = JSON.parse(new WidgetSession(dailyVersion.vbc2,'x','').encodedState())
  for (const [name, value] of s[2]) { if (name === 'count') value[1] = count; if (name === 'day' && day !== null) value[1] = day }
  return JSON.stringify(s) }
const countOf = async () => JSON.parse(await store.loadState(daily.id,dailyVersion.id,dailyStamp))[2].find(f => f[0] === 'count')[1][1]
appCommit(daily.id,dailyVersion,withFields(5, 1))
const T = 1_800_000_000_000, period = 15 * 60_000
const first = await readOnly(() => service.liveFormRefresh('201', T))
assert.equal(first.ran, false); assert.equal(await countOf(), 5, 'Form cannot reset yesterday\'s state'); assert.equal(first.binding.formId, '201')
appCommit(daily.id,dailyVersion,withFields(3, null), 2)
assert(!(await readOnly(() => service.liveFormRefresh('202', T + 60_000))).ran)
const later = await readOnly(() => service.liveFormRefresh('202', T + period))
assert.equal(later.ran, false); assert.equal(await countOf(), 3, 'Form only redraws the app commit')
assert(!(await readOnly(() => service.liveFormRefresh('102', T))).ran)
const liveSource = fs.readFileSync(path.join(__dirname,'examples/widget-source.vera'),'utf8')
const live = store.createProject('IMOEX','📈')
const liveVersion = await store.createVersion(live.id,liveSource,loadVera('VeraCompiler').compileVeraSource(liveSource).vbc2,'IMOEX')
bind('301',live.id)
const liveSeed = new WidgetSession(liveVersion.vbc2,'x','').encodedState()
appCommit(live.id,liveVersion,liveSeed)
const asked = []
const fetched = await readOnly(() => service.liveFormRefresh('301', T, async params => { asked.push(Object.fromEntries(params)); assert.fail('Form must not fetch') }))
assert.equal(fetched.ran, false); assert.equal(asked.length, 0)
assert(fetched.binding.live)
assert.equal(await store.loadState(live.id,liveVersion.id,veraStateStamp(liveVersion.vbc2)),liveSeed)
let failedFetches = 0
const failed = await readOnly(() => service.liveFormRefresh('301', T + period, async () => { failedFetches++; throw Error('HTTP 503') }))
assert.equal(failed.ran, false); assert.equal(failedFetches, 0)
assert.deepEqual(failed.binding.nodes, fetched.binding.nodes)
appCommit(live.id,liveVersion,liveSeed, 2)
const shown = await readOnly(() => service.liveBinding(live.id))
const button = JSON.stringify(shown.nodes).includes('"refresh"')
assert(button, 'the widget has its Refresh button')
let tappedFetches = 0
const tapped = await readOnly(() => service.liveFormTap('301', JSON.stringify({handler: 'refresh', token: shown.token, seq:'refresh-seq', value: 0}),
  async () => { tappedFetches++; assert.fail('Form tap must not fetch') }))
assert.equal(tappedFetches, 0); assert.equal(tapped.status, updated.status)
assert.deepEqual(tapped.nodes, shown.nodes)
assert.equal(tapped.seq, 'refresh-seq'); assert.equal(shown.seq, '')
assert.equal(await store.loadState(live.id,liveVersion.id,veraStateStamp(liveVersion.vbc2)),liveSeed)
{
  const fresh = new WidgetSession(liveVersion.vbc2,'x','').encodedState()
  appCommit(live.id,liveVersion,fresh, 3)
  const shown = await readOnly(() => service.liveFrame(live.id))
  const appState = JSON.parse(fresh); for (const f of appState[2]) if (f[0] === 'lastCall') f[1][1] = 42
  appCommit(live.id,liveVersion,JSON.stringify(appState), 4)
  let calls = 0
  const refused = await readOnly(() => service.liveFormTap('301', JSON.stringify({handler: 'refresh', token: shown.token, value: 0}), async () => {
    calls++; assert.fail('Form must not start a fetch or merge its result') }))
  const after = JSON.parse(await store.loadState(live.id,liveVersion.id,veraStateStamp(liveVersion.vbc2)))[2]
  assert.equal(calls, 0); assert.equal(refused.status, updated.status)
  assert.equal(after.find(f => f[0] === 'lastCall')[1][1], 42, 'the app commit after the shown frame is kept')
  assert.equal(after.find(f => f[0] === 'value')[1][1], JSON.parse(fresh)[2].find(f => f[0] === 'value')[1][1])
}
{
  bind('302', live.id)
  let fetches = 0
  const slow = async () => { fetches++; assert.fail('Concurrent Form refresh must not fetch') }
  const at = T + 5 * period
  const [a, b] = await readOnly(() => Promise.all([service.liveFormRefresh('301', at, slow), service.liveFormRefresh('302', at, slow)]))
  assert.equal(fetches, 0); assert.equal([a.ran, b.ran].filter(Boolean).length, 0)
  assert.equal(a.binding.token, b.binding.token)
  assert.deepEqual(a.binding.nodes, b.binding.nodes)
}
const mainOffers = new FormBindings(); mainOffers.init('/fixture')
await mainOffers.offer(project.id, T)
assert.equal(other.takeOffer(T + 30_000), project.id)
assert.equal(formBindings.takeOffer(T + 31_000), '')
const restartedForm = new FormBindings(); restartedForm.initForm(context)
assert.equal(restartedForm.takeOffer(T + 32_000), '', 'consumption survives a Form restart')
await mainOffers.offer(project.id, T + 1)
assert.equal(formBindings.takeOffer(T + 6 * 60_000), '')
await assert.rejects(formBindings.offer(project.id), /Invalid Main form offer/)
assert.throws(() => mainOffers.takeOffer(), /Only the Form/)
await bindingChecks()
await updaterChecks(version, saved)
console.log('PASS live forms: async registry reads, independent tokens, fail-closed validation, in-memory pruning, Form writer persistence, authenticated request/acknowledgement, bounded registration retries, receipt deadlines, coalesced duplicates, lifecycle invalidation, applied refresh classification, publication/onAddForm ownership, committed read-only rendering and refused interaction')
})().catch(e => { console.error(e); process.exit(1) })
