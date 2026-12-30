// Host-only checks for durable agent sessions, loop ownership, context revisions and widget lineages.
'use strict'
const assert = require('node:assert/strict')
const fsNode = require('node:fs')
const path = require('node:path')
const { loadVera } = require('./source-loader')

// A small in-memory CoreFileKit stand-in: enough for the append-only session and widget stores.
const files = new Map()
let nextFd = 1
const fds = new Map()
const disk = {
  OpenMode: { CREATE: 1, WRITE_ONLY: 2, APPEND: 4, TRUNC: 8 },
  mkdirSync() {},
  statSync(p) { if (!files.has(p)) throw Error('ENOENT ' + p); return { size: Buffer.byteLength(files.get(p)) } },
  readTextSync(p) { return files.get(p) || '' },
  openSync(p, mode) { const fd = nextFd++; fds.set(fd, { p, mode }); if (!files.has(p)) files.set(p, ''); return { fd } },
  writeSync(fd, s) { const f = fds.get(fd); const cur = files.get(f.p) || ''; files.set(f.p, (f.mode & 8) ? s : cur + s); return Buffer.byteLength(s) },
  fsyncSync() {},
  closeSync(fd) { fds.delete(fd) },
  listFileSync(p) { const out = []; for (const k of files.keys()) if (k.startsWith(p + '/')) out.push(k.substring(p.length + 1).split('/')[0]); return [...new Set(out)] },
  renameSync(a, b) { files.set(b, files.get(a)); files.delete(a) },
  unlinkSync(p) { files.delete(p) },
  rmdirSync(p) { for (const k of [...files.keys()]) if (k === p || k.startsWith(p + '/')) files.delete(k) }
}
globalThis.__veraModules = { '@kit.CoreFileKit': { fileIo: disk } }

const { InferenceMessage, InferenceOptions, InferencePrompt, InferenceSuffix, ModelInvocation } = loadVera('harness/model/Inference')
const { AgentSession } = loadVera('harness/session/AgentSession')
const { FileSessionStore, sessions: sharedSessions } = loadVera('harness/session/FileSessionStore')
const { ToolLoop } = loadVera('harness/ToolLoop')
const { ToolBox, ToolLoopPolicy, ToolLoopRequest, ClosingRound } = loadVera('harness/ToolContract')
const { CodeGenHarness, GenerationRequest } = loadVera('harness/CodeGenHarness')
const { widgets: ws } = loadVera('widgets/WidgetStore')
const { WidgetDevelopmentService, WidgetBuildCallbacks } = loadVera('widgets/WidgetDevelopmentService')
const { WidgetProposal } = loadVera('harness/tools/ProposeWidgetTool')
const { MessageRef } = loadVera('harness/session/SessionTypes')

function suffix(text, toolCalls = []) {
  const s = new InferenceSuffix()
  s.text = text
  s.finishReason = toolCalls.length > 0 ? 'tool_calls' : 'stop'
  s.toolCalls = toolCalls
  s.invocation = new ModelInvocation()
  return s
}

function gateway(responder) {
  const prompts = []
  return {
    prompts,
    available() { return true },
    usesLocal() { return false },
    hasExaKey() { return false },
    async complete(prompt, options) {
      prompts.push(prompt.messages.map(m => ({ role: m.role, content: m.content })))
      return { suffix: await responder(prompts.length, prompt, options) }
    }
  }
}

assert.equal(new InferencePrompt([InferenceMessage.system('s'), InferenceMessage.user('u')]).messages[1].content, 'u')
assert.throws(() => new InferencePrompt([InferenceMessage.tool('', 'x')]).validate(), /tool call id/)

;(async () => {
  // Outdated history: the log keeps every row, the model input excludes inactive turns.
  const s = new AgentSession('s1', 'test')
  s.appendContext(InferenceMessage.system('S'), 'agent_context')
  const t1 = s.beginTurn(InferenceMessage.user('old'))
  s.finishTurn(t1, InferenceMessage.assistant('old answer'), null, 'completed', '')
  s.markHistory([t1], [], 'outdated', 'retried')
  const t2 = s.beginTurn(InferenceMessage.user('new'))
  s.finishTurn(t2, InferenceMessage.assistant('new answer'), null, 'completed', '')
  assert.equal(s.allMessages().length, 5)
  assert.deepEqual(s.messagesForModel().map(m => m.content), ['S', 'new', 'new answer'])

  // Context revision compaction can replace an old prefix while retaining the full log.
  const source = s.appendContext(InferenceMessage.assistant('source'), 'agent_context')
  s.appendContextRevision([new MessageRef(s.id, 1), new MessageRef(s.id, source.messageId)], 'attempt')
  assert.deepEqual(s.messagesForModel().map(m => m.content), ['S', 'source'])

  // ToolLoop owns tool rounds and closing-round notes/answers in the session.
  const loopSession = new AgentSession('s2', 'test')
  loopSession.appendContext(InferenceMessage.system('S'), 'agent_context')
  let round = 0
  const gw = gateway(async () => {
    round++
    if (round === 1) return suffix('calling', [{ id: 'c1', name: 'echo', arguments: '{}' }])
    return suffix('last answer')
  })
  const tool = {
    name: 'echo', parallelSafe: true,
    declaration() { return {} }, need() { return 'need' }, async run() { return 'tool result' }
  }
  const policy = new ToolLoopPolicy(new InferenceOptions(100, false))
  policy.maxRounds = 1
  policy.closingRounds = [new ClosingRound('LAST ROUND', [], 'auto', 0)]
  await new ToolLoop(gw, new ToolBox().add(tool), policy).run(new ToolLoopRequest(loopSession, InferenceMessage.user('go')))
  const texts = loopSession.allMessages().map(m => m.body.role + ':' + m.body.content)
  assert.ok(texts.includes('tool:tool result'))
  assert.ok(texts.some(x => x.includes('LAST ROUND')))
  assert.ok(texts.includes('assistant:last answer'))
  assert.equal(loopSession.turns[0].state, 'completed')

  // CodeGen uses one durable session and recreates the current fresh-attempt prompt by compaction.
  const codeSession = new AgentSession('s3', 'codegen')
  const cg = gateway(async () => suffix('program'))
  const harness = new CodeGenHarness(cg, false)
  const req = new GenerationRequest()
  req.systemPrompt = 'SYS'
  req.userPrompt = 'write'
  await harness.run(codeSession, req, () => {})
  req.userPrompt = 'fix'
  req.previousSource = 'program'
  await harness.run(codeSession, req, () => {})
  assert.deepEqual(cg.prompts[1].map(m => m.role + ':' + m.content), ['system:SYS', 'assistant:program', 'user:fix'])
  assert.ok(codeSession.allMessages().length >= 6)

  // Append-only file replay and torn-tail tolerance.
  const store = new FileSessionStore()
  store.init('/mem')
  const durable = store.create('chat')
  durable.appendContext(InferenceMessage.system('SYS'), 'agent_context')
  const t = durable.beginTurn(InferenceMessage.user('hello'))
  durable.finishTurn(t, InferenceMessage.assistant('hi'), null, 'completed', '')
  const sessionPath = [...files.keys()].find(k => k.includes('/sessions/') && k.endsWith(durable.id + '.log'))
  files.set(sessionPath, files.get(sessionPath) + 'bad\t{not json}\n')
  const loaded = store.load(durable.id)
  assert.equal(loaded.messages.length, 3)
  assert.equal(loaded.messages[2].body.content, 'hi')

  // One widget-development session is reused by a refinement, which creates a second revision.
  sharedSessions.init('/mem')
  ws.init('/mem-w')
  const devSession = sharedSessions.create('widget-dev')
  const w = ws.createWidget(devSession.id)
  const r1 = ws.addRevision(w.widgetId, '', 'one', 'one', 'make it', 4)
  r1.status = 'ready'
  r1.source = 'SOURCE-1'
  r1.vbc2 = 'VBC-1'
  ws.updateRevision(w.widgetId, r1)
  ws.attach('chat', 4, w.widgetId, r1.revisionId, r1.stateKey)
  const proposal = new WidgetProposal()
  proposal.mode = 'refine'
  proposal.targetMessageId = 4
  proposal.description = 'two'
  proposal.request = 'two'
  const hello = fsNode.readFileSync(path.join(__dirname, 'examples/hello.vera'), 'utf8')
  const buildGw = gateway(async () => suffix(hello))
  const svc = new WidgetDevelopmentService()
  const result = await svc.build('chat', 0, 'change it', proposal, 'SYS', [], buildGw, new WidgetBuildCallbacks())
  assert.equal(result.ok, true)
  const after = ws.getWidget(w.widgetId)
  assert.equal(after.revisions.length, 2)
  assert.equal(ws.attachmentsForSession('chat').length, 1)

  console.log('agent-session: all checks PASS')
})().catch(e => { console.error(e.stack || e); process.exit(1) })
