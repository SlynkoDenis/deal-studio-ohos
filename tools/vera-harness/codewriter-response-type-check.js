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
const generateOperation = pageSource.match(/^class GenerateOperation extends OperationController \{[\s\S]*?^\}/m)[0]
const source = `
import { CodeResponse, CodeRequestHandler, CodeRequestRouter, CodeWritingStages, FunctionBodiesRequest, FunctionBodiesResponse, FunctionBodiesRepairRequest, FunctionBodiesRepairResponse, SectionInitialRequest, SectionInitialResponse, WidgetInitialRequest, WidgetInitialResponse, ProgramEditRequest, ProgramEditResponse, ProgramRepairRequest, ProgramRepairResponse } from './routing/CodeRequestRouter'
import { GENERATION_MAX_TOKENS, generateProgramCandidate, GenerationResult, GenerationProgress } from '../harness/AppGeneration'
import { promptCodeWritingStages } from './routing/implementations/DefaultCodeRequestRouter'
import { createApplicationCodeRequestHandler } from './CodeRequestHandlers'
import { inferencePrompt, InferenceOptions, InferenceServer, InferenceSuffix } from './inference/InferenceServer'
import { CloudChatCompletions } from '../CloudChatCompletions'
import { cloudCompletionSettings } from '../SettingsStore'
import { OperationController, throwIfCancelled } from '../OperationCancellation'
import { AppModelCalls } from '../harness/AppModelCalls'
declare const ensureCapabilities: (host: any) => Promise<void>
${generateOperation}
class GenerateCallModel {
  [key: string]: any
  handleCodeRequest?: CodeRequestHandler
  ${callModel}
}
declare const inference: InferenceServer
async function check(router: CodeRequestRouter, handler: CodeRequestHandler) {
  const bodies: FunctionBodiesResponse = await router.handleCodeRequest(new FunctionBodiesRequest(100))
  const repaired: FunctionBodiesRepairResponse = await handler(new FunctionBodiesRepairRequest(100))
  const owner = new OperationController()
  const options = new InferenceOptions(GENERATION_MAX_TOKENS, true)
  const engine = new CloudChatCompletions(cloudCompletionSettings())
  const executor: InferenceServer = engine
  const raw: InferenceSuffix = await executor.complete(inferencePrompt('system', 'user'), options, owner)
  // @ts-expect-error Cancellation belongs to the operation, not the inference engine.
  engine.stop()
  const candidate: GenerationResult = await generateProgramCandidate('system', 'user', '', 'language', options, () => {}, owner)
  candidate.text; candidate.toolRounds
  // @ts-expect-error A generation result is not a typed writing-stage request.
  await handler(candidate)
  // @ts-expect-error A raw inference suffix is not a generation result.
  const wrongCandidate: GenerationResult = raw
  const widget: WidgetInitialResponse = await handler(new WidgetInitialRequest(100))
  const section: SectionInitialResponse = await handler(new SectionInitialRequest(100))
  const edit: ProgramEditResponse = await handler(new ProgramEditRequest(2048))
  const repair: ProgramRepairResponse = await handler(new ProgramRepairRequest(2048))
  edit.format; repair.format
  // @ts-expect-error Edit and repair are different operation results.
  const wrongProgramResponse: ProgramRepairResponse = edit
  bodies.holeBodies; repaired.holeBodies; raw.reasoning; raw.toolCalls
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
  const slots = new CodeWritingStages()
  // @ts-expect-error A slot cannot be wired to an implementation returning the wrong response.
  slots.functionBodies = {handle: async () => new WidgetInitialResponse()}
  // @ts-expect-error A text slot cannot return another text operation's response.
  slots.sectionInitial = {handle: async () => new WidgetInitialResponse()}
  // @ts-expect-error Program-repair slots cannot return program-edit responses.
  slots.programRepair = {handle: async () => new ProgramEditResponse()}
  const configured: CodeRequestRouter = new CodeRequestRouter(inference, slots)
  const defaults: CodeRequestRouter = new CodeRequestRouter(inference, promptCodeWritingStages())
  const typedDefault: FunctionBodiesResponse = await defaults.handleCodeRequest(new FunctionBodiesRequest(100))
  const typedCompatibility: SectionInitialResponse = await createApplicationCodeRequestHandler(inference)(new SectionInitialRequest(100))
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
console.log('PASS host type proof: typed router responses, generation versus inference results, and wrong-slot rejection; no model calls')
