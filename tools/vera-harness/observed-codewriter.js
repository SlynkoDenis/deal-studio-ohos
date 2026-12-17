'use strict'
// Independent records for route invocations and their zero/one/many inference calls.
const {AsyncLocalStorage} = require('node:async_hooks')
const {loadVera} = require('./source-loader')
const {CodeRequestRouter, codeScenario, codeRequestKind} = loadVera('codewriter/routing/CodeRequestRouter')
const {promptCodeRequestPipelines} = loadVera('codewriter/routing/implementations/DefaultCodeRequestRouter')
const {FunctionBodiesRequest} = loadVera('codewriter/routing/CodeRequestRouter');const {FunctionBodiesRepairRequest} = loadVera('codewriter/routing/CodeRequestRouter')
function observedCodewriter({id, server, log, temperature, pipelines = promptCodeRequestPipelines(), cancellation}) {
  const scope = new AsyncLocalStorage()
  // Snapshot/wrap each named slot without a second request-dispatch registry in the observer.
  const observedPipelines = Object.assign(new (loadVera('codewriter/routing/CodeRequestRouter').CodeRequestPipelines)(), pipelines)
  for (const slot of Object.keys(observedPipelines)) {
    const pipeline = observedPipelines[slot]
    if (!pipeline) continue
    const handle = pipeline.handle.bind(pipeline)
    observedPipelines[slot] = {handle: async (...args) => {
      const parent = scope.getStore()
      parent.pipelines.push(slot)
      return handle(...args)
    }}
  }
  const observedServer = {complete: async (prefix, options, owner) => {
    const parent = scope.getStore()
    if (!parent) throw Error('Inference outside a codewriter invocation')
    const seq = log.seq++
    const controls = temperature === undefined ? options : {...options, temperature}
    const entry = {kind: 'ask', task: parent.task, seq, codewriterInvocation: parent.seq,
      inferenceIndex: parent.inferenceCalls++, provider: id, temperature: controls.temperature,
      budget: controls.maxOutputTokens, think: controls.thinking, prefix, options: controls}
    // Preserve existing asks.jsonl consumers for ordinary system/user requests.
    if (prefix.assistantPrefill === null && prefix.messages.length === 2 &&
        prefix.messages[0].role === 'system' && prefix.messages[1].role === 'user') {
      entry.system = prefix.messages[0].content; entry.user = prefix.messages[1].content
    }
    const started = Date.now()
    try {
      const answer = await server.complete(prefix, controls, owner)
      Object.assign(entry, {reply: answer.text, finish: answer.finishReason, model: answer.model,
        usage: answer.usage, reasoning: answer.reasoning, inputTokens: answer.inputTokens, outputTokens: answer.outputTokens})
      return answer
    } catch (error) { entry.error = error.message; throw error }
    finally { entry.ms = Date.now() - started; log.asks.push(entry) }
  }}
  const ask = new CodeRequestRouter(observedServer, observedPipelines, cancellation).handleCodeRequest
  return async request => {
    const entry = {kind: 'codewriter', seq: log.seq++, task: (request instanceof FunctionBodiesRequest || request instanceof FunctionBodiesRepairRequest) ? 'catalogue-hole' : (log.task || 'section'),
      provider: id, writerKind: codeScenario(request), writerScenario: codeScenario(request), writerAttempt: request.attempt,
      requestKind: codeRequestKind(request), request: loadVera('PreparedData').packPrepared(request),
      pipelines: [], inferenceCalls: 0}
    const started = Date.now()
    try {
      const answer = await scope.run(entry, () => ask(request))
      entry.result = loadVera('PreparedData').packPrepared(answer)
      entry.template = answer.metadata?.template; entry.outputContract = answer.metadata?.outputContract
      if (!(request instanceof FunctionBodiesRequest || request instanceof FunctionBodiesRepairRequest)) (log.code = log.code || []).push(answer.text)
      return answer
    } catch (error) { entry.error = error.message; throw error }
    finally { entry.ms = Date.now() - started; log.asks.push(entry) }
  }
}
module.exports = {observedCodewriter}
