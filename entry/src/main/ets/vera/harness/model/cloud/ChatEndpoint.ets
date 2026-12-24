/** Thinking-mode request dialect: DeepSeek's `thinking` block, the OpenAI-compatible
 * `enable_thinking`/`reasoning_effort` fields, or an endpoint that needs neither. */
export type ThinkingDialect = 'deepseek' | 'compatible' | 'none'

/** One cloud chat-completions endpoint, credentials and model. No routing policy. */
export class ChatEndpoint {
  readonly baseUrl: string
  readonly key: string
  readonly model: string
  readonly provider: string
  readonly dialect: ThinkingDialect
  readonly reasoningEffort: string

  constructor(baseUrl: string, key: string, model: string, provider: string,
      dialect: ThinkingDialect, reasoningEffort: string) {
    this.baseUrl = baseUrl
    this.key = key
    this.model = model
    this.provider = provider
    this.dialect = dialect
    this.reasoningEffort = reasoningEffort
  }

  /** baseUrl + '/chat/completions', with trailing slashes trimmed. */
  chatUrl(): string {
    return this.baseUrl.replace(/\/+$/, '') + '/chat/completions'
  }

}
