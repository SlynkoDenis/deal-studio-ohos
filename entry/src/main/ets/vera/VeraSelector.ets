// Shared transport boundary for generation and structural edits.
import { OperationCancellation, throwIfCancelled } from './OperationCancellation'
import { noteService, httpFailure } from './ServiceHealth'
import { settings } from './SettingsStore'
import { askJevViaCloud } from './JevProxy'
import { localJev } from './LocalJev'
import { trace } from './VeraTiming'
import { dealer, DealerError } from './DealerBridge'
import { SelectorCall, beginSelectorCall, finishSelectorCall, selectorUsage, selectorLabel } from './SelectorMetrics'

const JEV_BASE: string = 'https://api.typesafe.ai/v1/'
const JEV_TIMEOUT_MS: number = 20000

export async function askSelector(body: string, apiKey: string, cancellation?: OperationCancellation): Promise<string> {
  throwIfCancelled(cancellation)
  let backend = settings.useLocalSelector() ? 'local-experimental' : (settings.useJevProxy() ? 'llm' : 'typesafe')
  let call = beginSelectorCall(backend, backend === 'llm' ? settings.getCloudModel() :
    (backend === 'typesafe' ? 'jev-latest' : localJev.identity()), body, cancellation)
  let started = Date.now()
  try {
    let reply = await sendSelector(body, apiKey, call, cancellation)
    throwIfCancelled(cancellation)
    finishSelectorCall(call, reply)
    return reply
  } catch (e) {
    call.cancelled = cancellation !== undefined && cancellation.isCancelled()
    if (call.requests > 0) { call.partial = true }
    call.error = call.cancelled ? 'cancelled' : (e as Error).message
    throw (e as Error)
  } finally {
    call.ms = Math.max(0, Date.now() - started)
    call.finished = true
    if (!call.cancelled) { noteService(selectorLabel(backend), call.ok, call.error) }
  }
}

async function sendSelector(body: string, apiKey: string, call: SelectorCall,
    cancellation?: OperationCancellation): Promise<string> {
  if (call.backend === 'local-experimental') {
    let started = Date.now()
    await localJev.prepare()
    throwIfCancelled(cancellation)
    let reply: string
    if (!localJev.isReady()) {
      reply = uncertainLocal(localJev.statusNote())
    } else {
      try {
        reply = await dealer.decideLocalJev(body, cancellation, JEV_TIMEOUT_MS)
      } catch (_e) {
        throwIfCancelled(cancellation)
        reply = uncertainLocal('local_inference_failed')
      }
    }
    throwIfCancelled(cancellation)
    let fields: Record<string, Object> = {}
    fields['backend'] = 'local-experimental'
    fields['body'] = body
    fields['response'] = reply
    fields['source'] = localJev.identity()
    fields['ms'] = Date.now() - started
    trace('selector', fields)
    return reply
  }
  if (call.backend === 'llm') { return askJevViaCloud(body, cancellation, call) }
  if (apiKey.length === 0) { return '' }
  try {
    call.requests++
    let answer = await dealer.decide(JEV_BASE, apiKey, body, cancellation, JEV_TIMEOUT_MS)
    throwIfCancelled(cancellation)
    selectorUsage(call, answer, 200)
    return answer
  } catch (e) {
    throwIfCancelled(cancellation)
    let failure = e as DealerError
    console.warn('VERA-JEV failed bytes=' + body.length.toString() + ' questions=' + questionShapes(body) + ': ' + failure.message)
    if (failure.httpCode > 0) {
      selectorUsage(call, failure.httpBody, failure.httpCode)
      call.error = httpFailure(failure.httpCode, failure.httpBody)
    } else {
      call.error = failure.message
      call.partial = true
    }
    return ''
  }
}

/** "name:type/options, ..." of a Jev request, for a log line. */
function questionShapes(body: string): string {
  try {
    let questions = (JSON.parse(body) as Record<string, Object>)['questions'] as Record<string, Object>
    return Object.keys(questions).map((name: string): string => {
      let question = questions[name] as Record<string, Object>
      let criteria = question['criteria']
      let count = criteria === undefined || criteria === null ? 0 :
        Array.isArray(criteria) ? (criteria as Object[]).length : Object.keys(criteria as Record<string, Object>).length
      return name + ':' + String(question['type']) + '/' + count.toString()
    }).join(', ')
  } catch (_e) {
    return '?'
  }
}

function uncertainLocal(reason: string): string {
  let local: Record<string, Object> = {}
  local['status'] = 'uncertain'
  local['reason'] = reason
  local['productionAllowed'] = false
  let answers: Record<string, Object> = {}
  let reply: Record<string, Object> = {}
  reply['answers'] = answers
  reply['local'] = local
  return JSON.stringify(reply)
}
