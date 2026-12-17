import { InferencePrompt, InferenceOptions, InferenceUnsupportedError, validateInferencePrompt } from '../InferenceServer'

/** Policy for an endpoint configured without assistant-continuation or extra sampler support.
 * This is an executor restriction, not a second prompt form or pipeline rendering path. */
export function requirePlainChatCompletion(prompt: InferencePrompt, options: InferenceOptions): void {
  validateInferencePrompt(prompt)
  if (prompt.assistantPrefill !== null) {
    throw new InferenceUnsupportedError('Configured chat endpoint does not support assistant prefill')
  }
  if (options.modelAdapter !== null && options.modelAdapter !== undefined) {
    throw new InferenceUnsupportedError('Configured chat endpoint does not support model adapter selection')
  }
  if (options.grammar.length > 0 || options.topP !== null || options.seed !== null) {
    throw new InferenceUnsupportedError('Configured chat endpoint does not support constrained decoding/sampler controls')
  }
}
