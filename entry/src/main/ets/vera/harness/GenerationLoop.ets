import { OperationCancellation, cancellationError, throwIfCancelled } from '../OperationCancellation'
import { InferenceServer, InferencePrompt, InferenceOptions, InferenceSuffix, copyInferenceOptions, validateInferencePrompt } from '../codewriter/inference/InferenceServer'

export class GenerationToolResults {
  readonly content: string
  readonly reasoning: string
  readonly results: string[]

  constructor(content: string, reasoning: string, results: string[]) {
    this.content = content
    this.reasoning = reasoning
    this.results = results
  }
}

export interface GenerationLoopPolicy {
  beforeTurn(round: number, options: InferenceOptions): Record<string, Object> | undefined
  afterTurn(round: number, suffix: InferenceSuffix, options: InferenceOptions): Promise<GenerationToolResults | null>
}

export async function runGenerationLoop(prompt: InferencePrompt, options: InferenceOptions, executor: InferenceServer,
    cancellation: OperationCancellation, policy: GenerationLoopPolicy): Promise<InferenceSuffix> {
  throwIfCancelled(cancellation)
  validateInferencePrompt(prompt)
  if (!Number.isInteger(options.maxOutputTokens) || options.maxOutputTokens < 1) {
    throw new Error('Invalid inference output allowance')
  }
  let messages = JSON.parse(JSON.stringify(prompt.messages)) as Record<string, Object>[]
  let prefill = prompt.assistantPrefill
  let base = copyInferenceOptions(options)
  base.tools = JSON.parse(JSON.stringify(options.tools)) as Record<string, Object>[]
  let off = (): void => {}
  let interrupted = new Promise<InferenceSuffix>((_resolve, reject): void => {
    off = cancellation.onCancel((): void => { reject(cancellationError()) })
  })
  let run = async (): Promise<InferenceSuffix> => {
    for (let round = 1; ; round++) {
      throwIfCancelled(cancellation)
      let controls = copyInferenceOptions(base)
      controls.observation.index = round
      let extra = policy.beforeTurn(round, controls)
      if (extra !== undefined) { messages.push(extra) }
      let input = new InferencePrompt()
      input.messages = JSON.parse(JSON.stringify(messages)) as Record<string, Object>[]
      input.assistantPrefill = prefill
      throwIfCancelled(cancellation)
      let suffix = await executor.complete(input, controls, cancellation)
      throwIfCancelled(cancellation)
      let batch = await policy.afterTurn(round, suffix, controls)
      throwIfCancelled(cancellation)
      if (batch === null) { return suffix }
      if (suffix.toolCalls.length === 0 || suffix.toolCalls.length !== batch.results.length) {
        throw new Error('Expected exactly one tool result per call')
      }
      let calls: Record<string, Object>[] = []
      for (let call of suffix.toolCalls) {
        let fn: Record<string, Object> = { 'name': call.name, 'arguments': call.arguments }
        calls.push({ 'id': call.id, 'type': 'function', 'function': fn })
      }
      let assistant: Record<string, Object> = { 'role': 'assistant', 'content': batch.content }
      if (batch.reasoning.length > 0) { assistant['reasoning_content'] = batch.reasoning }
      assistant['tool_calls'] = calls
      messages.push(assistant)
      for (let i = 0; i < calls.length; i++) {
        messages.push({ 'role': 'tool', 'tool_call_id': suffix.toolCalls[i].id, 'content': batch.results[i] })
      }
    }
  }
  try { return await Promise.race([run(), interrupted]) } finally { off() }
}
