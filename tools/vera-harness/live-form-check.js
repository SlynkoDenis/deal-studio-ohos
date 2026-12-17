// Actual form service and stores, with only filesystem/platform boundaries mocked.
const assert = require('node:assert/strict')
const fs = require('node:fs'), path = require('node:path')
const ts = require(process.env.VERA_TYPESCRIPT_PATH || 'typescript')
const { loadVera, sourceRoot } = require('./source-loader')
const compiledCache = new Map()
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
  let source = fs.readFileSync(file, 'utf8').replace(/^@Concurrent\s*$/gm, '')
  source += overrides.__sourceProbes?.[path.basename(name)] || ''
  const cacheKey = file + '\0' + source
  let compiled = compiledCache.get(cacheKey)
  if (compiled === undefined) {
    compiled = ts.transpileModule(source, { fileName: file.replace(/\.ets$/, '.ts'),
      compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }, reportDiagnostics: true })
    assert.deepEqual((compiled.diagnostics || []).filter(d => d.category === ts.DiagnosticCategory.Error), [])
    compiledCache.set(cacheKey, compiled)
  }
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
    './FormUpdater': {prepareInitialLiveBinding: async projectId => ({projectId})}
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
  {
    const f = bindingFixture(); f.seed()
    const removed = [], before = [f.disk.get(f.formsPath), f.disk.get(f.sizesPath)]
    f.bindings.setFormRemoved(id => {
      removed.push({id, forms: f.disk.get(f.formsPath), sizes: f.disk.get(f.sizesPath)})
    })
    assert.throws(() => f.writer.unbindForm(f.ctx, 'bad-id'), /Invalid form ID/)
    assert.throws(() => f.writer.unbindForm({...f.ctx, filesDir: 'relative'}, '101'), /Invalid form registry directory/)
    f.writer.bindForm(f.ctx, '101', 'target', 2)
    f.writer.setFormDimension(f.ctx, '101', 2)
    assert.deepEqual(removed, [], 'invalid removals and non-removal writes never notify')
    f.memory.fail('stat', event => event.path === f.formsPath)
    assert.throws(() => f.writer.unbindForm(f.ctx, '101'), /injected native error/)
    assert.deepEqual(removed, [{id: '101', forms: before[0], sizes: before[1]}],
      'real removal notification precedes even a failed registry read')
    assert.deepEqual([f.disk.get(f.formsPath), f.disk.get(f.sizesPath)], before)
    f.writer.unbindForm(f.ctx, '101')
    assert.deepEqual(removed[1], removed[0], 'successful removal notifies before either registry changes')
    assert.deepEqual(JSON.parse(f.disk.get(f.formsPath)), {})
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {})
    f.writer.unbindForm(f.ctx, '101')
    assert.deepEqual(removed[2], {id: '101', forms: '{}', sizes: '{}'}, 'a no-op unbind still fences older work')
    f.clean()
  }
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
    const f = bindingFixture(); f.seed()
    assert.equal(await f.bindings.boundProject(f.ctx, '101'), 'target')
    const infos = f.provider.infos
    let release
    f.provider.getPublishedRunningFormInfos = () => new Promise(resolve => { release = () => resolve(infos) })
    const pending = f.bindings.boundProject(f.ctx, '101')
    await f.settle()
    try { f.writer.bindForm(f.ctx, '101', 'other', 4) }
    finally { release() }
    assert.equal(await pending, 'other', 'a rebind during the Form manager wait must be visible to Main')
    assert.equal(f.reader.dimensionFor('101'), 4)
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
    assert.deepEqual(f.reader.runningIds(), ['101', '102', '103', '107'])
    assert.deepEqual(f.reader.liveIds(), ['101', '102', '103'])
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
    const f = bindingFixture(); f.seed()
    const calls = [], dimensionFor = id => JSON.parse(f.disk.get(f.sizesPath))[id]
    let failWrite = false, finishPublish
    const Ability = f.load('../formability/VeraFormAbility', {
      '@kit.FormKit': {FormExtensionAbility: class {}, formProvider: {
        async updateForm(id, binding) {
          calls.push(['publish', id, binding.subtype])
          if (binding.subtype === 2) await new Promise((_, reject) => { finishPublish = reject })
        }
      }},
      '../vera/ProjectStore': {},
      '../vera/FormUpdater': {},
      '../vera/FormBindings': {formBindings: {projectFor: () => 'target', dimensionFor}},
       '../vera/LiveFormService': {formRenderNow: () => 10000, withinFormRenderBudget: () => true,
        async strictFormRefresh(id) { return {publish: true, binding: {subtype: dimensionFor(id)}, current: () => true} }},
      '../runtime/trace/StageTrace': {},
      '../vera/FormBindingWriter': {setFormDimension(context, id, dimension) {
        calls.push(['persist', id, dimension])
        if (failWrite) throw Error('registry write failed')
        f.writer.setFormDimension(context, id, dimension)
      }}
    }).default
    const ability = new Ability(); ability.context = f.ctx
    const resized = ability.bindingReceiver.resized.bind(ability.bindingReceiver)
    ability.bindingReceiver.resized = id => { calls.push(['resized', id]); resized(id) }
    ability.init = () => calls.push(['init'])
    ability.onSizeChanged('101', 4, {})
    assert.deepEqual(calls, [['resized', '101'], ['init'], ['persist', '101', 4]],
      'onSizeChanged must synchronously invalidate pending lookups before persisting dimensions')
    await f.settle()
    assert.deepEqual(calls.at(-1), ['publish', '101', 4], 'resize publishes actions for the persisted size')
    calls.length = 0
    ability.onSizeChanged('101', 1, {})
    assert.deepEqual(calls, [['resized', '101'], ['init']],
      'onSizeChanged must ignore unsupported dimensions without persisting them')
    calls.length = 0
    ability.onSizeChanged('101', 2, {})
    ability.onSizeChanged('101', 3, {})
    await f.settle()
    assert.deepEqual(calls.filter(([op]) => op === 'publish'), [['publish', '101', 3]],
      'a pending redraw cannot publish after a newer resize')
    calls.length = 0
    ability.onSizeChanged('101', 2, {})
    await f.settle()
    ability.onSizeChanged('101', 4, {})
    await f.settle()
    assert.deepEqual(calls.filter(([op]) => op === 'publish'), [['publish', '101', 2]],
      'a newer resize waits for an update already submitted to the provider')
    finishPublish(Error('updateForm failed'))
    await f.settle()
    assert.deepEqual(calls.at(-1), ['publish', '101', 4], 'a failed delivery does not block the newer resize')
    calls.length = 0
    failWrite = true
    assert.doesNotThrow(() => ability.onSizeChanged('101', 4, {}))
    await f.settle()
    assert(!calls.some(([op]) => op === 'publish'), 'a failed resize write must not publish')
    f.clean()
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
    const added = [], removed = []
    const Ability = f.load('../formability/VeraFormAbility', {
      '@kit.FormKit': {FormExtensionAbility: class {}},
      '../vera/ProjectStore': {store: {getProject: id => id === 'target' ? {id} : null}},
      '../vera/FormUpdater': {},
      '../vera/FormBindings': {formBindings: formReader},
       '../vera/LiveFormService': {formRenderNow: () => 10000,
         liveBinding: (projectId, formId) => ({projectId, formId}),
        unboundLiveBinding: (formId, dimension) => ({projectId: '', formId, dimension})},
      '../runtime/trace/StageTrace': {StateLifecycleDiag: {emit() {}}},
      '../vera/FormBindingReceiver': {FormBindingReceiver: class {
        added(id) { added.push(id) }
        removed(id) { removed.push(id) }
      }},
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
    const launcherWant = structuredClone(creationWant), offerPath = f.registry + '/form-offer.json'
    delete launcherWant.parameters.projectId
    launcherWant.parameters['ohos.extra.param.key.form_dimension'] = 4
    f.memory.put(offerPath, '{')
    assert.deepEqual(ability.onAddForm(launcherWant), {projectId: '', formId: '101', dimension: 4})
    assert.equal(f.disk.get(offerPath), '{', 'a malformed offer is not consumed or replaced on add')
    f.put(f.formsPath, '{')
    const before = f.memory.trace.length
    assert.deepEqual(ability.onAddForm(creationWant), {projectId: '', formId: '101', dimension: 2})
    assert.doesNotThrow(() => ability.onRemoveForm('101'))
    assert.deepEqual(removed, ['101'], 'failed cleanup still invalidates the form lifetime')
    assert.equal(f.disk.get(f.formsPath), '{')
    assert.deepEqual(JSON.parse(f.disk.get(f.sizesPath)), {'101': 2})
    assert(!f.memory.trace.slice(before).some(event => ['write', 'rename'].includes(event.op)))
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
  function fixture(count = 1, {formProcess = false, timers = globalThis} = {}) {
    const entries = Object.fromEntries(Array.from({length: count}, (_, i) => [String(101 + i), {projectId: 'target', dimension: 2}]))
    const f = {entries, latest: {...version}, exists: true, projectIds: ['target'], registryChanged: () => {}, refreshing: async () => {},
      refreshes: 0, loads: 0, sent: [], cached: [], format: 'FORMAT2', revision: 1,
      hashes: 0, preparations: 0, builds: 0, buildDimensions: [], snapshot: undefined, loadKind: 'READY', now: 10000,
      clock: () => f.now, preparing: () => {}, building: () => {}, binding: () => {},
      loadState: async () => saved, send: async () => {}, built: () => {},
      cacheReads: [], cacheRead: async () => null,
      cacheWrite: async () => 'WRITTEN', cachePurge: async () => {}, cacheSweep: async () => {},
      cacheContext: async () => ({cacheDir: '/fixture/el1-cache'})}
    const cached = {
      runningIds: () => Object.keys(entries), liveIds: () => Object.keys(entries),
      formsFor: projectId => Object.keys(entries).filter(id => entries[id].projectId === projectId),
      projectFor: id => entries[id]?.projectId || '', dimensionFor: id => entries[id]?.dimension || 2
    }
    const {statePayloadBytes, statePayloadHash} = load('../runtime/StateFileFormat')
    const modules = new Map()
    let bindings = {formBindings: cached, setFormRegistryChanged(listener) { f.registryChanged = listener },
      setFormRemoved(listener) { f.formRemoved = listener },
      notifyFormRemoved(id) { if (f.formRemoved) f.formRemoved(id) },
      async refreshFormBindings(given) {
        assert.strictEqual(given, context); f.refreshes++
        await f.refreshing()
        f.registryChanged()
      }}
    if (formProcess) {
      const storage = require('./state-io-check').createWorkerFixture('/updater/files/vera')
      const ctx = {filesDir: '/updater/files', applicationInfo: {name: 'fixture.vera'}}
      const overrides = {'@kit.CoreFileKit': {fileIo: platformFilesystem(storage)},
        '@kit.ArkTS': {util: storage.util, taskpool: storage.taskpool}}
      const realBindings = load('FormBindings', overrides, modules)
      realBindings.formBindings.initForm(ctx)
      const writer = load('FormBindingWriter', overrides, modules)
      for (const [id, entry] of Object.entries(entries)) writer.bindForm(ctx, id, entry.projectId, entry.dimension)
      f.form = {...storage, ctx, writer, bindings: realBindings, frames: [],
        formsPath: ctx.filesDir + '/vera/forms.json', sizesPath: ctx.filesDir + '/vera/form-sizes.json'}
      bindings = {...realBindings,
        setFormRegistryChanged() { assert.fail('Form must not install a Main registryChanged hook') },
        refreshFormBindings() { assert.fail('Form must not refresh the Main registry') }}
    }
    const builder = load('../runtime/WidgetFrameBuilder', {}, modules)
    const overrides = {
      __sourceProbes: {
        FormUpdater: '\nexport function inspectRetries() { return {retries: Array.from(unavailableRetries.entries()), retryProjects: Array.from(retryProjects)} }',
        FormCardFrames: '\nexport function inspectFrames() { return {charged: chargedFrameMs, known: knownSources.size, prepared: preparedSources.size, stamps: residentSources.size, pending: pendingLivePrograms.size, identities: activeIdentities.size, heavy: Array.from(residentSources.values()).filter(p => p.prepared !== null || p.frames.size > 0).length, bytes: Array.from(residentSources.values()).reduce((sum, p) => sum + p.bytes, 0), byteLimit: INACTIVE_WIDGET_CACHE_BYTES, compact: Array.from(knownSources.values()).every(p => p.encoded === undefined) && Array.from(preparedSources.values()).every(p => p.source.encoded === undefined && p.program === undefined && p.prepared === undefined && p.frames === undefined) && Array.from(pendingLivePrograms.values()).every(p => p.vbc2 === undefined)} }',
        FormCardPublication: '\nexport function inspectPublications() { return {publications: cardPublications.size, requests: activeRequests.size} }'
      },
      '../runtime/WidgetFrameBuilder': {...builder,
        prepareWidgetFrame(program, encoded, metadata, digestOf, limits) {
          f.preparations++
          f.preparing(builder)
          return builder.prepareWidgetFrame(program, encoded, metadata, payload => {
            f.hashes++
            return digestOf(payload)
          }, limits)
        },
        buildWidgetFrame(...args) {
          f.builds++
          f.buildDimensions.push(args[1])
          f.building(args[1], builder)
          const frame = builder.buildWidgetFrame(...args)
          f.built(frame)
          return frame
        }
      },
      './FormBindings': bindings,
      './ProjectStore': {STATE_MAX_BYTES: load('ProjectStore').STATE_MAX_BYTES, store: {
        getProject: id => f.projectIds.includes(id) && f.exists ? {id, createdAt: 1, name: 'Counter', icon: ''} : null,
        getLatestVersion: () => f.latest, runtimeFlags: () => store.runtimeFlags(),
        stateRoot: () => store.stateRoot()
      }},
      '../runtime/WidgetStateReader': {WidgetStateReader: class {
        async readCommitted(appId, stamp) {
          f.loads++
           const encodedState = await f.loadState(appId, stamp)
           if (f.loadKind !== 'READY') return {kind: f.loadKind}
           if (encodedState === undefined) return {kind: 'ABSENT'}
          const payload = statePayloadBytes(encodedState)
          return {kind: 'READY', format: f.format, source: 'MAIN', stamp, encodedState, matchingStamp: true,
            recovered: false, header: f.format === 'LEGACY' ? undefined :
              {format: 2, appId, schemaVersion: 1, vmGeneration: 1, revision: f.revision,
                payloadLength: payload.byteLength, payloadHash: statePayloadHash(stamp, payload)}}
        }
      }},
       '../runtime/WidgetSnapshotStore': {WidgetSnapshotStore: class {
         async read(appId, dimension) {
           f.cacheReads.push({appId, dimension})
           return f.cacheRead(appId, dimension)
         }
         async writeAfterDelivery(appId, frame, successfulDeliveries) {
          f.cached.push({appId, frame: structuredClone(frame), successfulDeliveries})
          return f.cacheWrite()
        }
        async purge(...args) { return f.cachePurge(...args) }
        async sweep(...args) { return f.cacheSweep(...args) }
      }},
      '@kit.AbilityKit': {application: {
        createModuleContext: async () => f.cacheContext()
      }, contextConstant: {AreaMode: {EL1: 0}}},
      './LiveFormService': {FORM_RENDER_BUDGET_MS: 2000, formRenderNow: () => f.clock(), async strictFormRefresh(formId) {
        assert(formProcess, 'Main must use the actual prepareInitialLiveBinding')
        const binding = {live: true, projectId: bindings.formBindings.projectFor(formId), formId, frame: f.form.frames.length + 1}
        f.form.frames.push(binding)
        return {publish: true, binding}
      }},
      '@kit.BasicServicesKit': {systemDateTime: {TimeType: {STARTUP: 0}, getUptime: () => f.clock()}},
      '@kit.FormKit': {formBindingData: {createFormBindingData(value) { f.binding(value); return value }}, formProvider: {
        getPublishedRunningFormInfos: async () => Object.keys(entries).map(formId => ({formId, formName: 'live'})),
        async updateForm(id, data) { f.sent.push({id, data}); await f.send(id, data) }
      }}
    }
    f.updater = load('FormUpdater', overrides, modules, timers)
    const {inspectFrames} = load('FormCardFrames', overrides, modules, timers)
    const {inspectPublications} = load('FormCardPublication', overrides, modules, timers)
    f.updater.inspectCaches = () => ({...f.updater.inspectRetries(), ...inspectFrames(), ...inspectPublications()})
    if (!formProcess) f.updater.configureCardRefreshCommittedReader(() => f.snapshot)
    return f
  }
  const actorState = (format, encoded = saved, revision = format === 'LEGACY' ? 0 : 1) => ({
    format,
    identity: {appId: 'target/' + version.id, stamp: loadVera('VeraStateStamp').veraStateStamp(version.vbc2)},
    version: {vmGeneration: format === 'LEGACY' ? 0 : 2, revision}, encoded,
    get digest() { assert.fail('Card refresh must not read the internal StateManager digest') }
  })
  const actionFor = frame => ({widgetActionId: 'action-id', appId: 'target/' + version.id,
    versionId: version.id, subtype: 2, formId: '101', actionId: '#touch', params: {value: 0},
    sourceVersion: structuredClone(frame.sourceVersion)})
  const settle = () => new Promise(resolve => setImmediate(resolve))
  function timedFixture(count = 1) {
    const timers = new Map()
    let next = 0
    const clock = {
      setTimeout(fn, ms) { const id = next++; timers.set(id, {fn, ms}); return id },
      clearTimeout(id) { timers.delete(id) },
      setInterval, clearInterval}
    const f = fixture(count, {timers: clock})
    return Object.assign(f, {timers, fire(ms) {
      for (const [id, timer] of [...timers]) if (timer.ms === ms) { timers.delete(id); timer.fn() }
    }})
  }
  {
    const f = fixture()
    const resolve = (current = () => true) => f.updater.resolveAppRefreshTarget('target', current)
    assert.equal(await resolve(), null, 'the latest program has no widgetRefresh')
    const eligible = {...version, id: 'latest', vbc2: loadVera('VeraCompiler').compileVeraSource(version.source +
      '\nfunction widgetRefresh(state: AppState): AppState { return state; }').vbc2}
    f.latest = eligible
    const target = await resolve()
    const appId = 'target/' + eligible.id
    assert.deepEqual(target.program, {vbc2: eligible.vbc2, stamp: loadVera('VeraStateStamp').veraStateStamp(eligible.vbc2)})
    assert.deepEqual(target.options, {mode: 'LIVE_PERSISTENT', persistKey: appId, seedState: ''})
    assert.equal(target.appId, appId)
    assert.equal(target.current(), true)
    f.latest = {...eligible, id: 'newer', vbc2: ''}
    assert.equal(target.current(), false)
    assert.equal(await resolve(), null, 'do not fall back when the newest version is uncompiled')
    f.latest = eligible
    f.entries['101'].projectId = 'other'
    assert.equal(target.current(), false)
    assert.equal(await resolve(), null, 'do not use cards bound to another project')
    f.entries['101'].projectId = 'target'
    let current = true, release
    f.refreshing = () => new Promise(done => { release = done })
    const pending = resolve(() => current)
    current = false
    release()
    assert.equal(await pending, null, 'recheck the route after awaiting the registry')
    assert.equal(f.loads, 0, 'target resolution does not read state or require an Actor')
  }
  for (const method of ['refreshForms', 'refreshProjectCards']) {
    const f = timedFixture(4)
    f.snapshot = null
    const refresh = () => method === 'refreshForms' ? f.updater.refreshForms() :
      f.updater.refreshProjectCards('target', '', true)
    await refresh()
    assert.deepEqual(f.updater.inspectCaches().retries, [['target', 1]], 'one shared failure charges one project retry per batch')
    const refreshes = f.refreshes
    await f.updater.flushCardRefreshes()
    assert.equal(f.refreshes, refreshes, 'flush leaves unavailable retries behind the five-second timer')
    for (let attempt = 2; attempt <= 4; attempt++) {
      assert.deepEqual([...f.timers.values()].map(timer => timer.ms), [5000])
      f.fire(5000)
      await settle()
      assert.deepEqual(f.updater.inspectCaches().retries, [['target', Math.min(attempt, 3)]])
    }
    assert.equal(f.refreshes, refreshes + 3, 'all three delayed retries run regardless of form count')
    assert.equal(f.timers.size, 0, 'unavailable retries stop at the project limit')
    f.snapshot = actorState('FORMAT2')
    await f.updater.prepareInitialLiveBinding('target')
    assert.deepEqual(f.updater.inspectCaches().retries, [], 'resident actor reads reset the retry allowance')
    assert.equal(f.loads, 0)
    f.snapshot = null
    f.now += 2001
    await refresh()
    assert.deepEqual(f.updater.inspectCaches().retries, [['target', 1]])
    f.snapshot = undefined
    await f.updater.prepareInitialLiveBinding('target')
    assert.deepEqual(f.updater.inspectCaches().retries, [], 'successful disk reads also reset retries')
    assert.deepEqual(f.updater.inspectCaches().retryProjects, [], 'successful reads cancel obsolete delayed work')
  }
  {
    const f = timedFixture()
    f.snapshot = null
    f.updater.scheduleCardRefresh('target')
    f.updater.scheduleCardRefresh('target')
    assert.deepEqual([...f.timers.values()].map(timer => timer.ms), [5000])
    await f.updater.flushCardRefreshes()
    assert.equal(f.refreshes, 1, 'flush drains coalesced ordinary work but not the resulting delayed retry')
    assert.deepEqual(f.updater.inspectCaches().retries, [['target', 1]])
    assert.deepEqual([...f.timers.values()].map(timer => timer.ms), [5000])
  }
  {
    const f = timedFixture()
    f.preparing = () => { f.now += 4 }
    f.building = () => { f.now += 4 }
    await f.updater.prepareInitialLiveBinding('target')
    assert.equal(f.updater.inspectCaches().charged, 8, 'successive microtask drains retain their UI charge')
    let completed = false
    const pending = f.updater.prepareInitialLiveBinding('target').then(() => { completed = true })
    await settle()
    assert.equal(completed, false, 'a new drain yields after the cumulative eight-millisecond slice')
    f.fire(0)
    await pending
    assert.equal(f.updater.inspectCaches().charged, 0, 'the event-loop yield resets the charge')
  }
  {
    const f = timedFixture()
    let release
    f.send = () => new Promise(resolve => { release = resolve })
    const pending = f.updater.refreshProjectCards('target', '', true)
    await settle()
    for (const budget of [NaN, Infinity, -Infinity, 1e12, 12]) {
      let completed = false
      const flush = f.updater.flushCardRefreshes(budget).then(() => { completed = true })
      await settle()
      assert.deepEqual([...f.timers.values()].map(timer => timer.ms), [budget === 12 ? 12 : 3000])
      f.fire(budget === 12 ? 12 : 3000)
      await flush
      assert.equal(completed, true, 'the timeout ends flush even if uptime has not advanced and send is hung')
      assert.equal(f.timers.size, 0)
    }
    for (const budget of [0, -1]) {
      await f.updater.flushCardRefreshes(budget)
      assert.equal(f.timers.size, 0, 'nonpositive budgets do not wait')
    }
    release()
    await pending
    await f.updater.flushCardRefreshes()
    assert.equal(f.cached.length, 1, 'a flush timeout neither cancels nor loses the eventual successful delivery')
  }
  {
    const f = fixture()
    let release, completed = false
    f.cacheSweep = () => new Promise(resolve => { release = resolve })
    const sweep = f.updater.sweepWidgetSnapshots().then(() => { completed = true })
    await settle()
    assert.equal(completed, false, 'sweep returns the asynchronous cleanup promise')
    release()
    await sweep
    let purged = false
    f.cachePurge = (scope, exact) => {
      assert.deepEqual([scope, exact], ['target/' + version.id, true])
      return new Promise(resolve => { release = resolve })
    }
    f.updater.removeWidgetState('target', version.id)
    const flush = f.updater.flushCardRefreshes().then(() => { purged = true })
    await settle()
    assert.equal(purged, false, 'flush waits for the asynchronous purge')
    release()
    await flush
    for (const method of ['cachePurge', 'cacheSweep']) {
      f[method] = async () => { throw Error('cleanup rejected') }
      if (method === 'cachePurge') f.updater.removeWidgetState('target')
      else await f.updater.sweepWidgetSnapshots()
      await f.updater.flushCardRefreshes()
    }
  }
  {
    const f = fixture(), formId = '18446744073709551615'
    const {cardFrameBytes, CARD_DELIVERY_RESERVE_BYTES} = load('../widget/CardModel')
    f.entries[formId] = f.entries['101']
    delete f.entries['101']
    f.built = frame => { frame.title += 'x'.repeat(8000 - CARD_DELIVERY_RESERVE_BYTES - cardFrameBytes(frame)) }
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 1, 'reserved boundary frame must reach updateForm')
    const delivered = f.sent[0].data
    assert.equal(delivered.formId, formId)
    assert.equal(delivered.seq.length, 36)
    assert.equal(delivered.widgetActionId.length, 36)
    assert.equal(cardFrameBytes(f.cached[0].frame), 7872)
    assert.equal(Buffer.byteLength(JSON.stringify(delivered), 'utf8'), 7984)
    await f.updater.refreshForms()
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 2)
    assert.equal(f.builds, 1, 'resident frame reuses the same delivery reserve')
    assert.notEqual(f.sent[1].data.seq, delivered.seq)
    assert.notEqual(f.sent[1].data.widgetActionId, delivered.widgetActionId)
    assert.equal(Buffer.byteLength(JSON.stringify(f.sent[1].data), 'utf8'), 7984)
  }
  {
    const f = timedFixture(2), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    f.entries['102'].dimension = 4
    const hold = f.updater.holdSourceCard('101')
    f.snapshot = actorState('FORMAT2', saved, 2)
    f.updater.scheduleCardRefresh('target', 'action')
    await settle()
    assert.deepEqual(f.sent.map(item => [item.id, item.data.dimension, item.data.sourceVersion.revision]),
      [['102', 4, 2]], 'the 4x4 sibling receives the committed revision without waiting for the timer')
    assert.equal(await f.updater.respondToSourceCard('101', 'committed', () => true, hold, action), 'delivered')
    hold.release()
    f.fire(5000)
    await settle()
    await f.updater.flushCardRefreshes()
    assert.deepEqual(f.sent.map(item => item.id), ['102', '101'], 'catch-up does not resend either updated card')
    await f.updater.refreshProjectCards('target', '', true)
    assert.equal(f.sent.length, 2, 'ordinary successful deliveries are remembered independently for both forms')
    const first = f.sent[1].data
    f.snapshot = actorState('FORMAT2', saved, 3)
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.deepEqual(f.sent.slice(-2).map(item => item.id), ['101', '102'])
    assert.equal(f.sent[2].data.sourceVersion.revision, 3, 'identical payload with a new revision still delivers')
    assert.notEqual(f.sent[2].data.seq, first.seq)
    assert.notEqual(f.sent[2].data.widgetActionId, first.widgetActionId)
    f.snapshot.version.vmGeneration++
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 6, 'generation is part of delivery identity even when revision and content match')
    await f.updater.reconcileProject('target')
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 8, 'explicit reconciliation repairs possible Form-process overwrites')
  }
  {
    const f = fixture()
    let release
    f.send = async () => { if (f.sent.length === 1) await new Promise(resolve => { release = resolve }) }
    const first = f.updater.refreshProjectCards('target', '', true)
    await settle()
    const queued = f.updater.refreshProjectCards('target', '', true)
    await settle()
    release()
    await Promise.all([first, queued])
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 1, 'a newer ordinary publication still observes the in-flight successful delivery')
    assert.equal(f.cached.length, 1, 'skipping the queued redraw does not lose the successful cache advance')
  }
  for (const mutation of ['binding', 'dimension', 'removed']) {
    const f = fixture()
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    if (mutation === 'binding') f.entries['101'].projectId = 'other'
    if (mutation === 'dimension') f.entries['101'].dimension = 4
    if (mutation === 'removed') delete f.entries['101']
    f.registryChanged()
    f.entries['101'] = {projectId: 'target', dimension: 2}
    f.registryChanged()
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 2, mutation + ' invalidates delivery knowledge even when the previous target returns')
  }
  {
    const f = timedFixture(2), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    const frame = await f.updater.prepareWidgetActionFrame(action)
    assert.deepEqual(frame.sourceVersion, action.sourceVersion)
    assert.equal(f.refreshes, 1)
    assert.equal(f.preparations, 1)
    assert.equal(f.builds, 1)
    assert.equal(f.sent.length + f.cached.length, 0)
    assert.equal(await f.updater.refreshWidgetActionTarget(action), true)
    assert.strictEqual(await f.updater.prepareWidgetActionFrame(action), frame, 'action preparation reuses the read-only resident frame')
    assert.equal(f.refreshes, 2, 'action preparation reuses the target registry refresh')
    assert.equal(f.updater.widgetActionTargetCurrent(action), true)
    const hold = f.updater.holdSourceCard('101'), other = f.updater.holdSourceCard('101')
    hold.release(); hold.release()
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.deepEqual(f.sent.map(item => item.id), ['102'], 'one release cannot remove another source hold')
    const cached = f.cached.length
    assert.equal(await f.updater.respondToSourceCard('101', 'touch', () => true, other, action), 'delivered')
    assert.equal(f.sent.at(-1).id, '101')
    const seq = f.sent.at(-1).data.seq
    assert.equal(await f.updater.respondToSourceCard('101', 'touch', () => true, other, action), 'delivered')
    assert.notEqual(f.sent.at(-1).data.seq, seq)
    assert.equal(f.cached.length, cached, 'touch never writes the delivery cache')
    assert.equal(await f.updater.respondToSourceCard('101', 'touch', () => true, other), 'failed',
      'touch and committed require an explicit expected target')
    f.snapshot = actorState('FORMAT2', saved, 2)
    let release, completed = false
    f.cacheWrite = () => new Promise(resolve => { release = resolve })
    const committed = f.updater.respondToSourceCard('101', 'committed', () => true, other, action)
      .then(result => { completed = true; return result })
    await settle()
    assert.equal(typeof release, 'function')
    assert.equal(completed, false, 'committed waits for its own post-success cache attempt')
    assert.equal(f.cached.at(-1).frame.sourceVersion.revision, 2)
    release('FAILED')
    assert.equal(await committed, 'delivered', 'cache failure does not undo successful delivery')
    f.cacheWrite = async () => 'WRITTEN'
    other.release()
    const sent = f.sent.length
    assert.equal(await f.updater.respondToSourceCard('101', 'touch', () => true, other, action), 'superseded')
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, sent + 1, 'cache failure cannot erase successful source delivery knowledge')
    assert.deepEqual(f.sent.slice(-2).map(item => item.id), ['101', '102'],
      'ordinary refresh skips the source response version but delivers it to the other card')
  }
  {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    let release
    f.send = async () => { if (f.sent.length === 1) await new Promise(resolve => { release = resolve }) }
    const first = f.updater.refreshProjectCards('target', '', true)
    await settle()
    const queued = f.updater.refreshProjectCards('target', '', true)
    await settle()
    assert.equal(f.loads, 3, 'the ordinary queued job is already prepared')
    const hold = f.updater.holdSourceCard('101')
    const response = f.updater.respondToSourceCard('101', 'touch', () => true, hold, action)
    await settle()
    assert.equal(f.sent.length, 1, 'source responses share the existing per-form delivery tail')
    hold.release()
    release()
    await Promise.all([first, queued])
    assert.equal(await response, 'superseded')
    assert.equal(f.sent.length, 1, 'taking and releasing a hold permanently fences prepared ordinary jobs')
    assert.equal(f.cached.length, 0)
    assert.deepEqual([...f.timers.values()].map(timer => timer.ms), [5000])
    f.snapshot = actorState('FORMAT2', saved, 2)
    f.fire(5000)
    await settle()
    assert.equal(f.sent.length, 2, 'release compensates the fenced job without reviving it')
    assert.equal(f.sent[1].data.sourceVersion.revision, 2)
  }
  for (const heldAtStart of [false, true]) {
    const f = timedFixture(2)
    let release
    const hold = heldAtStart ? f.updater.holdSourceCard('101') : undefined
    f.refreshing = () => new Promise(resolve => { release = resolve })
    const pending = f.updater.refreshProjectCards('target', '', true)
    await settle()
    const activeHold = hold || f.updater.holdSourceCard('101')
    activeHold.release()
    f.refreshing = async () => {}
    release()
    await pending
    assert.deepEqual(f.sent.map(item => item.id), ['102'],
      'a registry-delayed ordinary request cannot outlive a source hold')
    await f.updater.flushCardRefreshes()
    assert.deepEqual(f.sent.map(item => item.id), ['102', '101'], 'flush drains the new catch-up, not the fenced request')
  }
  {
    const f = timedFixture(2)
    await f.updater.refreshProjectCards('target', '', true)
    const first = f.updater.holdSourceCard('101'), last = f.updater.holdSourceCard('101')
    f.snapshot = actorState('FORMAT2', saved, 2)
    f.updater.scheduleCardRefresh('target', 'action')
    await settle()
    assert.deepEqual(f.sent.slice(2).map(item => item.id), ['102'], 'immediate publication skips the held source card')
    first.release(); first.release()
    assert.equal(f.timers.size, 0, 'only the last hold release schedules compensation')
    last.release()
    assert.deepEqual([...f.timers.values()].map(timer => timer.ms), [5000])
    f.fire(5000)
    await settle()
    assert.deepEqual(f.sent.slice(2).map(item => item.id), ['102', '101'])
    assert.equal(f.sent.at(-1).data.sourceVersion.revision, 2)
    const unchanged = f.updater.holdSourceCard('101')
    unchanged.release()
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 4, 'catch-up does not redraw an already delivered version')
    const generation = f.updater.holdSourceCard('101')
    f.snapshot.version.vmGeneration++
    generation.release()
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 5, 'catch-up deduplicates the full version, not just revision')
    assert.equal(f.sent.at(-1).data.sourceVersion.vmGeneration, f.snapshot.version.vmGeneration)
    const digest = f.updater.holdSourceCard('101'), changed = JSON.parse(saved)
    changed[2].find(field => field[0] === 'count')[1][1]++
    f.snapshot.encoded = JSON.stringify(changed)
    digest.release()
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 6, 'same generation and revision with different content still catches up')
    assert.notEqual(f.sent.at(-1).data.sourceVersion.stateDigest, f.sent.at(-2).data.sourceVersion.stateDigest)
  }
  for (const mutation of ['binding', 'removed']) {
    const f = timedFixture(2)
    const hold = f.updater.holdSourceCard('101')
    hold.release()
    f.refreshing = async () => {
      if (mutation === 'binding') {
        f.projectIds.push('other')
        f.entries['101'] = {projectId: 'other', dimension: 4}
      } else { delete f.entries['101'] }
    }
    f.fire(5000)
    await settle()
    assert.deepEqual(f.sent.map(item => [item.id, item.data.projectId, item.data.dimension]),
      mutation === 'binding' ? [['101', 'other', 4]] : [], 'catch-up resolves the current target after registry refresh')
  }
  {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    const hold = f.updater.holdSourceCard('101')
    let release
    f.send = () => new Promise(resolve => { release = resolve })
    const pending = f.updater.respondToSourceCard('101', 'committed', () => true, hold, action)
    await settle()
    const other = f.updater.holdSourceCard('101')
    other.release()
    release()
    assert.equal(await pending, 'delivered', 'another hold cannot retire the matching owner response')
    assert.equal(f.cached.length, 1)
    hold.release()
    f.fire(5000)
    await settle()
    assert.equal(f.sent.length, 1, 'successful source delivery needs no compensating send')
  }
  for (const mutation of ['binding', 'dimension', 'version', 'removed', 'non-live']) {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    if (mutation === 'binding') f.entries['101'].projectId = 'other'
    if (mutation === 'dimension') f.entries['101'].dimension = 4
    if (mutation === 'version') f.latest = {...version, id: version.id + '-next'}
    if (mutation === 'removed') delete f.entries['101']
    if (mutation === 'non-live') f.latest = {...version, vbc2: ''}
    assert.equal(f.updater.widgetActionTargetCurrent(action), false)
    assert.equal(await f.updater.prepareWidgetActionFrame(action), null)
    assert.equal(await f.updater.respondToSourceCard('101', 'committed', () => true, undefined, action),
      mutation === 'removed' ? 'unbound' : 'superseded')
    if (mutation === 'version' || mutation === 'dimension') {
      assert.equal(await f.updater.respondToSourceCard('101', 'stale', () => true, undefined, action), 'delivered')
      assert.equal(f.sent.at(-1).data.dimension, f.entries['101'].dimension)
      assert.equal(f.sent.at(-1).data.versionId, f.latest.id, 'stale responds to current identity, not action identity')
    }
  }
  for (const change of ['revision', 'digest', 'generation']) {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    const changed = JSON.parse(saved)
    changed[2].find(field => field[0] === 'count')[1][1]++
    f.snapshot = actorState('FORMAT2', change === 'digest' ? JSON.stringify(changed) : saved,
      change === 'revision' ? 2 : 1)
    const prepared = await f.updater.prepareWidgetActionFrame(action)
    assert.equal(prepared.sourceVersion.vmGeneration, f.snapshot.version.vmGeneration,
      'action preparation carries the current generation even when reusing identical content')
    const result = await f.updater.respondToSourceCard('101', 'touch', () => true, undefined, action)
    assert.equal(result, change === 'generation' ? 'delivered' : 'superseded',
      'touch must preserve validated revision and digest but ignore generation-only changes')
    assert.equal(f.sent.length, change === 'generation' ? 1 : 0)
    assert.equal(f.cached.length, 0)
    if (f.sent.length) assert.deepEqual(f.sent[0].data.sourceVersion, prepared.sourceVersion)
  }
  {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    let release
    f.send = async () => { if (f.sent.length === 1) await new Promise(resolve => { release = resolve }) }
    const pending = f.updater.respondToSourceCard('101', 'committed', () => true, undefined, action)
    await settle()
    const ordinary = f.updater.refreshProjectCards('target', '', true)
    await settle()
    release()
    await ordinary
    assert.equal(await pending, 'delivered', 'an ordinary refresh cannot supersede a response or its cache attempt')
    assert.equal(f.sent.length, 1)
    assert.equal(f.cached.length, 1)
  }
  {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    let release
    f.send = async () => { if (f.sent.length === 1) await new Promise(resolve => { release = resolve }) }
    const first = f.updater.refreshProjectCards('target', '', true)
    await settle()
    const queued = f.updater.refreshProjectCards('target', '', true)
    await settle()
    const pending = f.updater.respondToSourceCard('101', 'touch', () => true, undefined, action)
    await settle()
    release()
    await Promise.all([first, queued])
    assert.equal(await pending, 'delivered')
    assert.equal(f.sent.length, 2, 'only the in-flight ordinary delivery and touch may publish')
    assert.equal(f.cached.length, 0, 'retired ordinary delivery and touch cannot cache')
    assert.deepEqual(f.sent[1].data.sourceVersion, action.sourceVersion)
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 2, 'ordinary refresh skips the version delivered by touch after its hold releases')
  }
  for (const response of ['touch', 'committed', 'stale']) {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    f.snapshot = null
    assert.equal(await f.updater.respondToSourceCard('101', response, () => true, undefined, action), 'failed')
    assert.equal(f.sent.length, 1, 'unavailable response preserves the previously delivered frame')
    assert.equal(f.cached.length, 1)
  }
  for (const response of ['touch', 'committed', 'stale']) {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    let release
    f.refreshing = async () => {
      if (f.refreshes !== 2) return
      await new Promise(resolve => { release = resolve })
      f.entries['101'].projectId = 'other'
    }
    const pending = f.updater.respondToSourceCard('101', response, () => true, undefined, action)
    await settle()
    assert.equal(f.sent.length, 0, 'action response waits for the final registry refresh before sending')
    release()
    assert.equal(await pending, 'superseded', 'the final registry refresh sees the rebind')
    assert.equal(f.sent.length + f.cached.length, 0, 'a stale response neither sends nor caches the old frame')
  }
  for (const boundary of ['registry', 'read', 'send', 'cache-context']) {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    let alive = true, release
    const held = () => new Promise(resolve => { release = resolve })
    if (boundary === 'registry') f.refreshing = held
    if (boundary === 'read') f.loadState = held
    if (boundary === 'send') f.send = held
    if (boundary === 'cache-context') f.cacheContext = held
    const pending = f.updater.respondToSourceCard('101', 'committed', () => alive, undefined, action)
    await settle()
    assert.equal(typeof release, 'function', boundary + ' must interrupt an actual async operation')
    alive = false
    release(boundary === 'read' ? saved : {cacheDir: '/fixture/el1-cache'})
    assert.equal(await pending, 'superseded')
    assert.equal(f.sent.length, ['send', 'cache-context'].includes(boundary) ? 1 : 0)
    assert.equal(f.cached.length, 0, 'dead response cannot start a cache write after ' + boundary)
  }
  {
    const f = timedFixture(), action = actionFor(await f.updater.prepareInitialLiveBinding('target'))
    f.snapshot = null
    await assert.rejects(f.updater.prepareWidgetActionFrame(action), /unavailable/)
    assert.equal(await f.updater.respondToSourceCard('101', 'stale', () => true), 'failed')
    f.snapshot = undefined
    f.refreshing = async () => { throw Error('registry unavailable') }
    await assert.rejects(f.updater.prepareWidgetActionFrame(action), /BINDING_UNAVAILABLE/)
    assert.equal(await f.updater.respondToSourceCard('101', 'touch', () => true, undefined, action), 'failed')
    f.refreshing = async () => {}
    f.send = async () => { throw Error('delivery refused') }
    const hold = f.updater.holdSourceCard('101')
    assert.equal(await f.updater.respondToSourceCard('101', 'committed', () => true, hold, action), 'failed')
    assert.equal(f.cached.length, 0)
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 1, 'catch-up cannot deliver while the host holds the source card')
    hold.release()
    f.send = async () => {}
    assert.deepEqual([...f.timers.values()].map(timer => timer.ms), [5000])
    f.fire(5000)
    await settle()
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 2, 'a failed source response schedules the ordinary catch-up')
  }
  for (const format of ['LEGACY', 'FORMAT2']) for (const source of ['disk', 'actor']) {
    for (const stage of ['prepare', 'build', 'binding', 'final']) {
      const f = fixture(4)
      f.format = format
      f.entries['103'].dimension = 3
      f.entries['104'].dimension = 4
      if (source === 'actor') f.snapshot = actorState(format)
      let overrun = true
      f.preparing = () => {
        if (stage === 'prepare' && overrun) { f.now += 100 }
      }
      f.building = dimension => {
        if (stage === 'build' && dimension === 2 && overrun) { f.now += 100 }
      }
      f.binding = value => {
        if (value.dimension !== 2 || !overrun) return
        if (stage === 'binding') { f.now += 100 }
        if (stage === 'final') {
          let checks = 0
          f.clock = () => { if (++checks === 2) f.now += 100; return f.now }
        }
      }
      await f.updater.refreshProjectCards('target', '', true)
      await f.updater.flushCardRefreshes()
      assert(f.preparations >= 1, `${format} ${source} ${stage} exercises preparation`)
      assert(f.sent.every(item => item.id !== '101' && item.id !== '102'), `${stage} overrun sends no partial frame`)
      assert(!f.cached.some(entry => entry.frame.dimension === 2), `${stage} overrun writes no cache entry for the failed dimension`)
      overrun = false
      f.snapshot = actorState(format)
      if (format === 'FORMAT2') f.snapshot.version.vmGeneration += 1
      await f.updater.refreshProjectCards('target', '', true)
      await f.updater.flushCardRefreshes()
      assert.deepEqual(f.sent.slice(-4).map(item => item.id).sort(), ['101', '102', '103', '104'],
        `${stage} overrun is retried on the next refresh`)
      assert(f.cached.some(entry => entry.frame.dimension === 2), `${stage} retry caches the missing frame`)
      await f.updater.prepareInitialLiveBinding('target')
      const preparations = f.preparations
      const builds = f.buildDimensions.length
      await f.updater.reconcileProject('target')
      await f.updater.flushCardRefreshes()
      assert.equal(f.preparations, preparations, `a successful retry is used for the same source`)
      assert.equal(f.buildDimensions.length, builds, `a successful retry builds each dimension once`)
      f.snapshot = actorState('FORMAT2', saved, 2)
      await f.updater.refreshProjectCards('target', '', true)
      await f.updater.flushCardRefreshes()
      assert(f.preparations > preparations, `a new committed revision prepares again`)
      assert.deepEqual(f.sent.slice(-4).map(item => item.id).sort(), ['101', '102', '103', '104'])
      assert(f.cached.slice(-3).every(entry => entry.frame.sourceVersion.revision === 2))
    }
  }
  for (const stage of ['prepare', 'build']) {
    const f = fixture()
    f.snapshot = actorState('FORMAT2')
    const supersede = () => { f.snapshot = actorState('FORMAT2', saved, 2); f.now += 100 }
    if (stage === 'prepare') f.preparing = supersede
    else f.building = supersede
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, 0)
    f.preparing = f.building = () => {}
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.deepEqual(f.sent.map(item => item.id), ['101'], 'superseded failure does not poison the current source')
    assert.equal(f.cached.length, 1)
    assert.equal(f.cached[0].frame.sourceVersion.revision, 2)
  }
  for (const [format, revision] of [['LEGACY', 0], ['FORMAT2', 0], ['FORMAT2', 1]]) {
    for (const activation of ['build', 'delivery']) {
      const f = fixture()
      f.format = format
      f.revision = revision
      if (activation === 'build') f.built = () => { f.snapshot = actorState(format, saved, revision) }
      else f.send = async () => { f.snapshot = actorState(format, saved, revision) }
      await f.updater.refreshProjectCards('target', '', true)
      await f.updater.flushCardRefreshes()
      assert.equal(f.sent.length, 1, `${format} actor activation during ${activation} must not supersede identical state`)
      assert.equal(f.cached.length, 1, `${format} actor activation during ${activation} must not discard a delivered frame`)
    }
    const f = fixture(3)
    f.format = format
    f.revision = revision
    f.entries['102'].dimension = 3
    f.entries['103'].dimension = 4
    for (const source of ['disk', 'actor', 'disk', 'actor']) {
      f.snapshot = source === 'actor' ? actorState(format, saved, revision) : undefined
      await f.updater.refreshProjectCards('target', '', true)
      await f.updater.flushCardRefreshes()
      assert.equal(f.preparations, 1, `${format} identical disk/actor state reuses preparation`)
      assert.equal(f.builds, 3, `${format} identical disk/actor state reuses each dimension`)
      assert.equal(f.hashes, format === 'LEGACY' ? 0 : 1, 'Stage 1C hashes once, never the actor digest')
    }
    const digest = 'sha256:' + require('node:crypto').createHash('sha256').update(saved).digest('hex')
    assert(f.cached.every(entry => entry.frame.sourceVersion.revision === revision &&
      entry.frame.sourceVersion.stateDigest === (format === 'LEGACY' ? '' : digest)))
    if (format === 'FORMAT2' && revision === 1) {
      const root = '/fixture/el1-cache', {WidgetSnapshotStore} = load('../runtime/WidgetSnapshotStore')
      memory.put(root, '', 'dir')
      const delivered = f.cached[0], snapshots = new WidgetSnapshotStore(root), builder = load('../runtime/WidgetFrameBuilder')
      assert.equal(await snapshots.writeAfterDelivery(delivered.appId, delivered.frame, delivered.successfulDeliveries), 'WRITTEN')
      appCommit('target', version, saved)
      let preparations = 0, limited = false
      const initDiagnostics = []
      const dedicated = {get cacheDir() { assert.equal(this.area, 0); return root }}
      let createModuleContext = () => dedicated
      const formContext = {...context, createModuleContext(moduleName) {
        assert.equal(moduleName, 'entry')
        return createModuleContext()
      }}
      const strictOverrides = {
        '@kit.PerformanceAnalysisKit': {hilog: {info() {}, warn(domain, tag, format, payload) {
          assert.equal(domain, 0); assert.equal(tag, 'VERA-FORM'); assert.equal(format, '%{public}s')
          initDiagnostics.push(JSON.parse(payload))
        }}},
        './ProjectStore': {STATE_MAX_BYTES: load('ProjectStore').STATE_MAX_BYTES, store: {
          getProject: () => ({name: 'Counter', icon: ''}), getLatestVersion: () => version, stateRoot: () => store.stateRoot()}},
        './FormBindings': {formBindings: {projectFor: () => 'target', dimensionFor: () => 2}},
        '@kit.AbilityKit': {contextConstant: {AreaMode: {EL1: 0}}},
        '../runtime/WidgetFrameBuilder': {...builder, prepareWidgetFrame(...args) {
          preparations++
          if (limited) throw new builder.WidgetFrameError('CARD_LIMIT')
          return builder.prepareWidgetFrame(...args)
        }}
      }
      const strict = load('LiveFormService', strictOverrides, new Map())
      const reused = await readOnly(() => {
        strict.initFormSnapshotReader(formContext)
        return strict.liveBinding('target', '101')
      })
      assert.deepEqual(initDiagnostics, [], 'successful reader initialization emits no warning')
      assert.equal(preparations, 0, 'delivered FORMAT2 cache ignores generation-only differences')
      assert.deepEqual(reused.sourceVersion, delivered.frame.sourceVersion)
      assert.equal(reused.formId, '101'); assert(reused.seq && reused.seq !== delivered.frame.seq)
      appCommit('target', version, saved, 2)
      await readOnly(() => strict.liveBinding('target', '101'))
      assert.equal(preparations, 1, 'a mismatching revision uses the strict builder')
      limited = true
      assert.equal((await readOnly(() => strict.strictFormRefresh('101'))).publish, false, 'CARD_LIMIT preserves the previous frame')
      limited = false
      assert.equal((await readOnly(() => strict.strictFormRefresh('101', 8000))).publish, false)
      assert.equal((await readOnly(() => strict.liveBinding('target', '101', 8000))).sourceVersion.revision, 1)
      const main = statePath('target', version.id)
      const cacheFile = load('../runtime/WidgetSnapshotIo').cachePath(root, delivered.appId, 2)
      const placeholder = data => {
        assert.equal(data.live, false)
        assert.equal(data.sourceVersion, undefined)
      }
      for (const cached of [true, false]) {
        const node = memory.nodes.get(cacheFile)
        if (!cached) memory.nodes.delete(cacheFile)
        memory.fail('open', event => event.path === main, 13900012)
        try {
          const data = await readOnly(() => strict.liveBinding('target', '101'))
          assert.equal(memory.rules.at(-1).remaining, 0, 'EL2 read failure was exercised')
          if (cached) assert.deepEqual(data.sourceVersion, delivered.frame.sourceVersion, 'UNAVAILABLE uses EL1 cache')
          else placeholder(data)
        } finally { if (!cached) memory.nodes.set(cacheFile, node) }
      }
      for (const kind of ['ABSENT', 'LOST']) {
        if (kind === 'ABSENT') memory.nodes.delete(main)
        else disk.set(main, '{')
        placeholder(await readOnly(() => strict.liveBinding('target', '101')))
      }
      disk.set(main, JSON.stringify({stamp: loadVera('VeraStateStamp').veraStateStamp(version.vbc2), value: JSON.parse(saved)}))
      const beforeLegacy = preparations, operations = formOperations.length
      for (let i = 0; i < 2; i++) {
        const data = await readOnly(() => strict.liveBinding('target', '101'))
        assert.equal(data.sourceVersion.revision, 0)
        assert.equal(data.sourceVersion.stateDigest, '')
      }
      assert.equal(preparations, beforeLegacy + 2, 'LEGACY always builds despite an existing cache')
      assert(!formOperations.slice(operations).some(event => event.path === cacheFile), 'LEGACY does not read cache first')
      appCommit('target', version, saved)
      memory.fail('open', event => event.path === cacheFile, 13900001)
      const beforeCacheFailure = preparations
      assert.equal((await readOnly(() => strict.liveBinding('target', '101'))).sourceVersion.revision, 1)
      assert.equal(memory.rules.at(-1).remaining, 0, 'EL1 cache read failure was exercised')
      assert.equal(preparations, beforeCacheFailure + 1, 'unreadable cache rebuilds from committed state')
      const noReader = load('LiveFormService', strictOverrides, new Map())
      createModuleContext = () => { throw new Error('/private/cache/context details') }
      await readOnly(() => noReader.initFormSnapshotReader(formContext))
      createModuleContext = () => ({cacheDir: 'invalid-relative-root'})
      await readOnly(() => noReader.initFormSnapshotReader(formContext))
      assert.deepEqual(initDiagnostics, [
        {event: 'CACHE_READER_INIT_FAILED', stage: 'context', code: 'EL1_CONTEXT_UNAVAILABLE'},
        {event: 'CACHE_READER_INIT_FAILED', stage: 'reader', code: 'SNAPSHOT_READER_UNAVAILABLE'}
      ], 'initialization diagnostics expose only safe failure categories')
      const beforeInitFailure = preparations
      assert.equal((await readOnly(() => noReader.liveBinding('target', '101'))).sourceVersion.revision, 1)
      assert.equal(preparations, beforeInitFailure + 1, 'reader constructor failure still permits committed-state rendering')
    }
    const changed = JSON.parse(saved)
    changed[2].find(field => field[0] === 'count')[1][1]++
    const stale = fixture()
    stale.format = format
    stale.revision = revision
    stale.built = () => { stale.snapshot = actorState(format, JSON.stringify(changed), revision) }
    await stale.updater.refreshProjectCards('target', '', true)
    await stale.updater.flushCardRefreshes()
    assert.equal(stale.sent.length, 0, 'different payload bytes remain superseded even at the same revision')
    assert.equal(stale.cached.length, 0, 'a superseded frame cannot advance the cache')
    f.snapshot = actorState('FORMAT2', JSON.stringify(changed), 2)
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.preparations, 2, 'a new committed revision prepares again')
    assert.equal(f.builds, 6, 'a new committed revision rebuilds every dimension')
    assert.equal(f.hashes, format === 'LEGACY' ? 1 : 2, 'a new committed revision hashes once')
    assert(f.cached.slice(-3).every(entry => entry.frame.sourceVersion.revision === 2 &&
      entry.frame.sourceVersion.stateDigest !== digest))
  }
  for (const format of ['LEGACY', 'FORMAT2']) for (const source of ['disk', 'actor']) {
    for (const method of ['refreshProjectCards', 'refreshForms', 'reconcileProject']) {
      const f = fixture(4)
      f.format = format
      f.entries['103'].dimension = 3
      f.entries['104'].dimension = 4
      if (source === 'actor') {
        f.snapshot = {format, identity: {appId: 'target/' + version.id, stamp: loadVera('VeraStateStamp').veraStateStamp(version.vbc2)},
          version: {vmGeneration: 3, revision: format === 'LEGACY' ? 0 : 1}, encoded: saved, digest: 'actor-internal-digest'}
      }
      if (method === 'refreshForms') await f.updater.refreshForms()
      else if (method === 'reconcileProject') await f.updater.reconcileProject('target')
      else await f.updater.refreshProjectCards('target', '', true)
      await f.updater.flushCardRefreshes()
      assert.equal(f.sent.length, 4)
      assert.deepEqual(f.cached.map(entry => entry.frame.dimension).sort(), [2, 3, 4],
        `${format} ${source} ${method} caches once per successfully delivered dimension`)
      for (const entry of f.cached) {
        assert.equal(entry.appId, 'target/' + version.id)
        assert.equal(entry.successfulDeliveries, 1)
        assert.equal(entry.frame.sourceVersion.revision, format === 'LEGACY' ? 0 : 1)
        if (format === 'LEGACY') assert.equal(entry.frame.sourceVersion.stateDigest, '')
        else assert.match(entry.frame.sourceVersion.stateDigest, /^sha256:[0-9a-f]{64}$/)
        assert.equal(entry.frame.formId, '', 'the cache keeps the shared frame, not per-card delivery fields')
      }
    }
    for (const succeeds of [false, true]) {
      const f = fixture(2)
      f.format = format
      if (source === 'actor') {
        f.snapshot = {format, identity: {appId: 'target/' + version.id, stamp: loadVera('VeraStateStamp').veraStateStamp(version.vbc2)},
          version: {vmGeneration: 3, revision: format === 'LEGACY' ? 0 : 1}, encoded: saved, digest: 'actor-internal-digest'}
      }
      let release
      const held = new Promise(resolve => { release = resolve })
      f.send = async id => { await held; if (!succeeds || id === '101') throw Error('delivery refused') }
      const pending = f.updater.refreshProjectCards('target', '', true)
      await new Promise(resolve => setImmediate(resolve))
      assert.equal(f.sent.length, 2)
      assert.equal(f.cached.length, 0, 'pending deliveries cannot advance the cache')
      release()
      await pending
      await f.updater.flushCardRefreshes()
      assert.equal(f.cached.length, succeeds ? 1 : 0,
        `${format} ${source} requires at least one successful delivery, not all deliveries`)
      f.send = async () => {}
      await f.updater.refreshProjectCards('target', '', true)
      await f.updater.flushCardRefreshes()
      assert.equal(f.preparations, 1, 'delivery failure does not invalidate prepared state')
      assert.equal(f.builds, 1, 'delivery failure retries publication without rebuilding the frame')
      assert.equal(f.cached.length, succeeds ? 2 : 1, 'later successful delivery can advance the same-source cache')
    }
  }
  for (const count of [1, 4]) for (const method of ['refreshProjectCards', 'refreshForms']) {
    const f = fixture(count)
    if (method === 'refreshProjectCards') await f.updater.refreshProjectCards('target', '', true)
    else await f.updater.refreshForms()
    assert.equal(f.refreshes, 1 + count, method + ' refreshes bindings for the batch and again before each live send')
    assert.equal(f.loads, 1, method + ' reads committed state once per batch regardless of card count')
    assert.deepEqual(f.sent.map(item => item.id), Object.keys(f.entries))
    assert(f.sent.every(item => item.data.live && item.data.projectId === 'target'))
  }
   {
     const seed = fixture(2)
     seed.entries['102'].dimension = 3
     await seed.updater.refreshProjectCards('target', '', true)
     await seed.updater.flushCardRefreshes()
     const {createEntry} = load('../runtime/WidgetSnapshotIo')
     const snapshots = seed.cached.map(({appId, frame}) => createEntry(appId, frame))
     for (const mode of ['match', 'revision', 'stamp', 'digest', 'legacy', 'failed-read']) {
       const f = fixture(3)
       f.entries['103'].dimension = 3
       if (mode === 'legacy') f.format = 'LEGACY'
       f.cacheRead = async (appId, dimension) => {
         if (mode === 'failed-read') throw Error('cache unavailable')
         const entry = structuredClone(snapshots.find(item => item.appId === appId && item.dimension === dimension))
         if (dimension === 3) {
           if (mode === 'revision') entry.sourceVersion.revision++
           if (mode === 'stamp') entry.sourceVersion.stamp += '-old'
           if (mode === 'digest') entry.sourceVersion.stateDigest = 'sha256:' + '0'.repeat(64)
         }
         return entry
       }
       f.send = async id => { if (id === '101') throw Error('delivery refused') }
       await f.updater.refreshForms()
       await f.updater.flushCardRefreshes()
       assert.equal(f.loads, 1)
       assert.equal(f.cacheReads.length, mode === 'legacy' ? 0 : 2)
       assert.equal(f.builds, mode === 'match' ? 0 : ['legacy', 'failed-read'].includes(mode) ? 2 : 1, mode)
       assert.equal(f.sent.length, 3, 'reconciliation attempts every card even on cache hits')
       assert.equal(f.cached.length, 2, 'one successful delivery per dimension advances cache')
       f.send = async () => {}
       f.now += 2001
       await f.updater.refreshForms()
       await f.updater.flushCardRefreshes()
       assert.equal(f.sent.length, 6, 'later reconciliation retries even already delivered cards')
     }
   }
   for (const fail of [false, true]) {
      const f = timedFixture(3), waited = [], reads = []
      f.projectIds.push('other')
     f.entries['103'].projectId = 'other'
     let release, reject
     const held = new Promise((resolve, fail) => { release = resolve; reject = fail })
     f.updater.configureCardRefreshAppBarrier(projectId => {
       waited.push(projectId)
       return projectId === 'target' ? held : undefined
     })
      f.loadState = async appId => { reads.push(appId); return saved }
      let finishDelivery, finishCacheWrite
      f.send = () => new Promise(resolve => { finishDelivery = resolve })
      f.cacheWrite = () => new Promise(resolve => { finishCacheWrite = resolve })
      const pending = f.updater.refreshForms()
      await settle()
      assert.deepEqual(waited.sort(), ['other', 'target'])
      assert.deepEqual(f.sent.map(item => item.id), ['103'], 'an APP barrier only delays its own project')
      assert.deepEqual(reads, ['other/' + version.id])
      let flushed = false
      const flush = f.updater.flushCardRefreshes(12).then(() => { flushed = true })
      await settle()
      assert.equal(flushed, false, 'flush waits for an in-flight delivery')
      finishDelivery()
      await settle()
      assert.equal(flushed, false, 'flush waits for the resulting cache write')
      finishCacheWrite('WRITTEN')
      await settle()
      assert.equal(flushed, true, 'flush finishes without APP settlement or budget expiry')
      await flush
      f.send = async () => {}
      f.cacheWrite = async () => 'WRITTEN'
      delete f.entries['101']
     f.entries['104'] = {projectId: 'target', dimension: 4}
     f.entries['102'].dimension = 3
     f.latest = {...version, id: version.id + '-next'}
     if (fail) reject(Error('APP refresh failed'))
     else release()
     await pending
     await f.updater.flushCardRefreshes()
     assert.deepEqual(f.sent.slice(1).map(item => [item.id, item.data.dimension, item.data.versionId]),
       [['102', 3, f.latest.id], ['104', 4, f.latest.id]])
     assert.deepEqual(reads, ['other/' + version.id, 'target/' + f.latest.id])
     assert.equal(f.updater.inspectCaches().requests, 0)
   }
   for (const kind of ['ABSENT', 'LOST', 'UNAVAILABLE']) {
     const f = fixture(2)
     f.loadKind = kind
     await f.updater.refreshForms()
     await f.updater.flushCardRefreshes()
     assert.equal(f.loads, 1)
     assert.equal(f.sent.length + f.cached.length + f.cacheReads.length, 0, kind + ' preserves previous frames')
   }
   {
     const f = fixture(), data = await f.updater.prepareInitialLiveBinding('target')
    assert.equal(f.refreshes, 0, 'initial publication preparation never refreshes the form registry')
    assert.equal(f.loads, 1)
    assert(data.live); assert.equal(data.formId, '')
    assert.equal(f.sent.length + f.cached.length, 0, 'preparation neither delivers nor advances the cache')
  }
  for (const scope of ['version', 'project']) for (const initial of [false, true]) {
    const f = fixture()
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.updater.inspectCaches().known, 1)
    assert.equal(f.updater.inspectCaches().prepared, 1)
    assert.equal(f.updater.inspectCaches().stamps, 1)
    let release
    f.loadState = () => new Promise(resolve => { release = resolve })
    const pending = initial ? f.updater.prepareInitialLiveBinding('target') :
      f.updater.refreshProjectCards('target', '', true)
    const settled = initial ? assert.rejects(pending, /superseded/) : pending
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(typeof release, 'function', scope + ' removal must interrupt an actual disk read')
    assert.equal(f.updater.inspectCaches().identities, 1)
    const sent = f.sent.length, cached = f.cached.length, builds = f.builds
    if (scope === 'version') f.updater.removeWidgetState('target', version.id)
    else f.updater.removeWidgetState('target')
    for (const key of ['known', 'prepared', 'stamps', 'pending', 'heavy']) {
      assert.equal(f.updater.inspectCaches()[key], 0, scope + ' removal clears ' + key)
    }
    release(saved)
    await settled
    await f.updater.flushCardRefreshes()
    for (const key of ['known', 'prepared', 'stamps', 'pending', 'heavy', 'identities', 'requests']) {
      assert.equal(f.updater.inspectCaches()[key], 0, scope + ' removed read cannot repopulate ' + key)
    }
    assert.equal(f.sent.length, sent)
    assert.equal(f.cached.length, cached)
    assert.equal(f.builds, builds, 'invalidated disk results never rebuild a frame')
    f.loadState = async () => saved
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, sent + 1, 'a new identity can prepare after explicit removal')
    assert.equal(f.preparations, 2)
  }
  {
    const f = fixture(), older = {...version, id: version.id + '-older'}
    f.latest = older
    await f.updater.prepareInitialLiveBinding('target')
    f.latest = {...version}
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.updater.inspectCaches().prepared, 2)
    const entries = structuredClone(f.entries), sent = f.sent.length, cached = f.cached.length
    const preparations = f.preparations, builds = f.builds
    f.updater.removeWidgetState('target', older.id)
    assert.deepEqual(f.entries, entries, 'non-live removal preserves project bindings')
    assert.equal(f.sent.length, sent, 'non-live removal sends nothing')
    assert.equal(f.cached.length, cached)
    for (const key of ['known', 'prepared', 'stamps', 'heavy']) assert.equal(f.updater.inspectCaches()[key], 1)
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.preparations, preparations, 'non-live removal preserves current preparation')
    assert.equal(f.builds, builds, 'non-live removal preserves current dimension frames')
    assert.equal(f.sent.length, sent, 'non-live removal preserves the successful delivery record')
    assert.equal(f.sent.at(-1).data.versionId, version.id)
    assert.deepEqual(f.entries, entries)
  }
  {
    const f = fixture(), next = {...version, id: version.id + '-next'}
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    f.latest = next
    await f.updater.reconcileProject('target')
    await f.updater.flushCardRefreshes()
    for (const key of ['known', 'prepared', 'stamps', 'heavy']) {
      assert.equal(f.updater.inspectCaches()[key], 1, 'live reconciliation purges previous ' + key)
    }
    assert.equal(f.updater.inspectCaches().pending, 0)
    assert.equal(f.sent.at(-1).data.versionId, next.id)
    assert.equal(f.cached.at(-1).appId, 'target/' + next.id)
    f.updater.removeWidgetState('target', next.id)
    f.latest = {...version}
    f.loadState = async () => undefined
    const cached = f.cached.length
    await f.updater.reconcileProject('target')
    await f.updater.flushCardRefreshes()
    const fallback = f.sent.at(-1)
    assert.equal(fallback.id, '101')
    assert.equal(fallback.data.projectId, 'target', 'fallback remains bound to its project')
    assert.equal(fallback.data.versionId, version.id)
    assert.equal(fallback.data.live, false)
    assert.equal(f.entries['101'].projectId, 'target')
    assert.equal(f.cached.length, cached, 'an absent fallback cannot cache the removed live frame')
    for (const key of ['known', 'prepared', 'heavy']) assert.equal(f.updater.inspectCaches()[key], 0)
    assert.equal(f.updater.inspectCaches().stamps, 1)
    assert.equal(f.updater.inspectCaches().pending, 1)
    f.updater.removeWidgetState('target')
    for (const key of ['known', 'prepared', 'stamps', 'pending', 'heavy']) assert.equal(f.updater.inspectCaches()[key], 0)
  }
  {
    const f = fixture()
    f.revision = 2
    await f.updater.prepareInitialLiveBinding('target')
    f.entries['101'].dimension = 3
    f.building = dimension => { if (dimension === 3) f.now += 100 }
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.deepEqual(f.buildDimensions, [2, 3])
    assert.equal(f.sent.length, 0, 'the failing dimension never publishes')
    f.building = () => {}
    delete f.entries['101']
    f.registryChanged()
    await new Promise(resolve => setImmediate(resolve))
    for (let i = 1; i <= 9; i++) {
      f.latest = {...version, id: version.id + '-inactive-' + i}
      if (i === 9) f.loadState = async () => saved + ' '.repeat(1024 * 1024)
      const binding = await f.updater.prepareInitialLiveBinding('target')
      assert.equal(binding.versionId, f.latest.id)
      assert.equal(binding.projectId, 'target')
      const caches = f.updater.inspectCaches()
      assert.equal(caches.heavy, i === 9 ? 0 : Math.min(i + 1, 8), 'count and byte pressure evict inactive heavy data')
      assert.equal(caches.known, i + 1)
      assert.equal(caches.prepared, i + 1)
      assert.equal(caches.stamps, i === 9 ? 0 : Math.min(i + 1, 8), 'inactive payloads and VBC2 are capped together')
      assert(caches.bytes <= caches.byteLimit && caches.compact, 'only compact ordering/failure metadata survives eviction')
      assert.equal(caches.identities + caches.requests, 0)
    }
    const preparations = f.preparations, builds = f.builds
    f.loadState = async () => saved
    f.latest = {...version}
    f.revision = 1
    await assert.rejects(f.updater.prepareInitialLiveBinding('target'), /superseded/)
    const changed = JSON.parse(saved)
    changed[2].find(field => field[0] === 'count')[1][1]++
    f.revision = 2
    f.loadState = async () => JSON.stringify(changed)
    await assert.rejects(f.updater.prepareInitialLiveBinding('target'), /superseded/)
    assert.equal(f.preparations, preparations, 'eviction retains revision and same-revision payload ordering')
    assert.equal(f.builds, builds)
    f.loadState = async () => saved
    f.entries['101'] = {projectId: 'target', dimension: 3}
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.preparations, preparations + 1, 'an evicted OVERRUN is retried after eviction')
    assert.equal(f.builds, builds + 1, 'the retried dimension is rebuilt exactly once')
    assert.equal(f.sent.length, 1, 'the retried dimension publishes')
    delete f.entries['101']
    const rebuilt = await f.updater.prepareInitialLiveBinding('target')
    assert.equal(rebuilt.live, true, 'another dimension can rebuild evicted heavy state')
    assert.equal(rebuilt.sourceVersion.revision, 2)
    assert.equal(f.preparations, preparations + 1, 'the successful retry reused its prepared source')
    assert.equal(f.builds, builds + 2)
    assert.equal(f.updater.inspectCaches().heavy, 1)
    assert.equal(f.updater.inspectCaches().known, 10)
    f.entries['101'] = {projectId: 'target', dimension: 3}
    await f.updater.refreshProjectCards('target', '', true)
    await f.updater.flushCardRefreshes()
    assert.equal(f.builds, builds + 2, 'a rebuilt dimension is reused on the next refresh')
    assert.equal(f.sent.length, 1)
  }
  {
    const f = fixture(1, {formProcess: true}), form = f.form
    const bindings = form.bindings.formBindings, formsFor = bindings.formsFor
    bindings.formsFor = projectId => {
      const ids = formsFor.call(bindings, projectId)
      bindings.formsFor = formsFor
      assert.equal(f.updater.inspectCaches().requests, 1, 'the request is active before reserving its publication')
      assert.equal(f.updater.inspectCaches().publications, 0)
      form.writer.unbindForm(form.ctx, '101')
      form.writer.bindForm(form.ctx, '101', 'target', 2)
      return ids
    }
    await f.updater.refreshProjectCards('target')
    await f.updater.flushCardRefreshes()
    assert.equal(form.frames.length + f.sent.length, 0, 'removal tombstones requests that have no publication yet')
    for (const key of ['publications', 'identities', 'requests']) assert.equal(f.updater.inspectCaches()[key], 0)
    await f.updater.refreshProjectCards('target')
    await f.updater.flushCardRefreshes()
    assert.deepEqual(f.sent.map(item => item.id), ['101'], 'the removal tombstone does not leak into a new request')
    form.writer.unbindForm(form.ctx, '101')
    await new Promise(resolve => setImmediate(resolve))
    for (const key of ['publications', 'identities', 'requests']) assert.equal(f.updater.inspectCaches()[key], 0)
    assert.equal(form.memory.fds.size, 0)
  }
  for (const readded of [false, true]) for (const succeeds of [false, true]) for (const unbindFails of [false, true]) {
    const f = fixture(1, {formProcess: true}), form = f.form
    let release, active = 0, maximum = 0
    const held = new Promise(resolve => { release = resolve })
    f.send = async () => {
      maximum = Math.max(maximum, ++active)
      try {
        if (f.sent.length === 1) {
          await held
          if (!succeeds) throw Error('retired Form delivery refused')
        }
      } finally { active-- }
    }
    const first = f.updater.refreshProjectCards('target')
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(active, 1, 'Form removal interrupts an actual updateForm without a committed reader')
    const queued = f.updater.refreshProjectCards('target')
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(form.frames.length, 2, 'the old Form refresh is rendered before removal')
    assert.equal(f.sent.length, 1, 'the old Form refresh queues behind the held updateForm')
    assert.equal(f.updater.inspectCaches().requests, 2)
    assert.equal(f.updater.inspectCaches().identities, 2)
    if (unbindFails) {
      form.memory.fail('rename', event => event.to === form.sizesPath)
      assert.throws(() => form.writer.unbindForm(form.ctx, '101'), /injected native error/)
      assert(form.memory.rules.every(rule => rule.remaining === 0), 'the unbind persistence fault must execute')
      assert.deepEqual(JSON.parse(form.disk.get(form.formsPath)), {'101': 'target'})
      assert.deepEqual(JSON.parse(form.disk.get(form.sizesPath)), {'101': 2})
    } else {
      form.writer.unbindForm(form.ctx, '101')
      assert.deepEqual(JSON.parse(form.disk.get(form.formsPath)), {})
      assert.deepEqual(JSON.parse(form.disk.get(form.sizesPath)), {})
    }
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(f.updater.inspectCaches().publications, 1, 'real unbind retains the unsettled Form publication tail')
    form.writer.bindForm(form.ctx, '101', 'target', 2)
    let next
    if (readded) {
      next = f.updater.refreshProjectCards('target')
      await new Promise(resolve => setImmediate(resolve))
      assert.equal(form.frames.length, 3, 'a new Form lifetime renders while the old send is held')
      assert.equal(f.sent.length, 1, 'the new Form lifetime inherits the retired publication tail')
      assert.equal(active, 1)
    }
    release()
    await Promise.all([first, queued, next])
    await f.updater.flushCardRefreshes()
    assert.equal(maximum, 1, 'real removal/rebind never permits concurrent updateForm calls for the same ID')
    assert.equal(active, 0)
    assert.deepEqual(f.sent.map(item => item.data.frame), readded ? [1, 3] : [1],
      'real unbind fences the old queued refresh even if persistence fails and the same binding returns')
    assert(f.sent.every(item => item.id === '101'))
    assert.equal(f.refreshes + f.loads + f.preparations + f.builds + f.cached.length, 0,
      'default mainProcess=false uses no Main registry, committed reader, frame builder or cache writer')
    assert.equal(f.updater.inspectCaches().publications, readded ? 1 : 0,
      'settlement reclaims retired records without deleting a replacement publication')
    for (const key of ['identities', 'requests']) assert.equal(f.updater.inspectCaches()[key], 0)
    form.writer.unbindForm(form.ctx, '101')
    await new Promise(resolve => setImmediate(resolve))
    for (const key of ['publications', 'identities', 'requests']) {
      assert.equal(f.updater.inspectCaches()[key], 0, 'real Form removal reclaims settled ' + key)
    }
    assert.equal(form.memory.fds.size, 0)
    assert(![...form.disk.keys()].some(file => file.endsWith('.tmp')))
  }
  for (const readded of [false, true]) for (const succeeds of [false, true]) {
    const f = fixture()
    let release, active = 0, maximum = 0
    const held = new Promise(resolve => { release = resolve })
    f.send = async () => {
      maximum = Math.max(maximum, ++active)
      try {
        if (f.sent.length === 1) {
          await held
          if (!succeeds) throw Error('retired delivery refused')
        }
      } finally { active-- }
    }
    const first = f.updater.refreshProjectCards('target', '', true)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(active, 1, 'retirement must interrupt an actual updateForm')
    delete f.entries['101']
    f.registryChanged()
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(f.updater.inspectCaches().publications, 1, 'retirement retains the unsettled publication tail')
    let second
    if (readded) {
      f.entries['101'] = {projectId: 'target', dimension: 2}
      f.registryChanged()
      f.revision = 2
      second = f.updater.refreshProjectCards('target', '', true)
      await new Promise(resolve => setImmediate(resolve))
      assert.equal(f.loads, 2, 'the new lifetime prepares while the retired send is pending')
      assert.equal(f.sent.length, 1, 'the re-added ID queues behind its retired updateForm tail')
      assert.equal(f.updater.inspectCaches().publications, 1)
    }
    release()
    await Promise.all([first, second])
    await f.updater.flushCardRefreshes()
    assert.equal(maximum, 1, 're-added form IDs never send concurrently with their retired lifetime')
    assert.equal(active, 0)
    assert.equal(f.sent.length, readded ? 2 : 1)
    assert.equal(f.cached.length, readded ? 1 : 0, 'retired delivery settlement cannot advance the cache')
    if (readded) {
      assert.equal(f.sent[1].data.sourceVersion.revision, 2)
      assert.equal(f.cached[0].frame.sourceVersion.revision, 2)
      assert.equal(f.updater.inspectCaches().publications, 1, 'old-tail cleanup cannot remove a new publication')
      delete f.entries['101']
    }
    f.registryChanged()
    await new Promise(resolve => setImmediate(resolve))
    for (const key of ['publications', 'identities', 'requests']) {
      assert.equal(f.updater.inspectCaches()[key], 0, 'settled retirement reclaims ' + key)
    }
  }
  for (const method of ['refreshProjectCards', 'refreshForms']) for (const newer of [false, true]) {
    const f = fixture()
    let release
    const held = new Promise(resolve => { release = resolve })
    f.refreshing = async () => { if (f.refreshes === 1) await held }
    const refresh = () => method === 'refreshForms' ? f.updater.refreshForms('999') :
      f.updater.refreshProjectCards('target', '', true)
    const older = refresh()
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(f.refreshes, 1)
    assert.equal(f.updater.inspectCaches().requests, 1, 'the older request is waiting before registry publication')
    assert.equal(f.updater.inspectCaches().identities, 0)
    delete f.entries['101']
    f.registryChanged()
    f.entries['101'] = {projectId: 'target', dimension: 2}
    f.registryChanged()
    if (newer) {
      await refresh()
      assert.equal(f.sent.length, 1)
      delete f.entries['101']
      f.registryChanged()
      await new Promise(resolve => setImmediate(resolve))
      assert.equal(f.updater.inspectCaches().publications, 0)
      f.entries['101'] = {projectId: 'target', dimension: 2}
      f.registryChanged()
    }
    const sent = f.sent.length, loads = f.loads
    release()
    await older
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, sent, method + ' cannot resurrect an ID removed while awaiting the registry')
    assert.equal(f.loads, loads, 'a retired request cannot even start a committed read for the re-added ID')
    for (const key of ['publications', 'identities', 'requests']) assert.equal(f.updater.inspectCaches()[key], 0)
    f.now += 2001
    await refresh()
    await f.updater.flushCardRefreshes()
    assert.equal(f.sent.length, sent + 1, 'a fresh request can publish the re-added form ID')
    assert.equal(f.sent.at(-1).id, '101')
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
    assert.equal(f.sent.length, 0, mode + ' cache update during committed read prevents a stale send')
  }
  for (const mode of ['disk rebind', ...Object.keys(mutations)]) {
    const f = fixture()
    const diskRebind = mode === 'disk rebind'
    let diskProjectId = 'target'
    if (diskRebind) {
      f.projectIds.push('other')
      f.refreshing = async () => { f.entries['101'].projectId = diskProjectId }
    }
    let release, entered
    const sending = new Promise(resolve => { entered = resolve }), held = new Promise(resolve => { release = resolve })
    f.send = async () => { entered(); await held }
    const first = f.updater.refreshProjectCards('target', '', true)
    await sending
    if (diskRebind) f.revision++
    const second = f.updater.refreshProjectCards('target', '', true)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(f.loads, 2, 'the second frame is rendered while publication waits')
    assert.equal(f.sent.length, 1, 'publication remains queued behind the in-flight send')
    if (diskRebind) {
      assert.equal(f.builds, 2, 'the queued frame is not a duplicate of the in-flight frame')
      diskProjectId = 'other'
      assert.equal(f.entries['101'].projectId, 'target', 'Main still has the old binding cached')
    } else mutations[mode](f)
    release()
    await Promise.all([first, second])
    assert.equal(f.sent.length, 1, mode + ' invalidates an already rendered queued frame')
    if (diskRebind) assert.equal(f.entries['101'].projectId, 'other')
  }
}

const project = store.createProject('Counter','🔢')
const source = fs.readFileSync(path.join(__dirname,'examples/widget-counter.vera'),'utf8')
;(async () => {
{
  const widget = load('../widget/WidgetAction')
  const {WidgetActionPort, parseWidgetAction} = load('../runtime/WidgetActionPort')
  const caller = {uid: 20010001, pid: 321, tokenId: 456}
  const sourceVersion = {vmGeneration: 1, revision: 2, versionId: 'v1', stamp: 'stamp', stateDigest: 'sha256:' + 'a'.repeat(64)}
  const text = JSON.stringify(widget.widgetActionParameters('target', 'v1', 2, '101', 'action-id', sourceVersion, 'change', {value: 1}))
  const events = []
  let authorized = false, bound = 'other', reads = 0
  const port = new WidgetActionPort({authorize: () => authorized,
    async boundProject(formId) { assert.equal(formId, '101'); reads++; return bound },
    async enqueue(event) { events.push(event); return {outcome: 'enqueued', reason: ''} }})
  assert.deepEqual(await port.receive('{', caller), {outcome: 'rejected', reason: 'UNAUTHORIZED'})
  assert.equal(reads, 0, 'authorization precedes parsing and binding reads')
  authorized = true
  assert.deepEqual(await port.receive(text, caller), {outcome: 'rejected', reason: 'BINDING_MISMATCH'})
  assert.deepEqual(events, [])
  bound = 'target'
  assert.deepEqual(await port.receive(text, caller), {outcome: 'enqueued', reason: ''})
  assert.deepEqual(events, [{appId: 'target/v1', source: 'widget', action: parseWidgetAction(text)}])
  const failingPort = new WidgetActionPort({authorize: () => true, boundProject: async () => 'target',
    async enqueue() { throw new Error('unavailable') }})
  assert.deepEqual(await failingPort.receive(text, caller), {outcome: 'rejected', reason: 'ENQUEUE_FAILED'})

  let callback, disposed = false, received
  const callee = {on(method, handler) { assert.equal(method, widget.WIDGET_ACTION_METHOD); callback = handler },
    off(method) { assert.equal(method, widget.WIDGET_ACTION_METHOD); assert(disposed) }}
  let brokerUid = 5523, permissionGranted = true, localCalling = true
  const callContext = {...context, applicationInfo: {...context.applicationInfo, uid: 20010002, accessTokenId: 457}}
  const callDependencies = {
    '@kit.IPCKit': {rpc: {}},
    '@kit.ArkTS': {process: {ProcessManager: class {
      getUidForName(name) { assert.equal(name, 'foundation'); return brokerUid }
    }}},
    '@kit.AbilityKit': {abilityAccessCtrl: {GrantStatus: {PERMISSION_GRANTED: 0}, createAtManager: () => ({
      checkAccessTokenSync(tokenId, permission) {
        assert.equal(tokenId, 789); assert.equal(permission, 'ohos.permission.REQUIRE_FORM')
        return permissionGranted ? 0 : -1
      }
    })}},
    '@kit.PerformanceAnalysisKit': {hilog: {info() {}, warn() {}, error() {}}},
    '../runtime/WidgetBackground': {WIDGET_EFFECT_TIMEOUT_MS: 5000},
    './FormUpdater': {}, './VeraSource': {}
  }
  assert.equal(load('WidgetActionCall', {...callDependencies,
    '../widget/WidgetAction': {...widget, WIDGET_ACTION_DELIVERY_ENABLED: false}}, new Map())
    .registerWidgetActionCall(callee, callContext, {}), null)
  assert.equal(callback, undefined, 'disabled delivery registers nothing')
  const identity = {...caller}
  let enqueue, acquired
  const host = {async acquireWidgetAction(program, options, action, dependencies, protection) {
    acquired = {program, options, action, dependencies, protection}
    return {status: 'ACCEPTED'}
  }}
  const adapter = load('WidgetActionCall', {
    ...callDependencies,
    './ProjectStore': {store: {getProject: () => ({createdAt: 1}),
      getVersion: () => ({id: 'v1', vbc2: 'fixture'}), assertStateAdmission() {}}},
    './FormUpdater': {refreshWidgetActionTarget: async () => true, widgetActionTargetCurrent: () => true,
      prepareWidgetActionFrame: async () => null, holdSourceCard: () => ({release() {}}),
      respondToSourceCard: async (_id, _response, alive) => alive() ? 'delivered' : 'superseded'},
    '@kit.IPCKit': {rpc: {IPCSkeleton: {isLocalCalling: () => localCalling, getCallingUid: () => identity.uid,
      getCallingPid: () => identity.pid, getCallingTokenId: () => identity.tokenId}}},
    '../runtime/WidgetActionPort': {WidgetActionPort: class {
      constructor(deps) {
        assert.equal(deps.authorize(caller), false)
        assert.equal(deps.authorize({uid: callContext.applicationInfo.uid, pid: 321, tokenId: 457}), true)
        const broker = {uid: 5523, pid: 1631, tokenId: 789}
        assert.equal(deps.authorize(broker), true)
        permissionGranted = false
        assert.equal(deps.authorize(broker), false)
        permissionGranted = true
        brokerUid = -1
        assert.equal(deps.authorize(broker), false)
        brokerUid = 5523
        localCalling = false
        assert.equal(deps.authorize(broker), false)
        localCalling = true
        enqueue = deps.enqueue; assert.equal(typeof enqueue, 'function')
      }
      async receive(text, caller) { received = {text, caller}; return {outcome: 'enqueued', reason: ''} }
      dispose() { disposed = true }
    }}
  }, new Map())
  const cleanup = adapter.registerWidgetActionCall(callee, callContext, host)
  assert.deepEqual(await enqueue(events[0]), {outcome: 'enqueued', reason: ''})
  assert.deepEqual(acquired.action, events[0].action)
  assert.equal(acquired.options.persistKey, events[0].appId)
  assert.equal(acquired.protection, 'CALL_BEST_EFFORT')
  assert.equal(await acquired.dependencies.refreshTarget(acquired.action), true)
  const reply = callback({readString() { Object.assign(identity, {uid: 0, pid: 0, tokenId: 0}); return text }})
  assert.deepEqual(received, {text, caller}, 'IPC identity is captured before parcel reading')
  const replies = []
  assert.equal(reply.marshalling({writeInt(value) { replies.push(value) }}), true)
  assert.deepEqual(replies, [-1])
  cleanup()
  assert.equal(await acquired.dependencies.refreshTarget(acquired.action), false)
  assert.deepEqual(await enqueue(events[0]), {outcome: 'rejected', reason: 'INACTIVE'})
  received = undefined
  callback({readString() { assert.fail('stale callback must not read the parcel') }})
  assert.equal(received, undefined)

  let guardedCallback, admission, guardedReads = 0, guardedAcquires = 0
  const guardedIdentity = {...caller}
  const guardedCallee = {on(method, handler) { assert.equal(method, widget.WIDGET_ACTION_METHOD); guardedCallback = handler },
    off(method) { assert.equal(method, widget.WIDGET_ACTION_METHOD) }}
  const guardedAdapter = load('WidgetActionCall', {
    ...callDependencies,
    '../widget/WidgetAction': {...widget, WIDGET_ACTION_DELIVERY_ENABLED: true},
    '@kit.IPCKit': {rpc: {IPCSkeleton: {isLocalCalling: () => true, getCallingUid: () => guardedIdentity.uid,
      getCallingPid: () => guardedIdentity.pid, getCallingTokenId: () => guardedIdentity.tokenId}}},
    './FormBindings': {async boundProject() { guardedReads++; return 'target' }},
    './ProjectStore': {store: {getProject: () => ({createdAt: 1}),
      getVersion: () => ({id: 'v1', vbc2: 'fixture'}), assertStateAdmission() {}}},
    '../runtime/WidgetActionPort': {WidgetActionPort: class extends WidgetActionPort {
      receive(text, caller) { admission = super.receive(text, caller); return admission }
    }}
  }, new Map())
  const guardedCleanup = guardedAdapter.registerWidgetActionCall(guardedCallee, callContext, {
    async acquireWidgetAction(_program, _options, _action, _dependencies, protection) {
      guardedAcquires++
      assert.equal(protection, 'CALL_BEST_EFFORT')
      return {status: 'ACCEPTED'}
    }
  })
  assert.equal(typeof guardedCleanup, 'function')
  guardedCallback({readString: () => text})
  assert.deepEqual(await admission, {outcome: 'rejected', reason: 'UNAUTHORIZED'})
  assert.equal(guardedReads, 0)
  assert.equal(guardedAcquires, 0)
  Object.assign(guardedIdentity, {uid: 5523, pid: 1631, tokenId: 789})
  guardedCallback({readString: () => text})
  assert.deepEqual(await admission, {outcome: 'enqueued', reason: ''})
  assert.equal(guardedReads, 1)
  assert.equal(guardedAcquires, 1)
  guardedCleanup()
}
const version = await store.createVersion(project.id,source,loadVera('VeraCompiler').compileVeraSource(source).vbc2,'Counter')
bind('101',project.id); bind('102',project.id)
assert.deepEqual(formBindings.formsFor(project.id), ['101','102'])
const {FormBindings} = load('FormBindings'), other = new FormBindings(); other.initForm(context)
assert.equal(other.projectFor('101'), project.id)
const service = load('LiveFormService'), {veraStateStamp} = load('VeraStateStamp')
const absent = await readOnly(() => service.liveBinding(project.id, '101'))
assert(!absent.live); assert.equal(absent.status, 'Open app to initialize state')
assert.equal(await store.loadState(project.id,version.id,veraStateStamp(version.vbc2)), '')
const {WidgetSession} = loadVera('VeraLiveWidget')
const saved = new WidgetSession(version.vbc2,version.id,'').encodedState()
appCommit(project.id, version, saved)
const initial = await readOnly(() => service.liveBinding(project.id, '101'))
assert(initial.live); assert.equal(initial.formId, '101')
const second = await readOnly(() => service.liveBinding(project.id, '102'))
assert.equal(second.formId, '102'); assert.equal(second.token, initial.token)
assert(initial.seq && second.seq && initial.seq !== second.seq)
assert(initial.widgetActionId && second.widgetActionId && initial.widgetActionId !== second.widgetActionId)
assert.equal(await store.loadState(project.id,version.id,veraStateStamp(version.vbc2)),saved)
assert.equal(store.listVersions(project.id).length,1)
assert(![...disk.keys()].some(file=>file.endsWith('.tmp')))
{
  const sent = []
  const formContext = {...context, createModuleContext: () => ({cacheDir: '/fixture/el1-cache'})}
  let now = 10000, charged = '', serializations = 0
  let latestOverride = null, holdNextDelivery = false, releaseDelivery
  const formRegistry = {dimensionFor: id => formBindings.dimensionFor(id),
    initForm() { if (charged === 'setup') now += 2000 },
    projectFor(id) {
      if (charged === 'registry') now += 2000
      return id === '103' ? 'missing' : formBindings.projectFor(id)
    }}
  const overrides = {
    '@kit.BasicServicesKit': {systemDateTime: {TimeType: {STARTUP: 0}, getUptime: () => now}},
    '@kit.AbilityKit': {contextConstant: {AreaMode: {EL1: 0}}},
    '@kit.FormKit': {FormExtensionAbility: class {}, formProvider: {
       async getPublishedRunningFormInfoById() { return {formName: 'live'} },
       async updateForm(id, binding) {
         sent.push({id, binding})
         if (holdNextDelivery) {
           holdNextDelivery = false
           await new Promise(resolve => { releaseDelivery = resolve })
         }
       }
     }, formBindingData: {createFormBindingData(binding) {
      if (binding === '{}') return {}
      serializations++
      if (charged === 'serialization') now += 2000
      if (charged === 'publication') queueMicrotask(() => { now += 2000 })
      return binding
    }}},
    '../vera/ProjectStore': {store: {init() {}}},
    './ProjectStore': {STATE_MAX_BYTES: load('ProjectStore').STATE_MAX_BYTES, store: {
      getProject: id => store.getProject(id), stateRoot: () => store.stateRoot(),
      getLatestVersion: id => id === project.id && latestOverride !== null ? latestOverride : store.getLatestVersion(id)
    }},
    '../vera/FormUpdater': {},
    '../vera/FormBindings': {formBindings: formRegistry},
    './FormBindings': {formBindings: formRegistry},
    '../vera/FormBindingReceiver': {FormBindingReceiver: class {
      async start() {}
      renderGuard() { return () => true }
    }}
  }
  const modules = new Map(), strict = load('LiveFormService', overrides, modules)
  const Ability = load('../formability/VeraFormAbility', overrides, modules).default
  const ability = new Ability(); ability.context = formContext
  assert.equal(ability.onFormEvent, undefined, 'legacy messages cannot reach the form extension')
  assert.equal(strict.liveFormTap, undefined)
  assert.equal(strict.liveFormRefresh, undefined)
  await readOnly(() => ability.onUpdateForm('101'))
  assert.deepEqual(sent.splice(0).map(({id, binding}) => [id, binding.live, binding.token]), [['101', true, initial.token]])
  await readOnly(async () => {
    await ability.onUpdateForm('999')
    await ability.onUpdateForm('103')
    assert.deepEqual(sent.splice(0).map(({id, binding}) => [id, binding.title, binding.status]), [
      ['999', 'Choose app', 'Tap to choose an app'], ['103', 'App removed', 'Tap to choose an app']
    ])

    holdNextDelivery = true
    const first = ability.onUpdateForm('101')
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(typeof releaseDelivery, 'function')
    const queued = ability.onUpdateForm('101')
    try {
      await new Promise(resolve => setImmediate(resolve))
      assert.equal(sent.length, 1, 'the second frame waits for the provider')
      latestOverride = {...version, id: 'new-version'}
    } finally { releaseDelivery() }
    await Promise.all([first, queued])
    assert.deepEqual(sent.splice(0).map(({binding}) => binding.versionId), [version.id], 'the queued old frame is dropped')
    await ability.onUpdateForm('101')
    assert.equal(sent.shift()?.binding.versionId, latestOverride.id, 'a new redraw can publish the current version')
    latestOverride = null
  })
  for (charged of ['setup', 'registry', 'serialization', 'publication']) {
    await readOnly(() => ability.onUpdateForm('101'))
    assert.deepEqual(sent, [], `refresh is not published after ${charged} exhausts the budget`)
  }
  charged = ''
  for (const name of ['forms.json', 'form-sizes.json']) {
    const registry = '/fixture/vera/' + name, valid = disk.get(registry)
    disk.set(registry, '{')
    try {
      await readOnly(() => ability.onUpdateForm('101'))
      assert.deepEqual(sent, [], 'an unreadable registry preserves the displayed frame')
      assert.equal((await readOnly(() => strict.strictFormRefresh('101'))).publish, false)
      if (name === 'form-sizes.json') {
        const fallback = await readOnly(() => strict.liveBinding(project.id, '101'))
        assert.deepEqual([fallback.projectId, fallback.formId, fallback.live, fallback.widgetActionId, fallback.sourceVersion],
          ['', '101', false, '', undefined], 'unknown size cannot produce actionable content')
      }
    } finally {
      if (valid === undefined) disk.delete(registry)
      else disk.set(registry, valid)
    }
  }
  assert.equal((await readOnly(() => strict.strictFormRefresh('101', now + 1))).publish, false, 'a backward clock suppresses refresh')
  const limited = {...overrides, '../runtime/WidgetFrameBuilder': {...load('../runtime/WidgetFrameBuilder'), LIVE_MAX_JSON: 1}}
  const LimitedAbility = load('../formability/VeraFormAbility', limited, new Map()).default
  const limitedAbility = new LimitedAbility(); limitedAbility.context = formContext
  const beforeLimit = serializations
  await readOnly(() => limitedAbility.onUpdateForm('101'))
  assert.equal(serializations, beforeLimit, 'an over-limit frame is not bound')
  assert.deepEqual(sent, [])
}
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
{
  const pushed = [], listed = ['101', '103', '104'].map(formId => ({formId, formName: 'live',
    bundleName: context.applicationInfo.name, moduleName: 'entry', abilityName: 'VeraFormAbility'}))
  const modules = new Map(), overrides = {
    './ProjectStore': {store},
    '@kit.ArkTS': {util: worker.util, taskpool: {Priority: {MEDIUM: 2}, Task: class {
      constructor(fn, ...args) { this.run = () => fn(...structuredClone(args)) }
      setTransferList(list) { assert.deepEqual(list, []) }
    }, async execute(task) { return structuredClone(task.run()) }}},
    '@kit.AbilityKit': {application: {createModuleContext: async () => ({cacheDir: '/fixture/el1-cache'})},
      contextConstant: {AreaMode: {EL1: 0}}},
    '@kit.FormKit': {formProvider: {getPublishedRunningFormInfos: async () => listed,
      async updateForm(formId, binding) { pushed.push({formId, binding}) }},
      formBindingData: {createFormBindingData: value => value}},
    '../runtime/WidgetSnapshotStore': {WidgetSnapshotStore: class { async purge() {} }}
  }
  const updater = load('FormUpdater', overrides, modules)
  load('FormBindings', overrides, modules).formBindings.init(context.filesDir)
  updater.configureCardRefreshCommittedReader(() => assert.fail('Deleted projects must not read committed widget state'))
  store.setWidgetStateRemovedListener(updater.removeWidgetState)
  try {
    for (const method of ['deleteProject', 'deleteVersion']) {
      const removed = store.createProject('Disposable', '')
      const removedVersion = await store.createVersion(removed.id, source, version.vbc2, 'Counter')
      bind('103', removed.id); bind('104', removed.id); size('104', 4)
      appCommit(removed.id, removedVersion, saved)
      assert((await readOnly(() => service.strictFormRefresh('103'))).binding.live)
      if (method === 'deleteProject') await store.deleteProject(removed.id)
      else assert.equal(await store.deleteVersion(removed.id, removedVersion.id), true)
      await updater.flushCardRefreshes()
      assert.deepEqual(pushed.map(({formId}) => formId), ['103', '104'], method + ' pushes only to the deleted project’s cards')
      for (const {formId, binding} of pushed.splice(0)) {
        assert.equal(binding.title, 'App removed')
        assert.equal(binding.projectId, '')
        assert.equal(binding.live, false)
        assert.equal(binding.widgetActionId, '')
        assert.deepEqual(binding.nodes, [])
        assert.equal(formBindings.projectFor(formId), removed.id)
        const fallback = await readOnly(() => service.strictFormRefresh(formId))
        assert(fallback.publish && binding.seq && fallback.binding.seq)
        assert.deepEqual({...binding, seq: ''}, {...fallback.binding, seq: ''})
      }
    }
  } finally {
    store.setWidgetStateRemovedListener(null)
    unbind('103'); unbind('104')
  }
}
assert.equal(service.liveBinding(project.id,'101').formId,'101')
assert.equal(formBindings.dimensionFor('102'), 2, 'a card that never said its size is 2x2')
size('102', 4); assert.equal(other.dimensionFor('102'), 4, 'the size is shared with the other process')
assert.equal(service.liveBinding(project.id, '102').dimension, 4, 'and the card is fitted to it')
assert.throws(() => size('102', 9), /Invalid form dimension/)
assert.equal(formBindings.dimensionFor('102'), 4, 'an invalid size cannot overwrite the persisted dimension')
size('102', 3)
unbind('101'); assert.equal(formBindings.projectFor('101'),''); assert.equal(formBindings.projectFor('102'),project.id); assert.equal(formBindings.dimensionFor('101'), 2, 'a removed card forgets its size')
assert.equal(service.liveBinding('', '999').formId, '999')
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
const first = await readOnly(() => service.strictFormRefresh('201'))
assert.equal(first.publish, true); assert.equal(await countOf(), 5, 'Form cannot reset yesterday\'s state'); assert.equal(first.binding.formId, '201')
appCommit(daily.id,dailyVersion,withFields(3, null), 2)
const later = await readOnly(() => service.strictFormRefresh('202'))
assert(later.publish && later.binding.live)
assert.notDeepEqual(later.binding.nodes, first.binding.nodes, 'the redraw reflects the new app commit')
assert.equal(await countOf(), 3, 'the redraw does not change committed state')
const liveSource = fs.readFileSync(path.join(__dirname,'examples/widget-source.vera'),'utf8')
const live = store.createProject('IMOEX','📈')
const liveVersion = await store.createVersion(live.id,liveSource,loadVera('VeraCompiler').compileVeraSource(liveSource).vbc2,'IMOEX')
bind('301',live.id)
const liveSeed = new WidgetSession(liveVersion.vbc2,'x','').encodedState()
appCommit(live.id,liveVersion,liveSeed)
const redraw = await readOnly(() => service.strictFormRefresh('301'))
assert(redraw.publish && redraw.binding.live)
assert.equal(await store.loadState(live.id,liveVersion.id,veraStateStamp(liveVersion.vbc2)),liveSeed)
appCommit(live.id,liveVersion,liveSeed, 2)
const shown = await readOnly(() => service.liveBinding(live.id, '301'))
const button = JSON.stringify(shown.nodes).includes('"refresh"')
assert(button, 'the widget has its Refresh button')
assert.deepEqual(shown.nodes, redraw.binding.nodes)
assert(shown.seq && shown.seq !== redraw.binding.seq)
assert.equal(shown.sourceVersion.revision, 2)
assert.equal(await store.loadState(live.id,liveVersion.id,veraStateStamp(liveVersion.vbc2)),liveSeed)
{
  const fresh = new WidgetSession(liveVersion.vbc2,'x','').encodedState()
  appCommit(live.id,liveVersion,fresh, 3)
  const shown = await readOnly(() => service.liveBinding(live.id, '301'))
  const appState = JSON.parse(fresh); for (const f of appState[2]) if (f[0] === 'lastCall') f[1][1] = 42
  appCommit(live.id,liveVersion,JSON.stringify(appState), 4)
  const refreshed = await readOnly(() => service.strictFormRefresh('301'))
  const after = JSON.parse(await store.loadState(live.id,liveVersion.id,veraStateStamp(liveVersion.vbc2)))[2]
  assert(refreshed.publish && refreshed.binding.live)
  assert.equal(shown.sourceVersion.revision, 3)
  assert.equal(refreshed.binding.sourceVersion.revision, 4)
  assert.equal(after.find(f => f[0] === 'lastCall')[1][1], 42, 'the app commit after the shown frame is kept')
  assert.equal(after.find(f => f[0] === 'value')[1][1], JSON.parse(fresh)[2].find(f => f[0] === 'value')[1][1])
}
{
  bind('302', live.id)
  const [a, b] = await readOnly(() => Promise.all([service.strictFormRefresh('301'), service.strictFormRefresh('302')]))
  assert(a.publish && b.publish)
  assert.equal(a.binding.token, b.binding.token)
  assert.deepEqual(a.binding.nodes, b.binding.nodes)
}
const T = 1_800_000_000_000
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
console.log('PASS live forms: async registry reads, independent tokens, fail-closed validation, in-memory pruning, Form writer persistence, authenticated request/acknowledgement, bounded registration retries, receipt deadlines, coalesced duplicates, lifecycle invalidation, applied refresh classification, publication/onAddForm ownership, committed read-only rendering and no legacy Form interaction route')
})().catch(e => { console.error(e); process.exit(1) })
