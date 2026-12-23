/**
 * An on-device Jev proxy: answers the composer's selector questions with the
 * configured cloud chat-completions model instead of TypeSafe System One.
 *
 * The composer's Jev call sites (`askJev` in VeraCompose.ets, `selectEdit` in
 * VeraComposition.ets) POST a body of the shape
 *
 *   {"model": "jev-latest", "state": "<context>", "questions": {
 *     "<key>": {"type": "choice", "instructions": "...",
 *               "criteria": {"<optKey>": "<desc>", ...}},
 *     "<key>": {"type": "noul", "instructions": "..."}
 *   }}
 *
 * and read answers shaped like Jev's:
 *
 *   {"answers": {"<key>": {"choice": "<optKey>", "confidence": 0.62},
 *                "<key>": {"noul": 0.71}}}
 *
 * This module produces that same answer shape, but instead of one round trip to
 * api.typesafe.ai it fires one short chat-completions call per question
 * (concurrent), asking the model to reply with a single letter, and reads the
 * model's confidence from the top-token logprobs. It runs in-process -- there is
 * no local HTTP server and no endpoint to configure -- so the only thing that
 * turns it on is `--ps jevProxy 1` (SettingsStore.useJevProxy). The cloud
 * base/model/key come from the existing apiBase/apiModel/cloudKey settings, so
 * the proxy asks the same provider the Generate and Chat screens do.
 *
 * `askJevViaCloud` takes the Jev request body and returns the Jev response body
 * (a string, '' when nothing could be answered), the same contract `askJev`
 * already has, so the call sites swap to it with no downstream change.
 *
 * Calibration caveat: Jev is a calibrated decision model and the composer's
 * thresholds (PICK_ABOVE 0.25, FORMULA_ABOVE 0.4, ...) were tuned against that.
 * A chat model's letter-logprob is only calibrated-ish -- it tends to be
 * overconfident -- so picks will be sharper than Jev's. Re-walk a few prompts
 * against the thresholds once this proxy is the selector, rather than assuming
 * the same numbers mean the same thing.
 */

import { OperationCancellation, throwIfCancelled } from './OperationCancellation'
import { CloudChatCompletions, CloudCompletionSettings, CloudHttpError } from './CloudChatCompletions'
import { noteService, SERVICE_JEV } from './ServiceHealth'
import { cloudCompletionSettings } from './SettingsStore'
import { SelectorCall, selectorCloudUsage } from './SelectorMetrics'
import { inferencePrompt, InferenceOptions, InferenceSuffix, TokenLogprob, CompletionUsage } from './codewriter/inference/InferenceServer'

const LETTERS: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'
// How many alternative tokens to ask for at the decision point. 20 covers A..F
// with room for "A", "A.", " A", "A)" etc.
const TOP_LOGPROBS: number = 20
const CONNECT_TIMEOUT: number = 5000
// One question is one short letter reply, but the model can stall; give it room.
const READ_TIMEOUT: number = 20000
// How many questions to resolve at once. Each question is an independent short
// call, so a multi-question batch goes from N×latency (sequential) to roughly
// ceil(N/limit)×latency. Kept modest: dashscope answers a burst of parallel
// requests with 429 limit_burst_rate, and while cloudPick's backoff recovers a
// burst (correctness intact), too high a limit just re-earns 429s. 4 on dashscope
// stays under the burst ceiling in practice.
const JEV_CONCURRENCY: number = 4

class QAnswer {
  key: string = ''
  isNoul: boolean = false
  choice: string = ''
  confidence: number = 0
  noul: number = 0
  validNoul: boolean = false
}

function optLetters(count: number): string[] {
  let out: string[] = []
  for (let i = 0; i < count && i < LETTERS.length; i++) {
    out.push(LETTERS.charAt(i))
  }
  return out
}

/** First non-space character of `token`, upper-cased; '' if none. */
function firstLetter(token: string): string {
  let i = 0
  while (i < token.length) {
    let ch = token.charAt(i)
    if (ch !== ' ' && ch !== '\n' && ch !== '\r' && ch !== '\t') {
      return ch.toUpperCase()
    }
    i++
  }
  return ''
}

/**
 * Renormalise top-token logprobs into a probability per option letter. Tokens
 * whose first character is one of `letters` contribute; the rest are dropped,
 * and the survivors are renormalised to sum to 1 so they read like a calibrated
 * distribution over the options. Returns a record with one entry per letter when
 * there was anything to sum, or an empty record when there was not (the caller
 * then falls back to argmax with confidence 1.0).
 */
function letterProbs(probs: TokenLogprob[], letters: string[]): Record<string, number> {
  let weights: Record<string, number> = {}
  let allowed: Record<string, boolean> = {}
  for (let l of letters) {
    weights[l] = 0
    allowed[l] = true
  }
  let seen = false
  for (let p of probs) {
    let letter = firstLetter(p.token)
    if (!allowed[letter]) { continue }
    weights[letter] = weights[letter] + Math.exp(p.logprob)
    seen = true
  }
  if (!seen) { return {} }
  let total = 0
  for (let l of letters) { total += weights[l] }
  if (total <= 0) { return {} }
  let out: Record<string, number> = {}
  for (let l of letters) { out[l] = weights[l] / total }
  return out
}

/** Rejections apply only to the endpoint and model that received the probe. */
let rejectedLogprobsModels: Set<string> = new Set<string>()

export function resetLogprobsProbe(): void {
  // In-flight probes retain the old set, so a late reply cannot undo the reset.
  rejectedLogprobsModels = new Set<string>()
  console.info('VERA-JEVPROXY logprobs probe reset (model changed)')
}

/** Keep Jev's logprobs probe and accounting separate from shared rate-limit retries. */
async function cloudPick(client: CloudChatCompletions, config: CloudCompletionSettings, state: string, user: string,
    cancellation?: OperationCancellation, metrics?: SelectorCall): Promise<InferenceSuffix | undefined> {
  let system = 'You are a decision selector. Pick exactly one option by its letter. Reply with only the letter.'
  if (state.length > 0) { system = state + '\n\n' + system }
  let input = inferencePrompt(system, user)
  let options = new InferenceOptions(5)
  options.temperature = 0
  let rejected = rejectedLogprobsModels
  let probeKey = JSON.stringify([config.base, config.model])
  try {
    return await client.completeBuffered(input, options, cancellation, {
      topLogprobs: rejected.has(probeKey) ? 0 : TOP_LOGPROBS,
      retryWithoutLogprobs: (error: CloudHttpError): boolean => {
        if (error.detail.indexOf('logprobs') < 0) { return false }
        rejected.add(probeKey)
        return true
      },
      onAttempt: (): void => { if (metrics !== undefined) { metrics.requests++ } },
      onResponse: (status: number, usage: CompletionUsage | undefined): void => {
        if (metrics !== undefined) { selectorCloudUsage(metrics, usage, status, config.base, config.model) }
      }
    })
  } catch (e) {
    throwIfCancelled(cancellation)
    if ((e as Error).name === 'OperationCancelledError') { throw e as Error }
    if (e instanceof CloudHttpError) {
      if (e.detail.length > 0) {
        console.warn('VERA-JEVPROXY cloud ' + e.status.toString() + ' ' + e.detail.substring(0, 300))
      }
    } else {
      if (metrics !== undefined) { metrics.partial = true }
      console.warn('VERA-JEVPROXY cloud failed: ' + (e as Error).message)
    }
    return undefined
  }
}

async function answerQuestion(key: string, q: Record<string, Object>, state: string,
    client: CloudChatCompletions, config: CloudCompletionSettings, cancellation?: OperationCancellation,
    metrics?: SelectorCall): Promise<QAnswer> {
  throwIfCancelled(cancellation)
  let ans = new QAnswer()
  ans.key = key
  let typeRaw = q['type']
  let qtype = (typeRaw !== undefined && typeRaw !== null && typeof typeRaw === 'string') ? typeRaw as string : 'choice'
  let instrRaw = q['instructions']
  let instructions = (instrRaw !== undefined && instrRaw !== null && typeof instrRaw === 'string') ? instrRaw as string : ''
  ans.isNoul = qtype === 'noul'
  try {
    if (ans.isNoul) {
      // A noul question is a yes/no probability: A = yes, B = no, matching the
      // composer's readNoulProbability (values[1] is the branch taken when the
      // probability clears the threshold).
      let userText = instructions + '\nReply with a single letter: A for yes, B for no. Nothing else.'
      let pick = await cloudPick(client, config, state, userText, cancellation, metrics)
      throwIfCancelled(cancellation)
      if (pick === undefined) { return ans }
      let letters: string[] = ['A', 'B']
      let probs = letterProbs(pick.tokenProbs ?? [], letters)
      if (Object.keys(probs).length > 0) {
        ans.noul = probs['A']
        ans.validNoul = true
      } else {
        let letter = firstLetter(pick.text ?? '')
        ans.validNoul = letter === 'A' || letter === 'B'
        ans.noul = letter === 'A' ? 1.0 : 0.0
      }
    } else {
      let critRaw = q['criteria']
      if (critRaw === null || critRaw === undefined) { return ans }
      let criteria = critRaw as Record<string, string>
      let criteriaKeys = Object.keys(criteria)
      if (criteriaKeys.length === 0) { return ans }
      let letters = optLetters(criteriaKeys.length)
      let lines: string[] = []
      lines.push(instructions)
      lines.push('Reply with a single letter and nothing else.')
      for (let i = 0; i < criteriaKeys.length; i++) {
        let desc = criteria[criteriaKeys[i]]
        lines.push(letters[i] + ') ' + criteriaKeys[i] + ' — ' + (desc !== undefined ? desc : ''))
      }
      let pick = await cloudPick(client, config, state, lines.join('\n'), cancellation, metrics)
      throwIfCancelled(cancellation)
      if (pick === undefined) { return ans }
      let probs = letterProbs(pick.tokenProbs ?? [], letters)
      if (Object.keys(probs).length > 0) {
        let best = letters[0]
        let bestP = probs[best]
        for (let l of letters) {
          if (probs[l] > bestP) { bestP = probs[l]; best = l }
        }
        let idx = letters.indexOf(best)
        ans.choice = criteriaKeys[idx]
        ans.confidence = bestP
      } else {
        // No logprobs: trust the text, mark fully confident so the caller's
        // threshold gates it the same way.
        let letter = firstLetter(pick.text ?? '')
        let idx = letters.indexOf(letter)
        if (idx >= 0) {
          ans.choice = criteriaKeys[idx]
          ans.confidence = 1.0
        }
      }
    }
  } catch (_e) {
    throwIfCancelled(cancellation)
    if ((_e as Error).name === 'OperationCancelledError') { throw (_e as Error) }
    // One bad question must not sink the batch; defaults stand.
  }
  throwIfCancelled(cancellation)
  return ans
}

function emptyAnswersBody(): string {
  let answers: Record<string, Object> = {}
  let wrapper: Record<string, Object> = {}
  wrapper['answers'] = answers
  return JSON.stringify(wrapper)
}

/**
 * Translate a Jev request body into Jev-shaped answers via the configured cloud
 * model. Returns the response body string ({"answers": {...}}), or '' when no
 * cloud key is set or the body could not be parsed. Never throws; failures are
 * noted through ServiceHealth so the Generate UI's service chip reflects them.
 */
export async function askJevViaCloud(body: string, cancellation?: OperationCancellation,
    metrics?: SelectorCall, cloud?: CloudCompletionSettings): Promise<string> {
  throwIfCancelled(cancellation)
  // The selector proxy reads cloud logprobs even when the writer is on-device.
  let config = cloud === undefined ? cloudCompletionSettings(CONNECT_TIMEOUT, READ_TIMEOUT) :
    new CloudCompletionSettings(cloud.base, cloud.key, cloud.model, cloud.provider, cloud.reasoningEffort,
      cloud.thinkingDialect, CONNECT_TIMEOUT, READ_TIMEOUT)
  if (config.key.length === 0) {
    if (metrics === undefined) { noteService(SERVICE_JEV, false, 'no cloud key for Jev proxy') }
    return ''
  }
  let client = new CloudChatCompletions(config)
  let root: Record<string, Object>
  try {
    root = JSON.parse(body) as Record<string, Object>
  } catch (_e) {
    if (metrics === undefined) { noteService(SERVICE_JEV, false, 'bad Jev body') }
    return ''
  }
  let stateRaw = root['state']
  let state = (stateRaw !== undefined && stateRaw !== null && typeof stateRaw === 'string') ? stateRaw as string : ''
  let questionsRaw = root['questions']
  if (questionsRaw === null || questionsRaw === undefined) { return emptyAnswersBody() }
  let questions = questionsRaw as Record<string, Object>
  let keys = Object.keys(questions)
  if (keys.length === 0) { return emptyAnswersBody() }
  // Bounded concurrency: each question is one short independent call, so a
  // multi-question batch resolves in ~ceil(N/JEV_CONCURRENCY) round-trips instead
  // of N. The bound stays modest (see JEV_CONCURRENCY): dashscope bursts 429 on
  // too many simultaneous requests, and each call still retries 429 with backoff
  // (cloudPick), so a burst is recovered, not lost. Answers are keyed, so order
  // does not affect correctness; temperature=0 keeps each call deterministic.
  let batchStart = Date.now()
  let results: QAnswer[] = new Array<QAnswer>(keys.length)
  let cursor = 0
  let worker = async (): Promise<void> => {
    while (true) {
      throwIfCancelled(cancellation)
      let i = cursor
      cursor++
      if (i >= keys.length) { return }
      let q = questions[keys[i]] as Record<string, Object>
      results[i] = await answerQuestion(keys[i], q, state, client, config, cancellation, metrics)
      throwIfCancelled(cancellation)
    }
  }
  let slotCount = Math.min(JEV_CONCURRENCY, keys.length)
  let workers: Promise<void>[] = []
  for (let w = 0; w < slotCount; w++) { workers.push(worker()) }
  await Promise.all(workers)
  throwIfCancelled(cancellation)
  let answers: Record<string, Object> = {}
  let calibrated = 0
  for (let ans of results) {
    let entry: Record<string, Object> = {}
    if (ans.isNoul) {
      if (!ans.validNoul) { continue }
      entry['noul'] = ans.noul
    } else {
      if (ans.choice.length === 0) { continue }
      entry['choice'] = ans.choice
      entry['confidence'] = ans.confidence
      // A confidence other than exactly 1.0 could only come from logprobs (the
      // argmax fallback sets 1.0), so counting these shows whether the provider's
      // logprobs actually flowed this batch -- the diagnostic for the reset/re-probe.
      if (ans.confidence !== 1.0) { calibrated++ }
    }
    answers[ans.key] = entry
  }
  console.info('VERA-JEVPROXY batch model=' + config.model + ' questions=' + results.length.toString() +
    ' calibrated=' + calibrated.toString() + ' elapsedMs=' + (Date.now() - batchStart).toString())
  if (metrics === undefined) { noteService(SERVICE_JEV, Object.keys(answers).length === keys.length) }
  let wrapper: Record<string, Object> = {}
  wrapper['answers'] = answers
  return JSON.stringify(wrapper)
}
