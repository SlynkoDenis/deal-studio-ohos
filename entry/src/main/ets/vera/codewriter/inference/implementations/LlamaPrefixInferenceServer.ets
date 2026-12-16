import { engine, LlamaEngine, TokenCallback } from '../../../LlamaEngine'
import { OperationCancellation, throwIfCancelled } from '../../../OperationCancellation'
import { InferenceServer, InferencePrompt, InferenceOptions, InferenceSuffix, InferenceUnsupportedError, validateInferencePrompt } from '../InferenceServer'
import { qwenChatTemplate } from './QwenChatTemplate'

export type NativePromptTemplate = (prompt: InferencePrompt, options: InferenceOptions) => string

/** Native execution serializes the same logical prompt as any other executor with its configured model template. */
export class LlamaPrefixInferenceServer implements InferenceServer {
  private onToken: TokenCallback
  private model: LlamaEngine
  private template: NativePromptTemplate
  constructor(onToken: TokenCallback, model: LlamaEngine = engine, template: NativePromptTemplate = qwenChatTemplate) {
    this.onToken = onToken
    this.model = model
    this.template = template
  }

  async complete(prompt: InferencePrompt, options: InferenceOptions,
      owner?: OperationCancellation): Promise<InferenceSuffix> {
    throwIfCancelled(owner)
    validateInferencePrompt(prompt)
    if (options.modelAdapter !== null && options.modelAdapter !== undefined) { throw new InferenceUnsupportedError('Configured native execution does not support model adapter selection') }
    if (options.tools.length > 0) { throw new InferenceUnsupportedError('Configured native execution does not support tools') }
    if (options.thinking) { throw new InferenceUnsupportedError('Configured native execution does not support a thinking control') }
    if (!Number.isInteger(options.maxOutputTokens) || options.maxOutputTokens < 1) {
      throw new Error('Invalid inference output allowance')
    }
    throwIfCancelled(owner)
    let prefix = this.template(prompt, options)
    throwIfCancelled(owner)
    let unsubscribe = owner !== undefined ? owner.onCancel((): void => this.model.stop()) : (): void => {}
    try {
      let answer = this.model.completePrefix(prefix, options.grammar, options.maxOutputTokens, options.temperature,
        options.topP ?? 0.95, options.seed ?? 42, this.onToken)
      throwIfCancelled(owner)
      let suffix = new InferenceSuffix()
      suffix.text = answer.text
      suffix.finishReason = answer.finishReason
      suffix.inputTokens = answer.inputTokens
      suffix.outputTokens = answer.outputTokens
      return suffix
    } finally { unsubscribe() }
  }
}
