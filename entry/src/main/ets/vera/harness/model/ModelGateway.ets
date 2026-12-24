import { OperationCancellation, cancellationError, isCancelled, throwIfCancelled } from '../../OperationCancellation'
import { noteService, SERVICE_DEEPSEEK } from '../../ServiceHealth'
import type { SettingsStore } from '../../SettingsStore'
import { logTurn, traceTurn } from '../../VeraTiming'
import { ChatEndpoint, ThinkingDialect } from './cloud/ChatEndpoint'
import { ChatCompletionsTransport, ChatHttpError } from './cloud/ChatCompletionsTransport'
import { LocalInferenceServer } from './local/LocalInferenceServer'
import {
  InferenceOptions, InferencePrompt, InferenceServer, InferenceSuffix, InferenceUnsupportedError
} from './Inference'

/** Narrow view of the existing settings, injected so host checks can supply their own. */
export interface ModelSettings {
  getApiKey(): string
  getBaseUrl(): string
  getCloudModel(): string
  getModel(): string
  useLocalModel(): boolean
  cloudIsDeepSeek(): boolean
  getReasoningEffort(): string
  providerLabel(local: boolean): string
  hasExaKey(): boolean
}

export class InferenceResult {
  error: string | undefined = undefined
  status: number = 0
  suffix: InferenceSuffix = new InferenceSuffix()
  attempts: number = 0
}

export class ModelGateway {
  private readonly settings: ModelSettings

  constructor(settings: ModelSettings) {
    this.settings = settings
  }

  /** Preferred target has a configured backend (local enabled, or a cloud key). */
  available(): boolean { return this.settings.useLocalModel() || this.settings.getApiKey().length > 0 }
  cloudAvailable(): boolean { return this.settings.getApiKey().length > 0 }
  /** Whether this gateway's preferred target is the phone (used by discovery/search sizing, not routing). */
  usesLocal(): boolean { return this.settings.useLocalModel() }
  hasExaKey(): boolean { return this.settings.hasExaKey() }

  async complete(prompt: InferencePrompt, options: InferenceOptions,
      cancellation?: OperationCancellation): Promise<InferenceResult> {
    return this.completeOn(this.settings.useLocalModel(), prompt, options, cancellation)
  }

  async completeCloud(prompt: InferencePrompt, options: InferenceOptions,
      cancellation?: OperationCancellation): Promise<InferenceResult> {
    return this.completeOn(false, prompt, options, cancellation)
  }

  private async completeOn(local: boolean, prompt: InferencePrompt, options: InferenceOptions,
      cancellation?: OperationCancellation): Promise<InferenceResult> {
    let startedAt = Date.now()
    let result = new InferenceResult()
    let suffix = new InferenceSuffix()
    let attempts = 0
    let onAttempt = (): void => { attempts++ }
    try {
      let server = this.serverFor(local, onAttempt)
      suffix = await server.complete(prompt, options, cancellation)
      throwIfCancelled(cancellation)
    } catch (e) {
      if (isCancelled(cancellation) || (e as Error).name === 'OperationCancelledError') {
        result.error = 'Operation cancelled'
        throw cancellationError()
      }
      if (e instanceof InferenceUnsupportedError) {
        result.error = (e as Error).message
        throw e
      }
      let message = (e as Error).message
      if (typeof message !== 'string' || message.length === 0) { message = 'Request failed' }
      result.error = message
      if (e instanceof ChatHttpError) { result.status = (e as ChatHttpError).status }
      noteService(SERVICE_DEEPSEEK, false, message)
    }
    result.suffix = suffix
    let elapsed = Date.now() - startedAt
    result.attempts = attempts > 0 ? attempts : 1
    let spend = result.suffix.spend
    spend.label = options.label
    spend.provider = this.settings.providerLabel(local)
    spend.model = local ? this.settings.getModel() : this.settings.getCloudModel()
    spend.onPhone = local
    spend.ok = result.error === undefined
    spend.error = result.error ?? ''
    if (spend.calls === 0) { spend.calls = 1 }
    if (result.error === undefined) { noteService(SERVICE_DEEPSEEK, true) }
    this.trace(options, suffix, elapsed)
    return result
  }

  private trace(options: InferenceOptions, suffix: InferenceSuffix, elapsedMs: number): void {
    let timings = suffix.spend.timings
    if (timings.endAt === 0) { timings.endAt = timings.sentAt + elapsedMs }
    suffix.spend.modelMs = timings.totalMs()
    let src = options.label.length > 0 ? options.label : 'model'
    let round = 1
    logTurn(src, round, suffix)
    traceTurn(src, round, suffix, options.tools.length > 0 && options.toolChoice === 'auto')
  }

  private serverFor(local: boolean, onAttempt: () => void): InferenceServer {
    if (local) { return new LocalInferenceServer() }
    let dialect: ThinkingDialect = this.settings.cloudIsDeepSeek() ? 'deepseek' :
      (this.settings.getCloudModel().length > 0 ? 'compatible' : 'none')
    let endpoint = new ChatEndpoint(this.settings.getBaseUrl(), this.settings.getApiKey(), this.settings.getCloudModel(),
      this.settings.providerLabel(false), dialect, this.settings.getReasoningEffort())
    return new ChatCompletionsTransport(endpoint, onAttempt)
  }

}

/** Production view over the app's SettingsStore instance; constructed by composition, not a module singleton. */
export class SettingsModelView implements ModelSettings {
  private readonly store: SettingsStore

  constructor(store: SettingsStore) { this.store = store }

  getApiKey(): string { return this.store.getApiKey() }
  getBaseUrl(): string { return this.store.getBaseUrl() }
  getCloudModel(): string { return this.store.getCloudModel() }
  getModel(): string { return this.store.getModel() }
  useLocalModel(): boolean { return this.store.useLocalModel() }
  cloudIsDeepSeek(): boolean { return this.store.cloudIsDeepSeek() }
  getReasoningEffort(): string { return this.store.getReasoningEffort() }
  providerLabel(local: boolean): string { return this.store.providerLabel(local) }
  hasExaKey(): boolean { return this.store.hasExaKey() }
}
