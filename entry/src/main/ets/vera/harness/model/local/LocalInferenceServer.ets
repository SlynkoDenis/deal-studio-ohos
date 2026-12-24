import { OperationCancellation, OperationController, isCancelled, throwIfCancelled, cancellationError } from '../../../OperationCancellation'
import { localModelConfig } from './LocalModelConfig'
import { localModelRuntime, LocalModelRuntime } from './LocalModel'
import {
  InferenceExecutionError, InferenceOptions, InferencePrompt, InferenceServer, InferenceSuffix,
  InferenceUnsupportedError
} from '../Inference'

/** Native on-device llama.cpp transport. Streamed by nature: pieces go to options.observer, the finished
 * answer is returned as an InferenceSuffix. */
export class LocalInferenceServer implements InferenceServer {
  private readonly runtime: LocalModelRuntime

  constructor(runtime: LocalModelRuntime = localModelRuntime) { this.runtime = runtime }

  async complete(prompt: InferencePrompt, options: InferenceOptions,
      cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    throwIfCancelled(cancellation)
    prompt.validate()
    options.validateCommon()
    if (options.thinking) { throw new InferenceUnsupportedError('Trained local chat uses its fixed non-thinking template') }
    if (prompt.assistantPrefill !== null || options.grammar.length > 0) {
      throw new InferenceUnsupportedError('Local chat execution does not support prefill or grammar')
    }
    if (options.topLogprobs > 0) {
      throw new InferenceUnsupportedError('Local chat execution does not report token log probabilities')
    }
    let adapter = options.modelAdapter ?? ''
    if (adapter.length > 0 && !localModelConfig.release.adapters.some((a): boolean => a.name === adapter)) {
      throw new InferenceUnsupportedError('Model adapter is not installed: ' + adapter)
    }
    let payload: Record<string, Object> = {}
    payload['messages'] = prompt.messages
    payload['max_tokens'] = options.maxOutputTokens
    payload['temperature'] = options.temperature
    payload['tool_choice'] = options.toolChoice
    payload['adapter'] = adapter
    if (options.tools.length > 0) { payload['tools'] = options.tools }
    if (options.topP !== null) { payload['top_p'] = options.topP }
    if (options.seed !== null) { payload['seed'] = options.seed }

    let observer = options.observer
    let onShown = (piece: string): void => {
      if (observer !== null && !isCancelled(cancellation)) { observer.onText(piece) }
    }
    try {
      return await this.run(payload, onShown, options, cancellation)
    } catch (e) {
      throwIfCancelled(cancellation)
      if (e instanceof InferenceExecutionError || e instanceof InferenceUnsupportedError) { throw e as Error }
      throw new InferenceExecutionError((e as Error).message)
    }
  }

  private async run(payload: Record<string, Object>, onShown: (piece: string) => void,
      options: InferenceOptions, cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    if (options.deadlineMs <= 0) {
      return this.runtime.chat(payload, onShown, cancellation)
    }
    let controller = new OperationController()
    let unsubscribe = (): void => {}
    if (cancellation !== undefined) {
      unsubscribe = cancellation.onCancel((): void => { controller.cancel() })
    }
    let timer = -1
    let late = new Promise<InferenceSuffix>((_resolve, reject): void => {
      timer = setTimeout((): void => {
        reject(new InferenceExecutionError('The on-device model did not answer in ' +
          Math.round(options.deadlineMs / 1000).toString() + ' s'))
        controller.cancel()
      }, options.deadlineMs)
    })
    try {
      let answer = this.runtime.chat(payload, onShown, controller)
      return await Promise.race([answer, late])
    } catch (e) {
      throwIfCancelled(cancellation)
      if ((e as Error).name === 'OperationCancelledError') { throw cancellationError() }
      throw e as Error
    } finally {
      clearTimeout(timer)
      unsubscribe()
    }
  }
}
