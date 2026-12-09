#!/usr/bin/env node
'use strict'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const ts = process.env.VERA_TYPESCRIPT_PATH ? require(process.env.VERA_TYPESCRIPT_PATH) : require('typescript')
const root = path.resolve(__dirname, '../..')
const virtual = path.join(root, 'entry/src/main/ets/runtime/shared/Messages.ts').replace(/\\/g, '/')
const consumer = path.join(path.dirname(virtual), 'MessagesConsumer.ts').replace(/\\/g, '/')
const source = fs.readFileSync(virtual.replace(/\.ts$/, '.ets'), 'utf8')
const options = { strict: true, noEmit: true, skipLibCheck: true, target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS, moduleResolution: ts.ModuleResolutionKind.NodeJs }
const interfaces = {
  ProgramRef: ['vbc2:string', 'stamp:string'],
  AcquireOptions: ['mode:RuntimeMode', 'persistKey:string', 'seedState:string'],
  ActorHandle: ['appId:string', 'vmGeneration:number', 'leaseId:string'],
  DrawRequest: ['nodeId:number', 'entry:string', 'surfaceRevision:number'],
  SurfaceFrameEvent: ['elapsed:number', 'actions:string[]', 'draws:DrawRequest[]', 'loopStartedAt?:number', 'worldOnly?:boolean', 'worldStopping?:boolean'],
  SceneEventPayload: ['kind:string', 'body:string', 'other:string', 'x:number', 'y:number', 'z:number', 'speed:number', 'bodies:string[]', 'values:number[]', 'dir?:number[]'],
  InputPayload: ['kind:string', 'num:number', 'str:string', 'bool:boolean', 'phase:string', 'id:number', 'x:number', 'y:number', 'scene?:SceneEventPayload'],
  InputEvent: ['appId:string', 'vmGeneration:number', 'kind:string', 'action:string', 'payload:InputPayload', 'persist:boolean', 'draws:DrawRequest[]', 'skipIfSame?:boolean'],
  TickEvent: ['tickerId:string', 'action:string', 'elapsed:number'],
  SceneDraw: ['nodeId:number', 'spec:WorldSpec'],
  FrameEnvelope: ['appId:string', 'vmGeneration:number', 'frameSeq:number', 'appliedSeq:number', 'reveal:boolean', 'view:Object|null', 'gfx:Object[]', 'timing:number[]', 'scenes?:SceneDraw[]'],
  EffectRequest: ['appId:string', 'vmGeneration:number', 'effectId:number', 'kind:string', 'rawTarget:string', 'params:string[]', 'resultHandler:string', 'mode:string'],
  HostStateVersion: ['readonlyruntimeMode:RuntimeMode', 'readonlyvmGeneration:number', 'readonlystateRevision:number'],
  RevisionedFrameEnvelope: ['readonlyvmGeneration:number'],
  RevisionedEffectRequest: ['readonlyvmGeneration:number'],
  StateSnapshotEnvelope: ['readonlyappId:string', 'readonlyencoded:string'],
  AppSubscriber: ['onViewFrame(frame:RevisionedFrameEnvelope):void', 'onError(kind:string,message:string,inputSeq?:number):void', 'onStateSnapshot(encoded:string,snapshot?:StateSnapshotEnvelope):void', 'onStateSaved(projectId:string):void', 'onEffectRequest(effect:RevisionedEffectRequest):void', "onActorHandle?(handle:ActorHandle,reason?:'REPLACE'|'PROMOTE'):void", 'flushPendingInputFor(appId:string):void|Promise<void>', 'onMailboxWritable():void'],
  AcceptedAdmission: ["status:'ACCEPTED'", 'inputSeq?:number'],
  CoalescedAdmission: ["status:'COALESCED'"],
  BackpressureAdmission: ["status:'BACKPRESSURE'"],
  RejectedAdmission: ["status:'REJECTED'", 'reason:string']
}
const heritage = {
  RevisionedFrameEnvelope: ['extendsFrameEnvelope,HostStateVersion'],
  RevisionedEffectRequest: ['extendsEffectRequest,HostStateVersion'],
  StateSnapshotEnvelope: ['extendsHostStateVersion']
}
const aliases = {
  RuntimeMode: ["'PREVIEW'", "'LIVE_EPHEMERAL'", "'LIVE_PERSISTENT'"],
  HostOperationError: ["'LEASE_CONFLICT'", "'APP_ID_CONFLICT'", "'INVALID_HANDLE'", "'ACTOR_NOT_READY'", "'SUBSCRIBER_CONFLICT'"],
  AdmissionResult: ['AcceptedAdmission', 'CoalescedAdmission', 'BackpressureAdmission', 'RejectedAdmission']
}
let passed = 0
function test(name, fn) {
  try { fn(); passed++; console.log('PASS ' + name) }
  catch (error) { console.error('FAIL ' + name + '\n' + error.stack); process.exitCode = 1 }
}
function compact(node) { return node.getText().replace(/\s|;/g, '') }
const sourceCache = new Map()
let oldProgram
function typecheck(text) {
  const host = ts.createCompilerHost(options)
  const originalGet = host.getSourceFile.bind(host), originalExists = host.fileExists.bind(host)
  const files = new Map([[virtual, source], [consumer, text]])
  const ets = name => name.replace(/\.ts$/, '.ets')
  host.fileExists = name => files.has(name) || originalExists(name) || originalExists(name) || originalExists(ets(name))
  host.getSourceFile = (name, languageVersion, onError, shouldCreateNewSourceFile) => {
    if (files.has(name)) return ts.createSourceFile(name, files.get(name), languageVersion, true)
    if (sourceCache.has(name)) return sourceCache.get(name)
    const file = originalExists(ets(name))
      ? ts.createSourceFile(name, fs.readFileSync(ets(name), 'utf8'), languageVersion, true)
      : originalGet(name, languageVersion, onError, shouldCreateNewSourceFile)
    if (file) sourceCache.set(name, file)
    return file
  }
  const program = ts.createProgram([virtual, consumer], options, host, oldProgram)
  oldProgram = program
  return ts.getPreEmitDiagnostics(program).filter(d => d.category === ts.DiagnosticCategory.Error &&
    (!d.file || d.file.fileName === virtual || d.file.fileName === consumer))
}
const fixture = `
import * as M from './Messages'
const program: M.ProgramRef = { vbc2: 'encoded', stamp: 'sha256' }
const modes: M.RuntimeMode[] = ['PREVIEW', 'LIVE_EPHEMERAL', 'LIVE_PERSISTENT']
const options: M.AcquireOptions = { mode: modes[0], persistKey: '', seedState: '' }
const handle: M.ActorHandle = { appId: 'app', vmGeneration: 1, leaseId: 'opaque' }
const draw: M.DrawRequest = { nodeId: 7, entry: 'draw', surfaceRevision: 3 }
const surface: M.SurfaceFrameEvent = { elapsed: 16, actions: ['animate'], draws: [draw] }
const startedSurface: M.SurfaceFrameEvent = { ...surface, loopStartedAt: 1000 }
const numeric: M.InputPayload = { kind: 'NUMBER', num: 42, str: '', bool: false, phase: '', id: 0, x: 0, y: 0 }
const back: M.InputPayload = { ...numeric, num: 0 }
const bool: M.InputPayload = { ...numeric, kind: 'BOOLEAN', bool: true }
const string: M.InputPayload = { ...numeric, kind: 'STRING', str: 'hello' }
const pointer: M.InputPayload = { ...numeric, kind: 'POINTER', phase: 'down', id: 2, x: 12.5, y: 24 }
const payloads: M.InputPayload[] = [numeric, back, bool, string, pointer, { ...numeric, kind: 'NONE' }]
const input: M.InputEvent = { appId: 'app', vmGeneration: 1, kind: 'BACK', action: 'back', payload: back, persist: false, draws: [] }
const tick: M.TickEvent = { tickerId: 'clock', action: 'advance', elapsed: 16 }
const frame: M.FrameEnvelope = { appId: 'app', vmGeneration: 1, frameSeq: 2, appliedSeq: 1, reveal: true, view: null, gfx: [], timing: [1, 2, 3] }
const weakFrame: M.FrameEnvelope = { ...frame, view: { arbitrary: true }, gfx: [{ deliberatelyUntyped: true }] }
const sceneEvent: M.SceneEventPayload = { kind: 'hit', body: 'a', other: 'b', x: 1, y: 2, z: 3, speed: 4, bodies: ['a'], values: [6] }
const directedScene: M.SceneEventPayload = { ...sceneEvent, dir: [0.5, -0.25, 1] }
const scenePayload: M.InputPayload = { ...numeric, kind: 'SCENE', scene: directedScene }
const sceneInput: M.InputEvent = { ...input, kind: 'SCENE', payload: scenePayload, skipIfSame: true }
const sceneDraw: M.SceneDraw = { nodeId: 1, spec: { camera: null, floor: null, table: null, sky: null, bodies: [], zones: [], follow: null, blasts: [], bursts: [], droppedShots: 0, droppedPieces: 0 } }
const sceneFrame: M.FrameEnvelope = { ...frame, scenes: [sceneDraw] }
const worldFrame: M.SurfaceFrameEvent = { ...surface, worldOnly: true, worldStopping: true }
const effect: M.EffectRequest = { appId: 'app', vmGeneration: 1, effectId: 3, kind: 'intent', rawTarget: 'target', params: ['name', 'value'], resultHandler: 'done', mode: 'future' }
const version: M.HostStateVersion = { runtimeMode: 'LIVE_PERSISTENT', vmGeneration: 1, stateRevision: 3 }
const revisionedFrame: M.RevisionedFrameEnvelope = { ...sceneFrame, ...version }
const revisionedEffect: M.RevisionedEffectRequest = { ...effect, ...version }
const snapshot: M.StateSnapshotEnvelope = { ...version, appId: 'app', encoded: 'encoded' }
const subscriber: M.AppSubscriber = {
  onViewFrame(frame: M.RevisionedFrameEnvelope): void {},
  onError(kind: string, message: string, inputSeq?: number): void {},
  onStateSnapshot(encoded: string, snapshot?: M.StateSnapshotEnvelope): void {},
  onStateSaved(projectId: string): void {},
  onEffectRequest(effect: M.RevisionedEffectRequest): void {},
  flushPendingInputFor(appId: string): void {},
  onMailboxWritable(): void {}
}
const asyncSubscriber: M.AppSubscriber = { ...subscriber, flushPendingInputFor: async (appId: string): Promise<void> => {} }
const handleSubscriber: M.AppSubscriber = { ...subscriber, onActorHandle(handle: M.ActorHandle, reason?: 'REPLACE' | 'PROMOTE'): void {} }
const legacySnapshotSubscriber: M.AppSubscriber = { ...subscriber, onStateSnapshot(encoded: string): void {} }
const hostErrors: M.HostOperationError[] = ['LEASE_CONFLICT', 'APP_ID_CONFLICT', 'INVALID_HANDLE', 'ACTOR_NOT_READY', 'SUBSCRIBER_CONFLICT']
`
function check(name, text, valid = true) {
  test(name, () => {
    const errors = typecheck(fixture + '\n' + text)
    const formatted = ts.formatDiagnostics(errors, { getCurrentDirectory: () => root, getCanonicalFileName: f => f, getNewLine: () => '\n' })
    if (valid) assert.equal(errors.length, 0, formatted)
    else {
      assert(errors.length > 0, 'Invalid consumer unexpectedly accepted')
      assert(errors.every(d => d.file && d.file.fileName === consumer && d.start >= fixture.length), formatted)
    }
  })
}
test('exact exported plain boundary inventories', () => {
  const syntax = ts.createSourceFile(virtual, source, ts.ScriptTarget.Latest, true)
  assert(!/@ts-(ignore|expect-error|nocheck)/.test(source), 'Suppressed diagnostics')
  const imports = syntax.statements.filter(ts.isImportDeclaration)
  assert.equal(imports.length, 1)
  assert.equal(imports[0].moduleSpecifier.text, '../../vera/VeraScene')
  assert.equal(compact(imports[0].importClause), '{WorldSpec}')
  const declarations = syntax.statements.filter(node => !ts.isImportDeclaration(node))
  assert.deepEqual(declarations.map(s => s.name && s.name.text).sort(), [...Object.keys(interfaces), ...Object.keys(aliases)].sort())
  for (const node of declarations) {
    assert.deepEqual((node.modifiers || []).map(m => m.kind), [ts.SyntaxKind.ExportKeyword])
    assert(!node.typeParameters, node.name.text)
    assert.deepEqual((node.heritageClauses || []).map(compact), heritage[node.name.text] || [], node.name.text)
    if (ts.isInterfaceDeclaration(node)) {
      assert(Object.hasOwn(interfaces, node.name.text))
      assert(node.members.every(m => ts.isPropertySignature(m) || ts.isMethodSignature(m)))
      assert.deepEqual(node.members.map(compact).sort(), interfaces[node.name.text].slice().sort(), node.name.text)
    } else {
      assert(ts.isTypeAliasDeclaration(node) && Object.hasOwn(aliases, node.name.text))
      assert(ts.isUnionTypeNode(node.type))
      assert.deepEqual(node.type.types.map(compact).sort(), aliases[node.name.text].slice().sort(), node.name.text)
    }
  }
})
check('representative scalar payloads, separate tick, weak Object frames and both flush implementations', '')
check('subscriber call and return contracts', `
subscriber.onViewFrame(revisionedFrame); subscriber.onError('trap', 'message'); subscriber.onError('trap', 'message', 4)
subscriber.onStateSnapshot('encoded'); subscriber.onStateSnapshot('encoded', snapshot); subscriber.onStateSaved('project'); subscriber.onEffectRequest(revisionedEffect)
subscriber.onActorHandle?.(handle); handleSubscriber.onActorHandle?.(handle, 'REPLACE'); handleSubscriber.onActorHandle?.(handle, 'PROMOTE')
subscriber.onMailboxWritable()
const flushed: void | Promise<void> = subscriber.flushPendingInputFor('app')
const callbacks: void[] = [subscriber.onViewFrame(revisionedFrame), subscriber.onError('trap', 'message'), subscriber.onStateSnapshot('encoded', snapshot), subscriber.onStateSaved('project'), subscriber.onEffectRequest(revisionedEffect), subscriber.onMailboxWritable()]
const hostVersions: M.HostStateVersion[] = [revisionedFrame, revisionedEffect, snapshot]
const rawFrame: M.FrameEnvelope = revisionedFrame
const rawEffect: M.EffectRequest = revisionedEffect
`)
check('named admissions and exhaustive narrowing', `
const accepted: M.AcceptedAdmission = { status: 'ACCEPTED', inputSeq: 1 }
const noInput: M.AcceptedAdmission = { status: 'ACCEPTED' }
const coalesced: M.CoalescedAdmission = { status: 'COALESCED' }
const blocked: M.BackpressureAdmission = { status: 'BACKPRESSURE' }
const rejected: M.RejectedAdmission = { status: 'REJECTED', reason: 'closed' }
const admissions: M.AdmissionResult[] = [accepted, noInput, coalesced, blocked, rejected]
function inspect(result: M.AdmissionResult): number | undefined {
  switch (result.status) {
    case 'ACCEPTED': return result.inputSeq
    case 'REJECTED': const reason: string = result.reason; return undefined
    case 'COALESCED': case 'BACKPRESSURE': return undefined
    default: const exhaustive: never = result; return exhaustive
  }
}
`)
const invalid = [
  ['invalid mode', `const bad: M.RuntimeMode = 'LIVE'`],
  ['missing acquire state', `const bad: M.AcquireOptions = { mode: 'PREVIEW', persistKey: '' }`],
  ['invalid host error', `const bad: M.HostOperationError = 'UNKNOWN'`],
  ['string pointer id', `const bad: M.InputPayload = { ...pointer, id: '2' }`],
  ['string numeric payload', `const bad: M.InputPayload = { ...numeric, num: '42' }`],
  ['numeric bool payload', `const bad: M.InputPayload = { ...bool, bool: 1 }`],
  ['numeric string payload', `const bad: M.InputPayload = { ...string, str: 1 }`],
  ['numeric pointer phase', `const bad: M.InputPayload = { ...pointer, phase: 0 }`],
  ['string pointer coordinate', `const bad: M.InputPayload = { ...pointer, x: '12' }`],
  ['missing scalar inventory', `const bad: M.InputPayload = { kind: 'number', num: 0 }`],
  ['tick is not input', `const bad: M.InputEvent = tick`],
  ['string tick elapsed', `const bad: M.TickEvent = { ...tick, elapsed: '16' }`],
  ['string draw node', `const bad: M.DrawRequest = { ...draw, nodeId: '7' }`],
  ['missing draw revision', `const bad: M.DrawRequest = { nodeId: 7, entry: 'draw' }`],
  ['string draw revision', `const bad: M.DrawRequest = { ...draw, surfaceRevision: '3' }`],
  ['string surface loop start', `const bad: M.SurfaceFrameEvent = { ...surface, loopStartedAt: '1000' }`],
  ['string timing', `const bad: M.FrameEnvelope = { ...frame, timing: ['1'] }`],
  ['string scene coordinate', `const bad: M.SceneEventPayload = { ...sceneEvent, z: '3' }`],
  ['numeric scene body', `const bad: M.SceneEventPayload = { ...sceneEvent, body: 1 }`],
  ['numeric scene bodies', `const bad: M.SceneEventPayload = { ...sceneEvent, bodies: [1] }`],
  ['string scene values', `const bad: M.SceneEventPayload = { ...sceneEvent, values: ['6'] }`],
  ['incomplete scene', `const bad: M.InputPayload = { ...numeric, scene: { kind: 'hit' } }`],
  ['string skipIfSame', `const bad: M.InputEvent = { ...input, skipIfSame: 'true' }`],
  ['string worldOnly', `const bad: M.SurfaceFrameEvent = { ...surface, worldOnly: 'true' }`],
  ['numeric worldStopping', `const bad: M.SurfaceFrameEvent = { ...surface, worldStopping: 1 }`],
  ['string scene node', `const bad: M.SceneDraw = { ...sceneDraw, nodeId: '1' }`],
  ['untyped scene spec', `const bad: M.SceneDraw = { ...sceneDraw, spec: {} }`],
  ['null scenes', `const bad: M.FrameEnvelope = { ...frame, scenes: [null] }`],
  ['null gfx element', `const bad: M.FrameEnvelope = { ...frame, gfx: [null] }`],
  ['Map effect params', `const bad: M.EffectRequest = { ...effect, params: new Map<string, string>() }`],
  ['RuntimeValue effect params', `interface RuntimeValue { tag: number; value: string }; const values: RuntimeValue[] = [{ tag: 1, value: 'x' }]; const bad: M.EffectRequest = { ...effect, params: values }`],
  ['nested effect params', `const bad: M.EffectRequest = { ...effect, params: [['name', 'value']] }`],
  ['missing rejection reason', `const bad: M.AdmissionResult = { status: 'REJECTED' }`],
  ['invalid admission status', `const bad: M.AdmissionResult = { status: 'OK', inputSeq: 1 }`],
  ['string admitted sequence', `const bad: M.AdmissionResult = { status: 'ACCEPTED', inputSeq: '1' }`],
  ['unnarrowed admitted sequence', `function bad(result: M.AdmissionResult) { return result.inputSeq }`],
  ['optional admitted sequence', `function bad(result: M.AcceptedAdmission): number { return result.inputSeq }`],
  ['subscriber wrong frame', `subscriber.onViewFrame(input)`],
  ['subscriber wrong error sequence', `subscriber.onError('trap', 'message', '1')`],
  ['subscriber wrong snapshot', `subscriber.onStateSnapshot(frame)`],
  ['subscriber wrong saved id', `subscriber.onStateSaved(1)`],
  ['subscriber wrong effect', `subscriber.onEffectRequest(frame)`],
  ['subscriber unrevisioned frame', `subscriber.onViewFrame(frame)`],
  ['subscriber unrevisioned effect', `subscriber.onEffectRequest(effect)`],
  ['subscriber wrong snapshot envelope', `subscriber.onStateSnapshot('encoded', frame)`],
  ['subscriber missing actor handle', `subscriber.onActorHandle?.()`],
  ['subscriber wrong actor handle', `subscriber.onActorHandle?.(frame)`],
  ['subscriber wrong actor handle reason', `subscriber.onActorHandle?.(handle, 'RECOVER')`],
  ['subscriber optional actor handle', `subscriber.onActorHandle(handle)`],
  ['unrevisioned frame DTO', `const bad: M.RevisionedFrameEnvelope = frame`],
  ['unrevisioned effect DTO', `const bad: M.RevisionedEffectRequest = effect`],
  ['missing snapshot encoding', `const bad: M.StateSnapshotEnvelope = { ...version, appId: 'app' }`],
  ['missing snapshot app id', `const bad: M.StateSnapshotEnvelope = { ...version, encoded: 'encoded' }`],
  ['numeric snapshot encoding', `const bad: M.StateSnapshotEnvelope = { ...snapshot, encoded: 1 }`],
  ['numeric snapshot app id', `const bad: M.StateSnapshotEnvelope = { ...snapshot, appId: 1 }`],
  ['readonly snapshot encoding', `snapshot.encoded = 'changed'`],
  ['readonly snapshot app id', `snapshot.appId = 'other'`],
  ['subscriber missing flush app id', `subscriber.flushPendingInputFor()`],
  ['subscriber wrong flush result', `const bad: M.AppSubscriber = { ...subscriber, flushPendingInputFor: async (appId: string): Promise<number> => 1 }`],
  ['subscriber writable takes no args', `subscriber.onMailboxWritable('app')`],
  ['subscriber method required', `const { onMailboxWritable, ...rest } = subscriber; const bad: M.AppSubscriber = rest`]
]
for (const [type, value] of [['HostStateVersion', 'version'], ['RevisionedFrameEnvelope', 'revisionedFrame'],
  ['RevisionedEffectRequest', 'revisionedEffect'], ['StateSnapshotEnvelope', 'snapshot']]) {
  for (const [field, invalidValue] of [['runtimeMode', "'LIVE'"], ['vmGeneration', "'1'"], ['stateRevision', "'3'"]]) {
    invalid.push([type + ' rejects invalid ' + field, `const bad: M.${type} = { ...${value}, ${field}: ${invalidValue} }`])
    invalid.push([type + ' requires ' + field, `const { ${field}, ...rest } = ${value}; const bad: M.${type} = rest`])
    invalid.push([type + ' readonly ' + field, `${value}.${field} = ${field === 'runtimeMode' ? "'PREVIEW'" : '2'}`])
  }
}
for (const status of ['COALESCED', 'BACKPRESSURE', 'REJECTED']) {
  invalid.push([status + ' forbids sequence', `const bad: M.AdmissionResult = { status: '${status}', inputSeq: 1${status === 'REJECTED' ? ", reason: 'closed'" : ''} }`])
  invalid.push([status + ' narrowed sequence absent', `function bad(result: M.AdmissionResult) { if (result.status === '${status}') return result.inputSeq }`])
}
for (const type of ['InputEvent', 'TickEvent', 'SurfaceFrameEvent']) {
  const value = { InputEvent: 'input', TickEvent: 'tick', SurfaceFrameEvent: 'surface' }[type]
  for (const field of ['inSeq', 'inputSeq', 'leaseId']) invalid.push([type + ' rejects stale ' + field, `const bad: M.${type} = { ...${value}, ${field}: ${field === 'leaseId' ? "'opaque'" : '1'} }`])
}
for (const [name, text] of invalid) check(name, text, false)
test('type-only source emits no runtime declarations or imports', () => {
  const compiled = ts.transpileModule(source, { fileName: virtual, compilerOptions: options, reportDiagnostics: true })
  assert.equal((compiled.diagnostics || []).filter(d => d.category === ts.DiagnosticCategory.Error).length, 0)
  const exports = {}
  new Function('exports', 'require', compiled.outputText)(exports, () => { throw Error('Unexpected runtime import') })
  assert.deepEqual(Object.getOwnPropertyNames(exports), ['__esModule'])
  assert.equal(exports.__esModule, true)
})
console.log(`${passed}/${invalid.length + 5} runtime message contract cases passed`)
