import { CodeRequest, CodeRequestHandler, CodeResponse } from '../codewriter/routing/CodeRequestRouter'
import { AgentHost, HoleRecord, checkAgent, agentCancellation, lookupText } from './AgentHost'
import { BlockRequest, BlockFill, PreparedSections, fillSections, prepareSections, resumeSections } from '../SectionFill'
import { appBlockCalls } from '../SectionFillApp'
import { AppModelCalls } from '../harness/AppModelCalls'
import { discoveryToolResult, SEARCH_MIN_SCORE_AGAIN } from '../harness/GenerationTools'
import { isSdkTargetImplemented } from '../VeraSdkBackend'
import { poolTargetsIfBuilt } from '../VeraIntentIndex'
import { settings } from '../SettingsStore'
import { trace, traceLookup } from '../VeraTiming'
import { OperationCancellation } from '../OperationCancellation'
import { checkWidgetProgramOffMain } from './WidgetCheckTask'
import { noteLocalLanguage } from '../LocalPrompt'

export function appAgentHost(status: (text: string) => void, preview: (vbc2: string) => void,
    cancelled: () => boolean = (): boolean => false, language: string = '', surfaceGuide: string = '',
    cancellation?: OperationCancellation, handleCodeRequest?: CodeRequestHandler, models: AppModelCalls = new AppModelCalls()): AgentHost {
  let host = new AgentHost()
  /** The route's own status line, put back after a search has waited for its model. */
  let shown = ''
  host.cancellation = cancellation
  host.cancelled = (): boolean => cancelled() || (cancellation !== undefined && cancellation.isCancelled())
  let operation = cancellation !== undefined ? cancellation : agentCancellation(host)
  host.askPlan = async (system: string, user: string, onText: (soFar: string) => void, think: boolean): Promise<string | null> => {
    checkAgent(host)
    try {
      return await models.plan(system, user, (text: string): void => {
        if (!host.cancelled()) { onText(text) }
      }, think, operation)
    } finally {
      checkAgent(host)
    }
  }
  host.askJev = async (body: string): Promise<string> => {
    checkAgent(host)
    try {
      return await models.askSelector(body, operation)
    } finally {
      checkAgent(host)
    }
  }
  host.fillBlocks = async (request: BlockRequest): Promise<BlockFill> => {
    checkAgent(host)
    try {
      return await fillSections(request, appBlockCalls(settings.hasExaKey(), host.status, host.cancelled, operation, host.handleCodeRequest!, models))
    } finally {
      checkAgent(host)
    }
  }
  host.prepareBlocks = (request: BlockRequest): Promise<PreparedSections> =>
    prepareSections(request, appBlockCalls(settings.hasExaKey(), host.status, host.cancelled, operation, host.handleCodeRequest!, models))
  host.resumeBlocks = (prepared: PreparedSections, request: BlockRequest): Promise<BlockFill> =>
    resumeSections(prepared, request, appBlockCalls(settings.hasExaKey(), host.status, host.cancelled, operation, host.handleCodeRequest!, models))
  host.language = language
  // The on-device model was trained with the language cut out of the hole writers' system prompts (LocalPrompt.ets).
  noteLocalLanguage(language)
  // Make widget plays the app's clock to check the card: off the UI thread, or a game that never rests freezes the app.
  host.checkWidget = checkWidgetProgramOffMain
  host.surfaceGuide = surfaceGuide
  let writer = handleCodeRequest !== undefined ? handleCodeRequest : models.codeWriter(operation)
  host.handleCodeRequest = async <R extends CodeResponse>(request: CodeRequest<R>): Promise<R> => {
    checkAgent(host)
    try { return await writer(request) } finally { checkAgent(host) }
  }
  // An SDK function with an adapter, or an intent this phone is known to still have (poolTargetsIfBuilt: the registry's own
  // targets, and a catalogue row only while the registry names its intent); while the pool is not built (the search not
  // ready) or the registry was never read, what cannot be told is kept, as before.
  host.callable = (target: string): boolean => {
    if (isSdkTargetImplemented(target)) { return true }
    let pool = poolTargetsIfBuilt()
    return pool === null || pool.has(target)
  }
  host.lookup = async (need: string, again: boolean = false): Promise<string> => {
    checkAgent(host)
    let asked = need.substring(0, 300)
    // What the search waits for (its model's download on the first start), then, once it is ready (''), the route's own
    // line again: the route says what it does next only when it next does something.
    let waited = false
    let waiting = (text: string): void => {
      if (host.cancelled()) { return }
      if (text.length > 0) { waited = true; status(text) } else if (waited) { waited = false; status(shown) }
    }
    try {
      let local = models.useLocal
      let sdk = await discoveryToolResult('find_sdk_function', asked, 0, operation, waiting, undefined, undefined, local)
      traceLookup('find_sdk_function', asked, sdk)
      checkAgent(host)
      let intent = await discoveryToolResult('find_intent_function', asked, 0, operation, waiting, undefined, undefined, local)
      traceLookup('find_intent_function', asked, intent)
      let text = lookupText(sdk, intent)
      // Nothing near a need the plan says the phone does, or near a change (AgentSectionEdit.ets, AgentSurfaceEdit.ets):
      // ask again just under the cutoff (SEARCH_MIN_SCORE_AGAIN), which is where the measurement found working
      // capabilities sitting. The writer is asked once and never looks again, so an empty answer here is the end of it;
      // for every other need the cutoff stands, noise and all. The on-device model's shorter lists hold on both asks
      // (LOCAL_SEARCH_LIMIT: 8 of each, not 16).
      if (text.length === 0 && again) {
        sdk = await discoveryToolResult('find_sdk_function', asked, 1, operation, waiting, undefined, SEARCH_MIN_SCORE_AGAIN, local)
        traceLookup('find_sdk_function', asked, sdk)
        checkAgent(host)
        intent = await discoveryToolResult('find_intent_function', asked, 1, operation, waiting, undefined, SEARCH_MIN_SCORE_AGAIN, local)
        traceLookup('find_intent_function', asked, intent)
        text = lookupText(sdk, intent)
      }
      return text
    } finally {
      checkAgent(host)
    }
  }
  host.onHole = (r: HoleRecord): void => {
    if (host.cancelled()) { return }
    let fields: Record<string, Object> = {}
    fields['prompt'] = r.prompt
    fields['origin'] = r.origin
    fields['whole'] = r.whole
    fields['needs'] = r.needs
    fields['phone'] = r.phone
    fields['outcome'] = r.outcome
    fields['attempts'] = r.attempts
    fields['thought'] = r.thought
    fields['ms'] = r.ms
    fields['missed'] = r.missed
    fields['why'] = r.why
    fields['code'] = r.code
    fields['lookup'] = r.lookup
    trace('hole', fields)
  }
  host.status = (text: string): void => {
    shown = text
    if (!host.cancelled()) { status(text) }
  }
  host.preview = (vbc2: string): void => { if (!host.cancelled()) { preview(vbc2) } }
  return host
}
