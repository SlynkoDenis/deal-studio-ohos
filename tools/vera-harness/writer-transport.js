'use strict'
// HTTP execution only: no CodeRequest or production-template dependency.
const {loadVera} = require('./source-loader')
const {HttpInferenceServer} = loadVera('codewriter/inference/implementations/HttpInferenceServer')
const {requirePlainChatCompletion} = loadVera('codewriter/inference/implementations/ChatCompletionsProtocol')
const {InferenceSuffix} = loadVera('codewriter/inference/InferenceServer')
function localInferenceServer({base, model, timeoutMs = 120000}, fetchImpl = fetch) {
  const url = new URL(base)
  if (url.protocol !== 'http:' || !['127.0.0.1', '[::1]', 'localhost'].includes(url.hostname) ||
      url.username || url.password || url.search || url.hash) throw Error('Local writer requires an explicit loopback HTTP endpoint')
  if (typeof model !== 'string' || !model.trim()) throw Error('Local writer requires an explicit model')
  if (!Number.isSafeInteger(timeoutMs) || timeoutMs < 1) throw Error('Invalid local writer timeout')
  url.pathname = url.pathname.replace(/\/$/, '') + '/chat/completions'
  return new HttpInferenceServer(async (prefix, options, cancellation) => {
    requirePlainChatCompletion(prefix, options)
    if (options.tools.length > 0) throw Error('Local HTTP inference does not support tool offerings')
    const controller = new AbortController()
    const unsubscribe = cancellation?.onCancel(() => controller.abort()) || (() => {})
    try {
      const response = await fetchImpl(url.href, {method: 'POST', redirect: 'error',
        signal: AbortSignal.any([controller.signal, AbortSignal.timeout(timeoutMs)]),
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({model, stream: false, temperature: options.temperature, max_tokens: options.maxOutputTokens,
          truncate_prompt: false, chat_template_kwargs: {enable_thinking: options.thinking}, messages: prefix.messages})})
      if (!response.ok) throw Error('Local writer HTTP ' + response.status)
      const body = await response.json(), choice = body?.choices?.[0]
      if (body.model !== model || typeof choice?.message?.content !== 'string' || !['stop', 'length'].includes(choice.finish_reason)) {
        throw Error('Invalid local writer model/response/finish reason')
      }
      return Object.assign(new InferenceSuffix(), {text: choice.message.content, finishReason: choice.finish_reason,
        reasoning: choice.message.reasoning_content || '', inputTokens: body.usage?.prompt_tokens || 0,
        outputTokens: body.usage?.completion_tokens || 0, cacheHitTokens: body.usage?.prompt_cache_hit_tokens || 0,
        model: body.model, ...(body.usage === undefined ? {} : {usage: body.usage})})
    } finally { unsubscribe() }
  })
}
module.exports = {localInferenceServer}
