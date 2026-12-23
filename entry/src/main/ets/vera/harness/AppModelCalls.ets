import { CloudCompletionSettings, CloudChatCompletions, CloudHttpError } from '../CloudChatCompletions'
import { TurnTiming, logTurn, traceTurn } from '../VeraTiming'
import { LOCAL_MODEL } from '../LocalModelConfig'
import { localChat } from '../LocalModel'
import { modelUnreachableError } from '../ModelUnreachable'
import { OperationCancellation, cancellationError, throwIfCancelled } from '../OperationCancellation'
import { cloudCompletionSettings, settings } from '../SettingsStore'
import { CodeRequestHandler } from '../codewriter/routing/CodeRequestRouter'
import { createApplicationCodeRequestHandler } from '../codewriter/CodeRequestHandlers'
import { installedTrainedModelStages } from '../codewriter/routing/implementations/InstalledTrainedModelRouter'
import { LlamaChatInferenceServer } from '../codewriter/inference/implementations/LlamaChatInferenceServer'
import { InferenceServer, InferencePrompt, InferenceOptions, InferenceSuffix, copyInferenceOptions, inferencePrompt } from '../codewriter/inference/InferenceServer'
import { extractVeraSource } from '../codewriter/stages/SourceText'
import { noteService, SERVICE_DEEPSEEK } from '../ServiceHealth'
import { TrainedGenerationInference } from './TrainedGenerationInference'
import { GenerationLoopPolicy, runGenerationLoop } from './GenerationLoop'
import { bindSelector, SelectorAsk } from '../VeraSelector'

/** One completed planning, text-extraction or typed-writer model request. Not a tool call. */
export class ModelCallMeasurement {
  readonly purpose: string
  readonly model: string
  readonly onPhone: boolean
  readonly ms: number
  readonly inputTokens: number
  readonly cachedTokens: number
  readonly outputTokens: number
  readonly ok: boolean

  constructor(purpose: string, model: string, onPhone: boolean, ms: number, answer: InferenceSuffix | null) {
    this.purpose = purpose
    this.model = model
    this.onPhone = onPhone
    this.ms = ms
    this.inputTokens = answer?.inputTokens ?? 0
    this.cachedTokens = answer?.cacheHitTokens ?? 0
    this.outputTokens = answer?.outputTokens ?? 0
    this.ok = answer !== null
  }
}

interface TrainedGenerationStream {
  language: string
  searchNote: string
  onThinking: () => void
  onActivity: () => void
}

/** Owned by one app operation. Cancellation is a separate input, not a lookup key. */
export class AppModelCalls {
  readonly useLocal: boolean = settings.useLocalModel()
  private readonly cloud: CloudCompletionSettings = cloudCompletionSettings()
  readonly askSelector: SelectorAsk = bindSelector(this.cloud)
  readonly model: string = this.useLocal ? LOCAL_MODEL.name : this.cloud.model
  readonly provider: string = this.useLocal ? 'On-device' : this.cloud.provider
  readonly cloudPriced: boolean = this.cloud.model === 'deepseek-flash' && this.cloud.base === 'https://api.deepseek.com'
  private readonly calls: ModelCallMeasurement[] = []

  measurements(): ModelCallMeasurement[] { return this.calls.slice() }

  runGeneration(prompt: InferencePrompt, options: InferenceOptions, cancellation: OperationCancellation,
      policy: GenerationLoopPolicy, onToken: (piece: string) => void, trained?: TrainedGenerationStream): Promise<InferenceSuffix> {
    throwIfCancelled(cancellation)
    let executor = trained === undefined ? this.chat(onToken) : this.generation(trained, onToken)
    return runGenerationLoop(prompt, options, executor, cancellation, policy)
  }

  private generation(stream: TrainedGenerationStream, onToken: (piece: string) => void): InferenceServer {
    if (this.useLocal) {
      return new TrainedGenerationInference(new LlamaChatInferenceServer(onToken), stream.language, LOCAL_MODEL, stream.searchNote)
    }
    return new CloudChatCompletions(this.cloud, onToken, stream.onThinking, stream.onActivity)
  }

  checkChatAvailable(): void {
    if (!this.useLocal && this.cloud.key.length === 0) {
      throw new Error('No cloud API key. Send one with: aa start -a EntryAbility -b com.vera.probe.dyn --ps deepseekKey <key> (or --ps cloudKey <key>)')
    }
  }

  private chat(onToken: (piece: string) => void): InferenceServer {
    this.checkChatAvailable()
    let cloud = this.cloud
    let local = this.useLocal
    let executor = local ? null : new CloudChatCompletions(new CloudCompletionSettings(cloud.base, cloud.key, cloud.model,
      cloud.provider, cloud.reasoningEffort, cloud.thinkingDialect, cloud.connectTimeout, 120000), onToken)
    return new ChatInference(executor, onToken)
  }

  codeWriter(owner?: OperationCancellation): CodeRequestHandler {
    let executor = new ObservedWriterInference(this.useLocal, this.cloud, this.calls, owner)
    return this.useLocal ? createApplicationCodeRequestHandler(executor, owner, 'local-code-v2', installedTrainedModelStages(true)) :
      createApplicationCodeRequestHandler(executor, owner)
  }

  async plan(system: string, user: string, onText: (soFar: string) => void = (_t: string): void => {},
      thinking: boolean = false, owner?: OperationCancellation): Promise<string | null> {
    throwIfCancelled(owner)
    let cloud = this.cloud
    if (cloud.key.length === 0) { return null }
    let options = new InferenceOptions(thinking ? 12000 : 3000, thinking)
    options.temperature = 0
    options.observation.label = 'sketch'
    let soFar = ''
    let executor = new CloudChatCompletions(cloud, (piece: string): void => {
      throwIfCancelled(owner)
      soFar += piece
      onText(soFar)
    })
    let started = Date.now()
    try {
      let answer = await observeModelCall(this.calls, thinking ? 'Plan of needs, thinking' : 'Plan of needs', cloud.model, false, owner,
        (): Promise<InferenceSuffix> => executor.complete(inferencePrompt(system, user), options, owner))
      console.info('VERA-COMPOSE sketch ms=' + (Date.now() - started).toString())
      return answer.text
    } catch (e) {
      throwIfCancelled(owner)
      console.warn('VERA-COMPOSE sketch failed: ' + (e as Error).message)
      throw modelUnreachableError((e as Error).message)
    }
  }

  async extractText(system: string, user: string, maxTokens: number, purpose: string,
      owner?: OperationCancellation): Promise<string | null> {
    throwIfCancelled(owner)
    let local = this.useLocal
    let cloud = this.cloud
    if (!local && cloud.key.length === 0) { return null }
    let prompt = inferencePrompt(system, user)
    let options = new InferenceOptions(maxTokens, false)
    options.observation.label = 'template'
    let started = Date.now()
    try {
      let answer = await observeModelCall(this.calls, purpose, this.model, local, owner,
        (): Promise<InferenceSuffix> => local ? completeLocal(prompt, options, owner) :
          new CloudChatCompletions(cloud).complete(prompt, options, owner))
      console.info('VERA-TEMPLATE-CONTENT ms=' + (Date.now() - started).toString())
      return extractVeraSource(answer.text ?? '')
    } catch (e) {
      throwIfCancelled(owner)
      console.warn('VERA-TEMPLATE-CONTENT failed: ' + (e as Error).message)
      return null
    }
  }
}

async function observeModelCall(calls: ModelCallMeasurement[], purpose: string, model: string, local: boolean,
    cancellation: OperationCancellation | undefined, run: () => Promise<InferenceSuffix>): Promise<InferenceSuffix> {
  throwIfCancelled(cancellation)
  let started = Date.now()
  let off = (): void => {}
  let interrupted = new Promise<InferenceSuffix>((_resolve, reject): void => {
    if (cancellation !== undefined) { off = cancellation.onCancel((): void => { reject(cancellationError()) }) }
  })
  let answer: InferenceSuffix | null = null
  try {
    answer = await Promise.race([Promise.resolve().then((): Promise<InferenceSuffix> => {
      throwIfCancelled(cancellation)
      return run()
    }), interrupted])
    throwIfCancelled(cancellation)
    return answer
  } finally {
    off()
    if (cancellation === undefined || !cancellation.isCancelled()) {
      calls.push(new ModelCallMeasurement(purpose, model, local, Date.now() - started, answer))
    }
  }
}

class ObservedWriterInference implements InferenceServer {
  private readonly server: InferenceServer
  private readonly owner?: OperationCancellation
  private readonly local: boolean
  private readonly model: string
  private readonly ready: boolean
  private readonly calls: ModelCallMeasurement[]

  constructor(local: boolean, cloud: CloudCompletionSettings, calls: ModelCallMeasurement[], owner?: OperationCancellation) {
    this.local = local
    this.owner = owner
    this.model = local ? LOCAL_MODEL.name : cloud.model
    this.ready = local || cloud.key.length > 0
    this.server = local ? new LlamaChatInferenceServer() : new CloudChatCompletions(cloud)
    this.calls = calls
  }

  async complete(prompt: InferencePrompt, options: InferenceOptions, cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    let owner = cancellation ?? this.owner
    throwIfCancelled(owner)
    if (!this.ready) { return new InferenceSuffix() }
    let controls = options
    if (!this.local) {
      controls = copyInferenceOptions(options)
      controls.observation.label = 'template'
    }
    return observeModelCall(this.calls, options.observation.label, this.model, this.local, owner,
      (): Promise<InferenceSuffix> => this.server.complete(prompt, controls, owner))
  }
}

class ChatInference implements InferenceServer {
  private readonly cloud: InferenceServer | null
  private readonly onToken: (piece: string) => void

  constructor(cloud: InferenceServer | null, onToken: (piece: string) => void) {
    this.cloud = cloud
    this.onToken = onToken
  }

  async complete(prompt: InferencePrompt, options: InferenceOptions, cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    try {
      let cloud = this.cloud
      return cloud === null ? await completeLocal(prompt, options, cancellation, this.onToken) :
        await cloud.complete(prompt, options, cancellation)
    } catch (e) {
      throwIfCancelled(cancellation)
      if (e instanceof CloudHttpError) { throw new Error('HTTP ' + e.status.toString() + ' ' + e.detail.substring(0, 200)) }
      throw new Error('Chat request failed: ' + (e as Error).message)
    }
  }
}

/** Chat and extraction use the release's default local prompt preparation. */
async function completeLocal(prompt: InferencePrompt, options: InferenceOptions, cancellation?: OperationCancellation,
    onToken?: (piece: string) => void): Promise<InferenceSuffix> {
  let payload: Record<string, Object> = { 'messages': prompt.messages, 'temperature': options.temperature, 'max_tokens': options.maxOutputTokens }
  if (options.tools.length > 0) { payload['tools'] = options.tools }
  let timing = new TurnTiming()
  timing.bodyChars = JSON.stringify(payload).length
  timing.sentAt = Date.now()
  let label = options.observation.label
  let round = options.observation.index
  try {
    let answer = await localChat(payload, (piece: string): void => {
      if (piece.length > 0) {
        timing.saw('content')
        if (onToken !== undefined) { onToken(piece) }
      }
    }, cancellation)
    throwIfCancelled(cancellation)
    timing.finishReason = answer.finishReason
    timing.inputTokens = answer.inputTokens
    timing.cachedTokens = answer.cacheHitTokens
    timing.outputTokens = answer.outputTokens
    let calls: Object[] = []
    for (let call of answer.toolCalls) {
      let traced: Record<string, Object> = { 'name': call.name, 'arguments': call.arguments }
      calls.push(traced)
    }
    if (calls.length > 0) { timing.saw('tool') }
    timing.endAt = Date.now()
    timing.toolCalls = calls.length
    if (label === 'chat') {
      // Chat measures from request start, including time waiting for the local queue.
      answer.prefillMs = (timing.firstByteAt > 0 ? timing.firstByteAt : timing.endAt) - timing.sentAt
    } else { noteService(SERVICE_DEEPSEEK, true) }
    logTurn(label, round, timing)
    traceTurn(label, round, timing, '', answer.text ?? '', calls, options.tools.length > 0)
    return answer
  } catch (e) {
    throwIfCancelled(cancellation)
    if (label !== 'chat') { noteService(SERVICE_DEEPSEEK, false, (e as Error).message) }
    throw e as Error
  }
}
