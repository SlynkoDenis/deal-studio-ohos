import { OperationCancellation } from '../../OperationCancellation'

/** One role-tagged chat message in the universal prompt shape. */
export function message(role: string, content: string): Record<string, Object> {
  let out: Record<string, Object> = {}
  out['role'] = role
  out['content'] = content
  return out
}

/** One logical prompt for every executor. Messages are complete turns, in order.
 * assistantPrefill is a separate, unfinished assistant answer to continue (null means no prefill).
 * Model role tokens and chat-template application belong to inference execution, never pipelines. */
export class InferencePrompt {
  messages: Record<string, Object>[] = []
  assistantPrefill: string | null = null

  constructor(messages: Record<string, Object>[] = [], assistantPrefill: string | null = null) {
    this.messages = messages
    this.assistantPrefill = assistantPrefill
  }

  /** A system/user pair with an optional unfinished assistant answer. */
  static withSystemUser(system: string, user: string, assistantPrefill: string | null = null): InferencePrompt {
    return new InferencePrompt([message('system', system), message('user', user)], assistantPrefill)
  }

  /** Validate the universal shape; do not silently accept the removed literal/chat protocol. */
  validate(): void {
    if (Object.keys(this).indexOf('kind') >= 0 || Object.keys(this).indexOf('text') >= 0 || !Array.isArray(this.messages) ||
        (this.assistantPrefill !== null && typeof this.assistantPrefill !== 'string')) {
      throw new InferenceUnsupportedError('Expected ordered messages and optional assistant prefill')
    }
    for (let message of this.messages) {
      if (typeof message !== 'object' || message === null || typeof message['role'] !== 'string') {
        throw new InferenceUnsupportedError('Invalid inference message')
      }
    }
  }
}

/** Piece-wise delivery for a streamed request. Callers that need no live text leave observer null. */
export type ToolChoice = 'auto' | 'none'

export class InferenceObserver {
  onText: (piece: string) => void = (_piece: string): void => {}
  onReasoning: (piece: string) => void = (_piece: string): void => {}
  onActivity: () => void = (): void => {}
}

/** Per-inference controls, not workflow inputs. Multi-call pipelines explicitly allocate these for each call. */
export class InferenceOptions {
  maxOutputTokens: number
  thinking: boolean
  temperature: number = 0.2
  /** Generic decoding constraints; adapters reject unsupported controls explicitly. */
  grammar: string = ''
  topP: number | null = null
  seed: number | null = null
  /** Explicit trained-model adapter; null means executor default, empty string means base model. */
  modelAdapter: string | null = null
  /** Tool declarations are data. Inference never selects application tools or executes them. */
  tools: Record<string, Object>[] = []
  toolChoice: ToolChoice = 'auto'
  /** 0 = do not ask for logprobs. */
  topLogprobs: number = 0
  /** Cloud HTTP timeouts. */
  connectTimeoutMs: number = 15000
  readTimeoutMs: number = 300000
  /** End-to-end wait, including queue time on the phone; 0 = transport default. */
  deadlineMs: number = 0
  /** 429 retries handled by the transport; only the callers that opted in. */
  retryLimit: number = 0
  /** Optional streaming delivery; streaming happens either way. */
  observer: InferenceObserver | null = null
  /** Optional Metrics/trace display text; never used for execution or routing. */
  label: string = ''
  constructor(maxOutputTokens: number, thinking: boolean) {
    this.maxOutputTokens = maxOutputTokens
    this.thinking = thinking
  }

  /** Checks shared by every provider; provider-specific controls stay in the transport. */
  validateCommon(): void {
    if (!Number.isInteger(this.maxOutputTokens) || this.maxOutputTokens < 1) {
      throw new InferenceExecutionError('Invalid inference output allowance')
    }
    if (this.toolChoice !== 'auto' && this.toolChoice !== 'none') {
      throw new InferenceUnsupportedError('Configured chat endpoint supports auto or none tools')
    }
  }

  clone(): InferenceOptions {
    let out = new InferenceOptions(this.maxOutputTokens, this.thinking)
    out.temperature = this.temperature
    out.grammar = this.grammar
    out.topP = this.topP
    out.seed = this.seed
    out.modelAdapter = this.modelAdapter
    out.tools = this.tools.slice()
    out.toolChoice = this.toolChoice
    out.topLogprobs = this.topLogprobs
    out.connectTimeoutMs = this.connectTimeoutMs
    out.readTimeoutMs = this.readTimeoutMs
    out.deadlineMs = this.deadlineMs
    out.retryLimit = this.retryLimit
    out.observer = this.observer
    out.label = this.label
    return out
  }
}

/** Reported token counts: -1 means unknown, not zero. */
export class TokenUsage {
  inputTokens: number = -1
  cachedTokens: number = -1
  outputTokens: number = -1
  reasoningTokens: number = -1

  /** Add another request's reported counts into this total. Unknown stays unknown. */
  merge(other: TokenUsage): void {
    if (other.inputTokens >= 0) { this.inputTokens = this.inputTokens < 0 ? other.inputTokens : this.inputTokens + other.inputTokens }
    if (other.cachedTokens >= 0) { this.cachedTokens = this.cachedTokens < 0 ? other.cachedTokens : this.cachedTokens + other.cachedTokens }
    if (other.outputTokens >= 0) { this.outputTokens = this.outputTokens < 0 ? other.outputTokens : this.outputTokens + other.outputTokens }
    if (other.reasoningTokens >= 0) { this.reasoningTokens = this.reasoningTokens < 0 ? other.reasoningTokens : this.reasoningTokens + other.reasoningTokens }
  }
}

/** Moments in one streamed request, as Date.now() values; 0 = never happened.
 * A merged ModelCallSpend keeps the enclosing span here; use ModelCallSpend.durationMs()
 * for the sum of the individual request durations. */
export class CompletionTimings {
  sentAt: number = 0
  firstByteAt: number = 0
  firstReasoningAt: number = 0
  lastReasoningAt: number = 0
  firstContentAt: number = 0
  endAt: number = 0
  bodyChars: number = 0

  /** Time until the first byte arrived (reading the prompt). */
  prefillMs(): number {
    return this.firstByteAt > 0 && this.sentAt > 0 ? Math.max(0, this.firstByteAt - this.sentAt) : 0
  }

  /** Time spent reasoning before the first line of content appeared. */
  thinkMs(): number {
    return this.firstContentAt > 0 && this.firstByteAt > 0 ? Math.max(0, this.firstContentAt - this.firstByteAt) : 0
  }

  totalMs(): number {
    return this.endAt > 0 && this.sentAt > 0 ? Math.max(0, this.endAt - this.sentAt) : 0
  }
}

/** One end-to-end request deadline shared by transports that enforce it. */
export class InferenceDeadline {
  private readonly deadlineAt: number

  constructor(ms: number) { this.deadlineAt = ms > 0 ? Date.now() + ms : 0 }
  active(): boolean { return this.deadlineAt > 0 }
  remaining(): number { return this.deadlineAt > 0 ? Math.max(0, this.deadlineAt - Date.now()) : 0 }
  check(provider: string): void {
    if (this.deadlineAt > 0 && Date.now() >= this.deadlineAt) {
      throw new InferenceExecutionError(provider + ' request failed: deadline exceeded')
    }
  }
}

/** One model invocation or a logical operation's aggregate spending.
 * ModelGateway calls travel here; selector calls have their own tariff and accounting
 * in SelectorMetrics, and are deliberately not merged into this stream. */
export class ModelCallSpend {
  usage: TokenUsage = new TokenUsage()
  timings: CompletionTimings = new CompletionTimings()
  calls: number = 0
  /** Sum of individual request durations; excludes gaps between merged calls. */
  modelMs: number = 0
  label: string = ''
  provider: string = ''
  model: string = ''
  onPhone: boolean = false
  ok: boolean = true
  error: string = ''

  /** Summed request time; a single call falls back to its own timing span. */
  durationMs(): number {
    if (this.modelMs > 0) { return this.modelMs }
    return this.calls <= 1 ? this.timings.totalMs() : 0
  }

  /** Copy all fields from another spend, including wire-restored plain data. */
  copyFrom(other: ModelCallSpend): void {
    this.usage.inputTokens = other.usage.inputTokens
    this.usage.cachedTokens = other.usage.cachedTokens
    this.usage.outputTokens = other.usage.outputTokens
    this.usage.reasoningTokens = other.usage.reasoningTokens
    this.timings.sentAt = other.timings.sentAt
    this.timings.firstByteAt = other.timings.firstByteAt
    this.timings.firstReasoningAt = other.timings.firstReasoningAt
    this.timings.lastReasoningAt = other.timings.lastReasoningAt
    this.timings.firstContentAt = other.timings.firstContentAt
    this.timings.endAt = other.timings.endAt
    this.timings.bodyChars = other.timings.bodyChars
    this.calls = other.calls
    this.modelMs = other.modelMs
    this.label = other.label
    this.provider = other.provider
    this.model = other.model
    this.onPhone = other.onPhone
    this.ok = other.ok
    this.error = other.error
  }

  /** Independent snapshot of this spend, including its nested usage and timing values. */
  clone(): ModelCallSpend {
    let out = new ModelCallSpend()
    out.copyFrom(this)
    return out
  }

  merge(other: ModelCallSpend): void {
    let first = this.calls === 0
    this.usage.merge(other.usage)
    if (first) {
      this.label = other.label
      this.provider = other.provider
      this.model = other.model
      this.onPhone = other.onPhone
    } else {
      if (other.label.length > 0 && this.label !== other.label) { this.label = '' }
      if (other.provider.length > 0 && this.provider !== other.provider) { this.provider = 'Mixed' }
      if (other.model.length > 0 && this.model !== other.model) { this.model = 'Mixed' }
      this.onPhone = this.onPhone && other.onPhone
    }
    if (this.modelMs === 0 && this.calls === 1) { this.modelMs = this.timings.totalMs() }
    let otherMs = other.modelMs > 0 ? other.modelMs : (other.calls <= 1 ? other.timings.totalMs() : 0)
    this.modelMs += otherMs
    this.calls += other.calls
    if (this.timings.sentAt === 0 && other.timings.sentAt > 0) { this.timings.sentAt = other.timings.sentAt }
    if (this.timings.firstByteAt === 0 && other.timings.firstByteAt > 0) { this.timings.firstByteAt = other.timings.firstByteAt }
    if (this.timings.firstReasoningAt === 0 && other.timings.firstReasoningAt > 0) { this.timings.firstReasoningAt = other.timings.firstReasoningAt }
    if (other.timings.lastReasoningAt > this.timings.lastReasoningAt) { this.timings.lastReasoningAt = other.timings.lastReasoningAt }
    if (this.timings.firstContentAt === 0 && other.timings.firstContentAt > 0) { this.timings.firstContentAt = other.timings.firstContentAt }
    if (other.timings.endAt > this.timings.endAt) { this.timings.endAt = other.timings.endAt }
    this.timings.bodyChars += other.timings.bodyChars
    if (!other.ok) {
      this.ok = false
      if (this.error.length === 0) { this.error = other.error }
    }
  }
}

export class TokenLogprob {
  token: string
  logprob: number
  constructor(token: string = '', logprob: number = 0) {
    this.token = token
    this.logprob = logprob
  }
}

export class InferenceToolCall {
  id: string = ''
  name: string = ''
  arguments: string = ''
}

/** Raw generated suffix and execution metadata. No code parsing, assembly or workflow validation. */
export class InferenceSuffix {
  text: string | null = null
  finishReason: string = ''
  reasoning: string = ''
  toolCalls: InferenceToolCall[] = []
  spend: ModelCallSpend = new ModelCallSpend()
  logprobs: TokenLogprob[] = []
}

/** Execution failure, distinct from pipeline input/rendering/decoding errors. Cancellation is not wrapped. */
export class InferenceExecutionError extends Error {
  constructor(message: string) { super(message); this.name = 'InferenceExecutionError' }
}

/** Input/control semantics cannot be faithfully executed. Never retry, flatten, ignore or switch providers. */
export class InferenceUnsupportedError extends Error {
  constructor(message: string) { super(message); this.name = 'InferenceUnsupportedError' }
}

/** Independent of transport, model framing and CodeRequest. Executors honor all supplied controls
 * and assistant continuation or reject explicitly. Results contain only newly generated output, not the prefill. */
export interface InferenceServer {
  complete(prompt: InferencePrompt, options: InferenceOptions,
    cancellation?: OperationCancellation): Promise<InferenceSuffix>
}
