import { extractVeraSource } from '../codewriter/pipelines/SourceText'
import { OperationCancellation, throwIfCancelled } from '../OperationCancellation'
import {
  InferenceMessage, InferenceObserver, InferenceOptions, InferenceToolCall, ModelInvocation
} from './model/Inference'
import type { ModelGateway } from './model/ModelGateway'
import {
  ToolLoopPolicy, ToolLoopRequest, ToolLoopResult, GenerateProgress, ToolBox, ToolLoopObserver, NO_TOOL_LOOP_OBSERVER
} from './ToolContract'
import { DiscoveryTool } from './tools/DiscoveryTool'
import { UiSearchTool } from './tools/UiSearchTool'
import { WebSearchTool } from './tools/WebSearchTool'
import { ToolLoop } from './ToolLoop'
import { SEARCH_NOTE_GEN, MAX_SEARCHES_GEN, traceTool, SDK_TOOL_NAME, INTENT_TOOL_NAME } from './Discovery'
import { localMessages, localAdapterFor } from '../codewriter/local/LocalPrompt'
import { localSignatures } from '../codewriter/local/LocalSignatures'
import { localModelConfig } from './model/local/LocalModelConfig'
import { AgentSession } from './session/AgentSession'
import { MessageRef } from './session/SessionTypes'

const GENERATION_MAX_TOKENS: number = 32768
const MAX_TOOL_ROUNDS: number = 4
const EXHAUSTED_NOTE: string = 'The lookup budget is used up. Do not call or write out any tool call. ' +
  'Write the complete program now from the results you already have; where something is still unknown, ' +
  'use what the catalogue offers and show the limitation in the app.'

/** Input to the code-generation workflow; task-specific, not a model-layer request. */
export class GenerationRequest {
  systemPrompt: string = ''
  baseLanguage: string = ''
  userPrompt: string = ''
  maxTokens: number = GENERATION_MAX_TOKENS
  temperature: number = 0.2
  previousSource: string = ''
  /** previousSource failed to compile and the reply is SEARCH/REPLACE edits to it (VeraRepair), returned raw. */
  repairByEdit: boolean = false
  toolsOff: boolean = false
  uiSelected: string[] = []
  uiTool: boolean = true
  /** Widget development supplies its own context revision; ordinary generation compacts per attempt. */
  autoCompact: boolean = true
}

/** Code generation over the shared task-agnostic tool loop, in one caller-owned durable session. */
export class CodeGenHarness {
  private readonly gateway: ModelGateway
  private readonly thinking: boolean

  constructor(gateway: ModelGateway, thinking: boolean) {
    this.gateway = gateway
    this.thinking = thinking
  }

  /** Make the session's active context match this attempt's fresh request without deleting prior attempts. */
  private prepareAttempt(session: AgentSession, state: GenerationRequest, canSearch: boolean): void {
    let systemText = (canSearch ? SEARCH_NOTE_GEN : '') + state.systemPrompt
    let systemMessage: InferenceMessage | null = null
    for (let message of session.messages) {
      if (message.body.role === 'system' && message.origin === 'agent_context') { systemMessage = message.body }
    }
    if (systemMessage === null) {
      let added = session.appendContext(InferenceMessage.system(systemText), 'agent_context')
      systemMessage = added.body
    }
    let systemRefs: MessageRef[] = []
    for (let message of session.messages) {
      if (message.body.role === 'system' && message.origin === 'agent_context') {
        systemRefs.push(new MessageRef(session.id, message.messageId))
      }
    }
    if (!state.autoCompact) { return }
    let hadConversation = false
    for (let message of session.messages) {
      if (message.turnId.length > 0) { hadConversation = true; break }
    }
    if (hadConversation || state.previousSource.length > 0) {
      let items: MessageRef[] = systemRefs.slice()
      if (state.previousSource.length > 0) {
        let source = session.appendContext(InferenceMessage.assistant(state.previousSource), 'agent_context')
        items.push(new MessageRef(session.id, source.messageId))
      }
      session.appendContextRevision(items, 'attempt-context')
    }
  }

  async run(session: AgentSession, request: GenerationRequest, onToken: (token: string) => void,
      observer: ToolLoopObserver = NO_TOOL_LOOP_OBSERVER,
      cancellation?: OperationCancellation): Promise<ToolLoopResult> {
    throwIfCancelled(cancellation)
    let state = JSON.parse(JSON.stringify(request)) as GenerationRequest
    if (!this.gateway.available()) {
      throw new Error('No cloud API key. Send one with: aa start -a EntryAbility -b com.vera.probe.dyn --ps deepseekKey <key> (or --ps cloudKey <key>)')
    }
    let canSearch = this.gateway.hasExaKey()
    let local = this.gateway.usesLocal()
    this.prepareAttempt(session, state, canSearch)
    let input = InferenceMessage.user(state.userPrompt)
    let toolBox = new ToolBox()
      .add(new DiscoveryTool(SDK_TOOL_NAME))
      .add(new DiscoveryTool(INTENT_TOOL_NAME))
    if (state.uiTool) { toolBox.add(new UiSearchTool(state.uiSelected)) }
    if (canSearch) { toolBox.add(new WebSearchTool(), { maxCalls: MAX_SEARCHES_GEN }) }
    let options = new InferenceOptions(state.maxTokens, this.thinking && !local)
    options.temperature = state.temperature
    options.label = 'gen'
    let textObserver: InferenceObserver = new InferenceObserver()
    textObserver.onText = (piece: string): void => { onToken(piece) }
    options.observer = textObserver
    let policy = new ToolLoopPolicy(options)
    policy.traceSource = 'gen'
    policy.maxRounds = MAX_TOOL_ROUNDS
    policy.exhaustedNote = EXHAUSTED_NOTE
    policy.toolChoice = (state.repairByEdit || state.toolsOff) ? 'none' : 'auto'
    if (local) {
      policy.transformPrompt = (messages: InferenceMessage[], callOptions: InferenceOptions): InferenceMessage[] => {
        let out = localMessages(messages, state.baseLanguage.length > 0 ? [state.baseLanguage] : [],
          localModelConfig.release.formOnly)
        if (localModelConfig.release.requestsV2) { out = localSignatures.withSignatures(out) }
        let adapter = localAdapterFor(out, localModelConfig.release.adapters.map((a): string => a.name))
        callOptions.modelAdapter = adapter
        return out
      }
    }
    let forwarded: ToolLoopObserver = new ToolLoopObserver()
    forwarded.onStatus = (text: string): void => { observer.onStatus(text) }
    forwarded.onProgress = (progress: GenerateProgress): void => { observer.onProgress(progress) }
    forwarded.onInvocation = (invocation: ModelInvocation): void => { observer.onInvocation(invocation) }
    forwarded.onToolResult = (round: number, call: InferenceToolCall, need: string, result: string, ms: number): void => {
      traceTool(policy.traceSource, round, call.name, need, Date.now() - ms, result)
      observer.onToolResult(round, call, need, result, ms)
    }
    let conv = new ToolLoop(this.gateway, toolBox, policy, forwarded)
    let out = await conv.run(new ToolLoopRequest(session, input), cancellation)
    throwIfCancelled(cancellation)
    out.finalAnswer = state.repairByEdit ? out.finalAnswer.trim() : extractVeraSource(out.finalAnswer)
    return out
  }
}
