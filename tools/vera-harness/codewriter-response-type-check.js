'use strict'
// Host TypeScript contract proof only; not an ArkTS SDK/device compatibility test.
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const ts = process.env.VERA_TYPESCRIPT_PATH ? require(process.env.VERA_TYPESCRIPT_PATH) : require('typescript')
const root = path.resolve(__dirname, '../../entry/src/main/ets/vera/codewriter')
const fixture = path.join(root, '__response_contract_check.ts')
const pageSource = fs.readFileSync(path.resolve(root, '../../pages/GeneratePage.ets'), 'utf8')
const callModel = pageSource.match(/^  private async callModel\([\s\S]*?^  \}/m)[0]
const source = `
import { CodeResponse, CodeRequestHandler, CodeRequestRouter, CodeRequestPipelines, FunctionBodiesRequest, FunctionBodiesResponse, FunctionBodiesRepairRequest, FunctionBodiesRepairResponse, SectionInitialRequest, SectionInitialResponse, WidgetInitialRequest, WidgetInitialResponse, ConversationTurnRequest, ConversationTurnResponse, ProgramInitialRequest, ProgramInitialResponse, ProgramEditRequest, ProgramEditResponse, ProgramRepairRequest, ProgramRepairResponse } from './routing/CodeRequestRouter'
import { createDefaultRouter } from './routing/implementations/DefaultCodeRequestRouter'
import { createApplicationCodeRequestHandler } from './CodeRequestHandlers'
import { InferenceServer } from './inference/InferenceServer'
import { createReplacementProgramRouter } from './routing/implementations/ReplacementProgramRouter'
import { GenerateRequest, GenerateResult, engine } from '../LlamaEngine'
import type { GenerateProgress } from '../DeepSeekEngine'
import { OperationCancellation, OperationController, throwIfCancelled } from '../OperationCancellation'
import { LlamaPrefixInferenceServer } from './inference/implementations/LlamaPrefixInferenceServer'
declare const MODE_DEEPSEEK: string
declare const DEEPSEEK_GENERATION_MAX_TOKENS: number
declare const ensureCapabilities: (host: any) => Promise<void>
declare const deepseek: any
declare const generateProgram: (request: GenerateRequest, onToken: (token: string) => void, onProgress?: (progress: GenerateProgress) => void, cancellation?: OperationCancellation, thinking?: boolean) => Promise<GenerateResult>
declare const applyRepair: (source: string, text: string) => {source: string, error: string}
class GenerateCallModel {
  [key: string]: any
  handleCodeRequest?: CodeRequestHandler
  programWriter?: CodeRequestHandler
  ${callModel}
}
declare const inference: InferenceServer
async function check(router: CodeRequestRouter, handler: CodeRequestHandler) {
  const bodies: FunctionBodiesResponse = await router.handleCodeRequest(new FunctionBodiesRequest(100))
  const repaired: FunctionBodiesRepairResponse = await handler(new FunctionBodiesRepairRequest(100))
  const conversation: ConversationTurnResponse = await handler(new ConversationTurnRequest(100))
  const widget: WidgetInitialResponse = await handler(new WidgetInitialRequest(100))
  const section: SectionInitialResponse = await handler(new SectionInitialRequest(100))
  const programRouter = createReplacementProgramRouter(inference)
  const initial: ProgramInitialResponse = await programRouter.handleCodeRequest(new ProgramInitialRequest(2048))
  const edit: ProgramEditResponse = await programRouter.handleCodeRequest(new ProgramEditRequest(2048))
  const repair: ProgramRepairResponse = await programRouter.handleCodeRequest(new ProgramRepairRequest(2048))
  edit.format; repair.format
  // @ts-expect-error Initial generation and repair are different operation results.
  const wrongProgramResponse: ProgramRepairResponse = initial
  bodies.holeBodies; repaired.holeBodies; conversation.reasoning; conversation.toolCalls
  section.metadata.inputTokens
  // @ts-expect-error Widgets do not expose function bodies.
  widget.holeBodies
  // @ts-expect-error Sections do not expose tool calls.
  section.toolCalls
  // @ts-expect-error Usage is metadata, not operation output.
  section.inputTokens
  // @ts-expect-error Initial and repair responses are nominally distinct.
  const wrongBodyResponse: FunctionBodiesRepairResponse = bodies
  // @ts-expect-error Even text-only operations have distinct response identities.
  const wrongTextResponse: WidgetInitialResponse = section
  // @ts-expect-error A function request cannot produce a widget response.
  const wrongRequestResult: WidgetInitialResponse = await handler(new FunctionBodiesRequest(100))
  const slots = new CodeRequestPipelines()
  // @ts-expect-error A slot cannot be wired to an implementation returning the wrong response.
  slots.functionBodies = {handle: async () => new WidgetInitialResponse()}
  // @ts-expect-error A text slot cannot return another text operation's response.
  slots.sectionInitial = {handle: async () => new WidgetInitialResponse()}
  // @ts-expect-error Program-initial slots cannot return program-edit responses.
  slots.programInitial = {handle: async () => new ProgramEditResponse()}
  const configured: CodeRequestRouter = new CodeRequestRouter(inference, slots)
  const defaults: CodeRequestRouter = createDefaultRouter(inference)
  const typedDefault: FunctionBodiesResponse = await defaults.handleCodeRequest(new FunctionBodiesRequest(100))
  const typedCompatibility: ConversationTurnResponse = await createApplicationCodeRequestHandler(inference)(new ConversationTurnRequest(100))
}
`
const options = {noEmit: true, strict: true, target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS,
  allowNonTsExtensions: true, skipLibCheck: true}
const host = ts.createCompilerHost(options)
const getSource = host.getSourceFile.bind(host)
host.getSourceFile = (file, version, onError, createNew) => file === fixture
  ? ts.createSourceFile(file, source, version, true, ts.ScriptKind.TS)
  : file.endsWith('.ets') ? ts.createSourceFile(file, fs.readFileSync(file, 'utf8'), version, true, ts.ScriptKind.TS)
    : getSource(file, version, onError, createNew)
host.resolveModuleNames = (names, containingFile) => names.map(name => {
  if (name.startsWith('.')) {
    const file = path.resolve(path.dirname(containingFile), name + '.ets')
    if (fs.existsSync(file)) return {resolvedFileName: file, extension: ts.Extension.Ts}
  }
  return ts.resolveModuleName(name, containingFile, options, host).resolvedModule
})
const program = ts.createProgram([fixture], options, host)
const diagnostics = ts.getPreEmitDiagnostics(program).filter(d => !d.file || d.file.fileName.startsWith(root))
assert.equal(diagnostics.length, 0, ts.formatDiagnosticsWithColorAndContext(diagnostics, {
  getCanonicalFileName: file => file, getCurrentDirectory: () => process.cwd(), getNewLine: () => '\n'
}))
console.log('PASS host type proof: request/response inference through router, configured/default/compatibility handlers, nominal operation outputs and wrong-slot rejection; no inference')
