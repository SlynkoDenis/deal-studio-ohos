import { InferenceServer, InferenceOptions, InferencePrompt, InferenceSuffix, InferenceToolCall,
  InferenceExecutionError, InferenceUnsupportedError, validateInferencePrompt } from '../InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../OperationCancellation'
import { localChatPrepared, LocalCompletion } from '../../../LocalModel'
import { LOCAL_MODEL } from '../../../LocalModelConfig'

/** Upstream queued llama.cpp chat execution. Does not render or transform writer prompts. */
export class LlamaChatInferenceServer implements InferenceServer {
  private onText: (piece: string) => void
  constructor(onText: (piece: string) => void = (_piece: string): void => {}) { this.onText = onText }
  async complete(prompt: InferencePrompt, options: InferenceOptions, cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    validateInferencePrompt(prompt)
    throwIfCancelled(cancellation)
    if (options.thinking) { throw new InferenceUnsupportedError('Trained local chat uses its fixed non-thinking template') }
    if (prompt.assistantPrefill !== null || options.grammar.length > 0) {
      throw new InferenceUnsupportedError('Local chat execution does not support prefill or grammar')
    }
    if (options.toolChoice !== 'auto' && options.toolChoice !== 'none') {
      throw new InferenceUnsupportedError('Local chat execution supports auto or none tools')
    }
    let adapter = options.modelAdapter ?? ''
    if (adapter.length > 0 && !LOCAL_MODEL.adapters.some(a => a.name === adapter)) {
      throw new InferenceUnsupportedError('Model adapter is not installed: ' + adapter)
    }
    let payload: Record<string, Object> = {}
    payload['messages'] = prompt.messages
    payload['max_tokens'] = options.maxOutputTokens
    payload['temperature'] = options.temperature
    payload['tool_choice'] = options.toolChoice
    if (options.tools.length > 0) { payload['tools'] = options.tools }
    if (options.topP !== null) { payload['top_p'] = options.topP }
    if (options.seed !== null) { payload['seed'] = options.seed }
    let answer: LocalCompletion
    try {
      answer = await localChatPrepared(payload, adapter, this.onText, cancellation)
    } catch (e) {
      throwIfCancelled(cancellation)
      throw new InferenceExecutionError((e as Error).message)
    }
    throwIfCancelled(cancellation)
    let out = new InferenceSuffix()
    out.text = answer.content
    out.finishReason = answer.finishReason
    out.inputTokens = answer.inputTokens
    out.outputTokens = answer.outputTokens
    out.cacheHitTokens = answer.cachedTokens
    out.prefillMs = answer.prefillMs
    out.thinkMs = answer.decodeMs
    for (let i = 0; i < answer.reply.toolCalls.length; i++) {
      let call = new InferenceToolCall()
      call.id = 'call_local_' + i.toString()
      call.name = answer.reply.toolCalls[i].name
      call.arguments = answer.reply.toolCalls[i].arguments
      out.toolCalls.push(call)
    }
    return out
  }
}
