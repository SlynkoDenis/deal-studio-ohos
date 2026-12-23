import { OperationCancellation } from '../../OperationCancellation'

/** One logical prompt for every executor. Messages are complete turns, in order.
 * assistantPrefill is a separate, unfinished assistant answer to continue (null means no prefill).
 * Model role tokens and chat-template application belong to inference execution, never pipelines. */
export class InferencePrompt {
  messages: Record<string, Object>[] = []
  assistantPrefill: string | null = null
}

export function inferencePrompt(system: string, user: string, assistantPrefill: string | null = null): InferencePrompt {
  let prompt = new InferencePrompt()
  let systemMessage: Record<string, Object> = { 'role': 'system', 'content': system }
  let userMessage: Record<string, Object> = { 'role': 'user', 'content': user }
  prompt.messages = [systemMessage, userMessage]
  prompt.assistantPrefill = assistantPrefill
  return prompt
}

/** Validate the universal shape; do not silently accept the removed literal/chat protocol. */
export function validateInferencePrompt(prompt: InferencePrompt): void {
  if (Object.keys(prompt).indexOf('kind') >= 0 || Object.keys(prompt).indexOf('text') >= 0 || !Array.isArray(prompt.messages) ||
      (prompt.assistantPrefill !== null && typeof prompt.assistantPrefill !== 'string')) {
    throw new InferenceUnsupportedError('Expected ordered messages and optional assistant prefill')
  }
  for (let message of prompt.messages) {
    if (typeof message !== 'object' || message === null || typeof message['role'] !== 'string') {
      throw new InferenceUnsupportedError('Invalid inference message')
    }
  }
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
  toolChoice: string = 'auto'
  /** Optional observation context; never used for execution or routing. */
  observation: InferenceObservation = new InferenceObservation()
  constructor(maxOutputTokens: number, thinking: boolean = false) {
    this.maxOutputTokens = maxOutputTokens
    this.thinking = thinking
  }
}

/** Copy call controls before a session or model policy sets its own values. */
export function copyInferenceOptions(options: InferenceOptions): InferenceOptions {
  let out = new InferenceOptions(options.maxOutputTokens, options.thinking)
  out.temperature = options.temperature
  out.grammar = options.grammar
  out.topP = options.topP
  out.seed = options.seed
  out.modelAdapter = options.modelAdapter
  out.tools = options.tools.slice()
  out.toolChoice = options.toolChoice
  out.observation.label = options.observation.label
  out.observation.index = options.observation.index
  return out
}

export class InferenceObservation {
  label: string = ''
  index: number = 1
}

export class InferenceToolCall {
  id: string = ''
  name: string = ''
  arguments: string = ''
}

/** Reported counts: -1 is unknown, not zero. */
export class CompletionUsage {
  inputTokens: number = -1
  cachedTokens: number = -1
  outputTokens: number = -1
  reasoningTokens: number = -1
}

export class TokenLogprob {
  token: string
  logprob: number
  constructor(token: string, logprob: number) { this.token = token; this.logprob = logprob }
}

/** Raw generated suffix and execution metadata. No code parsing, assembly or workflow validation. */
export class InferenceSuffix {
  text: string | null = null
  finishReason: string = ''
  reasoning: string = ''
  toolCalls: InferenceToolCall[] = []
  inputTokens: number = 0
  outputTokens: number = 0
  cacheHitTokens: number = 0
  prefillMs: number = 0
  thinkMs: number = 0
  /** Populated when an executor can report raw usage or token alternatives. */
  // TODO(dslynko): filter out this field
  reportedUsage?: CompletionUsage
  tokenProbs?: TokenLogprob[]
}

/** Execution failure, distinct from pipeline input/rendering/decoding errors. Cancellation is not wrapped. */
export class InferenceExecutionError extends Error {
  constructor(message: string) { super(message); this.name = 'InferenceExecutionError' }
}

/** Input/control semantics cannot be faithfully executed. Never retry, flatten, ignore or switch providers. */
export class InferenceUnsupportedError extends Error {
  constructor(message: string) { super(message); this.name = 'InferenceUnsupportedError' }
}

/** Independent of transport, model framing and CodeRequest. Executors must honor all supplied controls
 * and assistant continuation or reject explicitly. Results contain only newly generated output, not the prefill. */
export interface InferenceServer {
  complete(prompt: InferencePrompt, options: InferenceOptions,
    cancellation?: OperationCancellation): Promise<InferenceSuffix>
}
