import { OperationCancellation, throwIfCancelled } from '../OperationCancellation'
import {
  InferenceExecutionError, InferenceMessage, InferenceObserver, InferenceOptions, InferencePrompt, InferenceSuffix,
  InferenceToolCall
} from './model/Inference'
import type { ModelGateway } from './model/ModelGateway'
import {
  ClosingRound, GenerateProgress, ToolBox, ToolContext, ToolEntry, ToolLoopObserver, ToolLoopPolicy, ToolLoopRequest,
  ToolLoopResult, NO_TOOL_LOOP_OBSERVER
} from './ToolContract'
import { AgentSession } from './session/AgentSession'

class ToolCallBatch {
  results: string[] = []
  stopped: boolean = false
}

/** Task-agnostic streamed model + tool loop over one AgentSession. */
export class ToolLoop {
  private readonly gateway: ModelGateway
  private readonly toolBox: ToolBox
  private readonly policy: ToolLoopPolicy
  private readonly observer: ToolLoopObserver

  constructor(gateway: ModelGateway, toolBox: ToolBox, policy: ToolLoopPolicy,
      observer: ToolLoopObserver = NO_TOOL_LOOP_OBSERVER) {
    this.gateway = gateway
    this.toolBox = toolBox
    this.policy = policy
    this.observer = observer
  }

  async run(request: ToolLoopRequest, cancellation?: OperationCancellation): Promise<ToolLoopResult> {
    throwIfCancelled(cancellation)
    let session = request.session
    if (session.activeTurnId().length > 0) { throw new Error('Session already has an active turn') }
    let out = new ToolLoopResult()
    let turnId = session.beginTurn(request.input, 'user')
    if (this.policy.beforeModel !== null) { await this.policy.beforeModel!(session, turnId, request.input) }
    let toolCounts = new Map<string, number>()
    let groupCounts = new Map<string, number>()
    let round = 0
    let stillAsking = false
    try {
      while (this.policy.maxRounds === null || round < this.policy.maxRounds) {
        throwIfCancelled(cancellation)
        round++
        let options = this.policy.options.clone()
        options.tools = this.declarations(toolCounts, groupCounts, null)
        options.toolChoice = this.policy.toolChoice
        let suffix = await this.completeRound(session, options, round, turnId, cancellation)
        this.mergeSuffix(out, suffix)
        if (suffix.finishReason !== 'tool_calls' || suffix.toolCalls.length === 0) {
          stillAsking = false
          session.finishTurn(turnId, this.assistantOf(suffix), suffix.invocation.clone(), 'completed', '')
          return out
        }
        stillAsking = true
        let stopped = await this.dispatchRound(session, turnId, suffix, round, toolCounts, groupCounts,
          null, null, out, cancellation)
        if (stopped) {
          stillAsking = false
          session.finishTurn(turnId, null, null, 'stopped', 'a tool ended the turn')
          return out
        }
      }
      if (stillAsking && this.policy.maxRounds !== null) {
        if (this.policy.closingRounds.length > 0) {
          for (let closing of this.policy.closingRounds) {
            if (!stillAsking) { break }
            throwIfCancelled(cancellation)
            round++
            if (closing.note.length > 0) {
              session.appendContextMessage(turnId, InferenceMessage.system(closing.note), 'loop_policy')
            }
            let options = this.policy.options.clone()
            options.tools = this.declarations(toolCounts, groupCounts, closing.allowedTools)
            options.toolChoice = this.policy.toolChoice === 'none' ? 'none' : closing.toolChoice
            let suffix = await this.completeRound(session, options, round, turnId, cancellation)
            this.mergeSuffix(out, suffix)
            if (suffix.finishReason !== 'tool_calls' || suffix.toolCalls.length === 0) {
              stillAsking = false
              session.finishTurn(turnId, this.assistantOf(suffix), suffix.invocation.clone(), 'completed', '')
              return out
            }
            let stopped = await this.dispatchRound(session, turnId, suffix, round, toolCounts, groupCounts,
              closing.allowedTools, closing.maxCalls, out, cancellation)
            if (stopped) {
              stillAsking = false
              session.finishTurn(turnId, null, null, 'stopped', 'a tool ended the turn')
              return out
            }
            stillAsking = true
          }
        } else {
          throwIfCancelled(cancellation)
          round++
          let options = this.policy.options.clone()
          if (this.policy.exhaustedNote.length > 0) {
            session.appendContextMessage(turnId, InferenceMessage.user(this.policy.exhaustedNote), 'loop_policy')
          }
          options.tools = this.declarations(toolCounts, groupCounts, null)
          options.toolChoice = 'none'
          let suffix = await this.completeRound(session, options, round, turnId, cancellation)
          this.mergeSuffix(out, suffix)
          session.finishTurn(turnId, this.assistantOf(suffix), suffix.invocation.clone(), 'completed', '')
          return out
        }
      }
      session.finishTurn(turnId, null, null, 'completed', '')
      return out
    } catch (e) {
      if (e !== null && e !== undefined && (e as Error).name === 'OperationCancelledError') {
        session.finishTurn(turnId, null, null, 'cancelled', (e as Error).message)
      } else {
        session.finishTurn(turnId, null, null, 'failed', (e as Error).message)
      }
      throw e as Error
    }
  }

  private assistantOf(suffix: InferenceSuffix): InferenceMessage {
    return InferenceMessage.assistant(suffix.text ?? '', suffix.reasoning, suffix.toolCalls)
  }

  /** Execute a tool round, then commit its assistant call and all results as one session transaction. */
  private async dispatchRound(session: AgentSession, turnId: string, suffix: InferenceSuffix, round: number,
      toolCounts: Map<string, number>, groupCounts: Map<string, number>, allowedTools: string[] | null,
      maxCalls: number | null, out: ToolLoopResult, cancellation?: OperationCancellation): Promise<boolean> {
    out.toolRounds++
    let calls = suffix.toolCalls
    let toolStarted = Date.now()
    let names: string[] = []
    for (let call of calls) { names.push(call.name) }
    let intents = session.recordToolIntents(turnId, calls)
    let batch = await this.runCalls(calls, round, toolCounts, groupCounts, allowedTools, maxCalls, cancellation)
    throwIfCancelled(cancellation)
    let results: InferenceMessage[] = []
    let callIds: string[] = []
    for (let i = 0; i < calls.length; i++) {
      results.push(InferenceMessage.tool(calls[i].id, batch.results[i]))
      callIds.push(calls[i].id)
    }
    session.commitToolRound(turnId, this.assistantOf(suffix), suffix.invocation.clone(), results, callIds,
      intents)
    this.status('')
    console.info('VERA-T step tools ms=' + (Date.now() - toolStarted).toString() + ' src=' +
      (this.policy.traceSource.length > 0 ? this.policy.traceSource : 'model') + ' round=' + round.toString() +
      ' calls=' + names.join(','))
    if (batch.stopped) { out.stopRequested = true }
    return batch.stopped
  }

  /** One streamed request over the effective context of the session. */
  private async completeRound(session: AgentSession, options: InferenceOptions, round: number, turnId: string,
      cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    let progress = new GenerateProgress()
    progress.phase = 'request'
    progress.round = round
    this.report(progress)
    let inferenceObserver = options.observer
    let thinkingReported = false
    let wrapped: InferenceObserver = new InferenceObserver()
    wrapped.onText = (piece: string): void => {
      if (inferenceObserver !== null) { inferenceObserver.onText(piece) }
    }
    wrapped.onReasoning = (piece: string): void => {
      if (!thinkingReported) {
        thinkingReported = true
        let p = new GenerateProgress()
        p.phase = 'thinking'
        p.round = round
        this.report(p)
      }
      if (inferenceObserver !== null) { inferenceObserver.onReasoning(piece) }
    }
    wrapped.onActivity = (): void => {
      if (inferenceObserver !== null) { inferenceObserver.onActivity() }
    }
    options.observer = wrapped
    options.traceSource = this.policy.traceSource
    let messages = session.messagesForModel(this.policy.resolveExternalMessage !== null ?
      this.policy.resolveExternalMessage! : undefined)
    if (this.policy.transformPrompt !== null) {
      messages = this.policy.transformPrompt!(messages, options)
    }
    let prompt = new InferencePrompt(messages)
    let result = await this.gateway.complete(prompt, options, cancellation)
    let invocation = result.suffix.invocation.clone()
    this.observe((): void => { this.observer.onInvocation(invocation) })
    if (result.error !== undefined) { throw new InferenceExecutionError(result.error) }
    return result.suffix
  }

  private mergeSuffix(out: ToolLoopResult, suffix: InferenceSuffix): void {
    if (out.firstTimings.sentAt === 0 && out.firstTimings.endAt === 0 && out.firstTimings.bodyChars === 0) {
      out.firstTimings.copyFrom(suffix.invocation.timings)
    }
    out.usage.merge(suffix.invocation.usage)
    out.finishReason = suffix.finishReason
    out.finalAnswer = suffix.text ?? ''
  }

  private declarations(toolCounts: Map<string, number>, groupCounts: Map<string, number>,
      allowedTools: string[] | null): Record<string, Object>[] {
    let out: Record<string, Object>[] = []
    for (let entry of this.toolBox.entries()) {
      if (allowedTools !== null && allowedTools.indexOf(entry.tool.name) < 0) { continue }
      if (!this.hasBudget(entry, toolCounts, groupCounts)) { continue }
      out.push(entry.tool.declaration())
    }
    return out
  }

  private hasBudget(entry: ToolEntry, toolCounts: Map<string, number>, groupCounts: Map<string, number>): boolean {
    if (entry.maxCalls !== null && (toolCounts.get(entry.tool.name) ?? 0) >= entry.maxCalls) { return false }
    if (entry.group !== null && entry.group.maxCalls !== null &&
        (groupCounts.get(entry.group.name) ?? 0) >= entry.group.maxCalls) { return false }
    return true
  }

  private async runCalls(calls: InferenceToolCall[], round: number, toolCounts: Map<string, number>,
      groupCounts: Map<string, number>, allowedTools: string[] | null,
      maxCalls: number | null, cancellation?: OperationCancellation): Promise<ToolCallBatch> {
    let batch = new ToolCallBatch()
    let refused: string[] = []
    let dispatched = 0
    for (let call of calls) {
      let entry = this.toolBox.find(call.name)
      if (allowedTools !== null && allowedTools.indexOf(call.name) < 0) {
        refused.push('Tool not available in this round.')
        continue
      }
      if (entry !== undefined && !this.hasBudget(entry, toolCounts, groupCounts)) {
        refused.push(entry.exhaustedMessage)
        continue
      }
      if (maxCalls !== null && dispatched >= maxCalls) {
        refused.push('No more tool calls are allowed in this round.')
        continue
      }
      refused.push('')
      dispatched++
      if (entry !== undefined) {
        toolCounts.set(entry.tool.name, (toolCounts.get(entry.tool.name) ?? 0) + 1)
        if (entry.group !== null) { groupCounts.set(entry.group.name, (groupCounts.get(entry.group.name) ?? 0) + 1) }
      }
    }
    let separate = this.policy.toolRequiringSeparateRound
    if (separate.length > 0) {
      let hasOtherTool = false
      for (let i = 0; i < calls.length; i++) {
        let name = calls[i].name
        if (refused[i].length === 0 && name !== separate && this.toolBox.find(name) !== undefined) {
          hasOtherTool = true
          break
        }
      }
      if (hasOtherTool) {
        for (let i = 0; i < calls.length; i++) {
          if (refused[i].length === 0 && calls[i].name === separate) {
            refused[i] = 'Wait for the other tool results, then call this tool again in a separate round.'
          }
        }
      }
    }
    let contexts: ToolContext[] = []
    for (let i = 0; i < calls.length; i++) {
      let context = new ToolContext()
      context.round = round
      context.cancellation = cancellation
      context.local = this.gateway.usesLocal()
      context.status = (text: string): void => { this.status(text) }
      context.waiting = (text: string): void => {
        let p = new GenerateProgress()
        p.phase = text.length > 0 ? 'search' : 'tool'
        p.round = round
        p.tool = calls[i].name
        p.need = context.needForProgress
        p.waiting = text
        this.report(p)
      }
      contexts.push(context)
    }
    let results: string[] = new Array<string>(calls.length)
    let canParallel = this.policy.parallelTools && maxCalls === null
    if (canParallel) {
      for (let call of calls) {
        let entry = this.toolBox.find(call.name)
        if (entry !== undefined && !entry.tool.parallelSafe) { canParallel = false; break }
      }
    }
    if (canParallel) {
      let pending: Promise<void>[] = []
      for (let i = 0; i < calls.length; i++) {
        let index = i
        pending.push(Promise.resolve().then(async (): Promise<void> => {
          results[index] = await this.executeCall(calls[index], refused[index], contexts[index], cancellation)
        }))
      }
      await Promise.all(pending)
      batch.results = results
      for (let i = 0; i < contexts.length; i++) { if (contexts[i].stopLoop) { batch.stopped = true } }
      return batch
    }
    for (let i = 0; i < calls.length; i++) {
      throwIfCancelled(cancellation)
      if (batch.stopped) {
        results[i] = 'Not run: the turn ended.'
        continue
      }
      results[i] = await this.executeCall(calls[i], refused[i], contexts[i], cancellation)
      if (contexts[i].stopLoop) { batch.stopped = true }
    }
    batch.results = results
    return batch
  }

  private async executeCall(call: InferenceToolCall, refused: string, context: ToolContext,
      cancellation?: OperationCancellation): Promise<string> {
    if (refused.length > 0) { return refused }
    throwIfCancelled(cancellation)
    let entry = this.toolBox.find(call.name)
    let tool = entry !== undefined ? entry.tool : undefined
    let need = tool !== undefined ? tool.need(call) : ''
    context.needForProgress = need
    let progress = new GenerateProgress()
    progress.phase = 'tool'
    progress.round = context.round
    progress.tool = call.name
    progress.need = need
    this.report(progress)
    let startedAt = Date.now()
    let result = ''
    if (tool === undefined) {
      result = this.policy.unknownToolMessage
    } else {
      result = await tool.run(call, context)
    }
    throwIfCancelled(cancellation)
    let ms = Date.now() - startedAt
    this.observe((): void => { this.observer.onToolResult(context.round, call, need, result, ms) })
    return result
  }

  private report(progress: GenerateProgress): void {
    this.observe((): void => { this.observer.onProgress(progress) })
  }

  private status(text: string): void {
    this.observe((): void => { this.observer.onStatus(text) })
  }

  private observe(action: () => void): void {
    try {
      action()
    } catch (e) {
      console.warn('VERA-T observer failed: ' + (e as Error).message)
    }
  }
}
