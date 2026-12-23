import { InferencePrompt, InferenceOptions, InferenceSuffix, InferenceToolCall, InferenceUnsupportedError, validateInferencePrompt,
  CompletionUsage, TokenLogprob } from '../InferenceServer'

function objectOf(value: Object): Record<string, Object> | undefined {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, Object> : undefined
}

function tokenCount(value: Object): number {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value as number : -1
}

export function completionUsage(value: Object): CompletionUsage {
  let out = new CompletionUsage()
  let usage = objectOf(value)
  if (usage === undefined) { return out }
  out.inputTokens = tokenCount(usage['prompt_tokens'])
  out.outputTokens = tokenCount(usage['completion_tokens'])
  out.cachedTokens = tokenCount(usage['prompt_cache_hit_tokens'])
  let details = objectOf(usage['prompt_tokens_details'])
  if (out.cachedTokens < 0 && details !== undefined) { out.cachedTokens = tokenCount(details['cached_tokens']) }
  let output = objectOf(usage['completion_tokens_details'])
  if (output !== undefined) { out.reasoningTokens = tokenCount(output['reasoning_tokens']) }
  return out
}

export function firstCompletionChoice(root: Record<string, Object>): Record<string, Object> | undefined {
  let choices = root['choices']
  if (!Array.isArray(choices) || choices.length === 0) { return undefined }
  return objectOf(choices[0] as Object)
}

/** A buffered call has each argument whole; a streamed call appends each fragment. */
export function appendCompletionToolCall(call: InferenceToolCall, raw: Record<string, Object>): void {
  let id = raw['id']
  if (typeof id === 'string' && id.length > 0) { call.id = id }
  let fn = objectOf(raw['function'])
  if (fn === undefined) { return }
  let name = fn['name']
  if (typeof name === 'string' && name.length > 0) { call.name = name }
  let args = fn['arguments']
  if (typeof args === 'string') { call.arguments += args }
}

// Providers return first-position alternatives as a list of entries or a legacy token map.
function appendTokenProbs(value: Object, out: TokenLogprob[]): void {
  if (Array.isArray(value)) {
    for (let entry of value as Object[]) { appendTokenProbs(entry, out) }
    return
  }
  let row = objectOf(value)
  if (row === undefined) { return }
  let token = row['token']
  if (typeof token === 'string') {
    let logprob = row['logprob']
    if (typeof logprob === 'number' && Number.isFinite(logprob)) { out.push(new TokenLogprob(token, logprob)) }
    return
  }
  for (let key of Object.keys(row)) {
    let logprob = row[key]
    if (typeof logprob === 'number' && Number.isFinite(logprob)) { out.push(new TokenLogprob(key, logprob)) }
  }
}

export function decodeBufferedCompletion(body: string): InferenceSuffix {
  let root = objectOf(JSON.parse(body) as Object)
  if (root === undefined) { throw new Error('Invalid chat-completions body') }
  let out = new InferenceSuffix()
  let usage = completionUsage(root['usage'])
  out.reportedUsage = usage
  out.inputTokens = Math.max(0, usage.inputTokens)
  out.cacheHitTokens = Math.max(0, usage.cachedTokens)
  out.outputTokens = Math.max(0, usage.outputTokens)
  let choice = firstCompletionChoice(root)
  if (choice === undefined) { return out }
  let finish = choice['finish_reason']
  if (typeof finish === 'string') { out.finishReason = finish }
  let message = objectOf(choice['message'])
  if (message !== undefined) {
    let text = message['content']
    if (typeof text === 'string') { out.text = text }
    let reasoning = message['reasoning_content']
    if (typeof reasoning === 'string') { out.reasoning = reasoning }
    let calls = message['tool_calls']
    if (Array.isArray(calls)) {
      for (let raw of calls as Object[]) {
        let fields = objectOf(raw)
        if (fields === undefined) { continue }
        let call = new InferenceToolCall()
        appendCompletionToolCall(call, fields)
        out.toolCalls.push(call)
      }
    }
  }
  let logprobs = objectOf(choice['logprobs'])
  if (logprobs !== undefined) {
    let alternatives: TokenLogprob[] = []
    let positions = logprobs['content']
    if (Array.isArray(positions) && positions.length > 0) {
      let first = objectOf(positions[0] as Object)
      if (first !== undefined) { appendTokenProbs(first['top_logprobs'], alternatives) }
    }
    if (alternatives.length === 0) { appendTokenProbs(logprobs['top_logprobs'], alternatives) }
    if (alternatives.length > 0) { out.tokenProbs = alternatives }
  }
  return out
}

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
