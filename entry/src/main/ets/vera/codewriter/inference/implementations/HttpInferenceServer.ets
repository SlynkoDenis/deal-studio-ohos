import { InferenceServer, InferencePrompt, InferenceOptions, InferenceSuffix, InferenceExecutionError, InferenceUnsupportedError, validateInferencePrompt } from '../InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../OperationCancellation'

/** Existing HTTP clients supply execution (SSE in the app, JSON in host transports). No CodeRequest crosses this boundary. */
export type HttpInferenceExecutor = (prompt: InferencePrompt, options: InferenceOptions,
  cancellation?: OperationCancellation) => Promise<InferenceSuffix>

/** HTTP execution adapter. Endpoint-specific serialization and supported controls belong to the supplied executor. */
export class HttpInferenceServer implements InferenceServer {
  private execute: HttpInferenceExecutor
  constructor(execute: HttpInferenceExecutor) { this.execute = execute }

  async complete(prompt: InferencePrompt, options: InferenceOptions,
      cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    throwIfCancelled(cancellation)
    validateInferencePrompt(prompt)
    if (!Number.isInteger(options.maxOutputTokens) || options.maxOutputTokens < 1) {
      throw new Error('Invalid inference output allowance')
    }
    try {
      let answer = await this.execute(prompt, options, cancellation)
      throwIfCancelled(cancellation)
      return answer
    } catch (e) {
      throwIfCancelled(cancellation)
      if ((e as Error).name === 'OperationCancelledError' || e instanceof InferenceExecutionError || e instanceof InferenceUnsupportedError) { throw (e as Error) }
      throw new InferenceExecutionError((e as Error).message)
    }
  }
}
