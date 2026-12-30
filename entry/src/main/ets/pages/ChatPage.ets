import { KeyboardAvoidMode, SymbolGlyphModifier } from '@kit.ArkUI'
import { common } from '@kit.AbilityKit'
import { VeraPreview, VeraPreviewController } from '../components/VeraPreview'
import { loadRawfileText } from '../vera/RawfileText'
import { logMark, logStep, initTrace } from '../vera/VeraTiming'
import { settings } from '../vera/SettingsStore'
import { ModelGateway, ModelSettings } from '../vera/harness/model/ModelGateway'
import { consent } from '../vera/VeraConsentStore'
import { describeCatalogForPrompt } from '../vera/VeraUiCatalog'
import { ensureCapabilities } from '../vera/VeraCapabilities'
import { modelSupportNote } from '../vera/VeraEmbeddings'
import { loadCatalogFile } from '../vera/VeraCatalogFile'
import { OperationCancellation } from '../vera/OperationCancellation'
import { ChatHarness } from '../vera/harness/ChatHarness'
import { ProposeWidgetTool, WidgetProposal, WidgetProposalOutcome } from '../vera/harness/tools/ProposeWidgetTool'
import { AttemptStat, ReplyStats, costOf, formatUsd, formatMs, speedOf } from '../vera/VeraChatStats'
import { store } from '../vera/ProjectStore'
import { AgentSession } from '../vera/harness/session/AgentSession'
import { sessions } from '../vera/harness/session/FileSessionStore'
import { SessionMessage } from '../vera/harness/session/SessionTypes'
import { InferenceMessage } from '../vera/harness/model/Inference'
import { widgets, WidgetRevision } from '../vera/widgets/WidgetStore'
import { WidgetBuildCallbacks, WidgetDevelopmentService } from '../vera/widgets/WidgetDevelopmentService'
import { AppRouteParams } from '../vera/AppNavigation'
import { app, TonalButton } from '../components/AppStyle'
import { settingsMenuItem } from '../components/SettingsEntry'
import { ChatStarters, STARTERS_ZH, STARTERS_EN } from '../components/ChatStarters'

const APP_NONE: string = 'none'
const APP_DESCRIBING: string = 'describing'
const APP_BUILDING: string = 'building'
const APP_READY: string = 'ready'
const APP_FAILED: string = 'failed'
const SCROLL_EVERY_MS: number = 150

/**
 * One chat message. Observed, so a reply can grow while it streams and a
 * widget can arrive in it later without the list rebuilding the row: a rebuilt
 * row would throw away the running widget and its state.
 */
@Observed
class ChatMessage {
  id: number = 0
  role: string = 'user'
  /** Text before the widget, or all of it when there is no widget. */
  before: string = ''
  appDescription: string = ''
  appState: string = APP_NONE
  vbc2: string = ''
  /** While building: a static picture of the program written so far (VeraWidgetPreview). Never saved. */
  previewVbc2: string = ''
  /** While building: what the builder is doing, shown in the bubble. Never saved. */
  buildStatus: string = ''
  source: string = ''
  originalRequest: string = ''
  update: boolean = false
  previewController: VeraPreviewController = new VeraPreviewController()
  /** Fences callbacks from a VeraPreview instance after this page disappears. */
  previewGeneration: number = 0
  error: string = ''
  // What the turn cost, in the same terms the Generate screen uses.
  chatMs: number = 0
  chatTtftMs: number = 0
  chatInput: number = 0
  chatCached: number = 0
  chatOutput: number = 0
  searches: number = 0
  searchMs: number = 0
  /** What web_search returned for this reply (earlierSearchResults). */
  searchResults: string[] = []
  widgetMs: number = 0
  attempts: AttemptStat[] = []
  /** Session turn and status used by UI/history marks. */
  turnId: string = ''
  outdated: boolean = false
  stateKey: string = ''
  widgetId: string = ''
  revisionId: string = ''
  sessionAttached: boolean = false
  widgetAttached: boolean = false
}

/** Everything a set of messages cost, summed. */
class Tally {
  ms: number = 0
  llmMs: number = 0
  deviceMs: number = 0
  searchMs: number = 0
  searches: number = 0
  input: number = 0
  cached: number = 0
  output: number = 0
  widgets: number = 0
  attempts: number = 0
  cost: number = 0
}

function tallyOf(messages: ChatMessage[]): Tally {
  let t = new Tally()
  for (let m of messages) {
    t.ms = t.ms + m.chatMs + m.searchMs + m.widgetMs
    t.llmMs = t.llmMs + m.chatMs
    t.searchMs = t.searchMs + m.searchMs
    t.searches = t.searches + m.searches
    t.input = t.input + m.chatInput
    t.cached = t.cached + m.chatCached
    t.output = t.output + m.chatOutput
    t.cost = t.cost + costOf(m.chatInput, m.chatCached, m.chatOutput)
    if (m.vbc2.length > 0) { t.widgets++ }
    for (let a of m.attempts) {
      t.llmMs = t.llmMs + a.genMs
      t.deviceMs = t.deviceMs + a.compileMs
      t.input = t.input + a.inputTokens
      t.cached = t.cached + a.cachedTokens
      t.output = t.output + a.outputTokens
      t.attempts++
      t.cost = t.cost + costOf(a.inputTokens, a.cachedTokens, a.outputTokens)
    }
  }
  return t
}

@Component
struct StatCell {
  @Prop label: string = ''
  @Prop value: string = ''
  @Prop note: string = ''

  build() {
    // Two nodes on purpose: the outer one owns the width, the inner one the
    // padding, so a padded node with a layout weight cannot outgrow its parent.
    Column() {
      Column({ space: 2 }) {
        Text(this.label).fontSize(10).fontColor(app.inkMuted).maxLines(1)
        Text(this.value).fontSize(17).fontWeight(FontWeight.Bold).fontColor(app.inkStrong)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.note).fontSize(10).fontColor(app.inkMuted).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .padding(10)
    }
    .layoutWeight(1)
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor(app.surface)
    .borderRadius(8)
  }
}

/** The numbers for a set of messages, laid out like the Generate screen's metrics pane. */
@Component
struct StatsPanel {
  @Prop tally: Tally = new Tally()
  @Prop attempts: AttemptStat[] = []
  @Prop heading: string = ''
  /** The widget description this reply handed to the builder; empty when it built none. */
  @Prop widgetLine: string = ''
  @Prop widgetUpdate: boolean = false

  private fresh(): number {
    let f = this.tally.input - this.tally.cached
    return f > 0 ? f : 0
  }

  private cacheNote(): string {
    if (this.tally.cached === 0 || this.tally.input === 0) { return 'nothing reused' }
    return 'reused by ' + settings.providerLabel(settings.useLocalModel()) + ', ' + Math.round(this.tally.cached * 100 / this.tally.input).toString() + '%'
  }

  build() {
    Column({ space: 8 }) {
      if (this.heading.length > 0) {
        Text(this.heading).fontSize(11).fontColor(app.inkMuted).width('100%')
      }
      if (this.widgetLine.length > 0) {
        Column({ space: 4 }) {
          Text(this.widgetUpdate ? 'App request (change to the previous app)' : 'App request')
            .fontSize(10).fontColor(app.inkMuted)
          Text(this.widgetLine).fontSize(12).fontColor(app.inkStrong).fontFamily('monospace')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(10)
        .backgroundColor(app.surface)
        .borderRadius(8)
      }
      Row({ space: 8 }) {
        StatCell({ label: 'Time', value: formatMs(this.tally.ms),
          note: this.tally.attempts > 0 ? 'reply and app' : 'reply' }).layoutWeight(1)
        StatCell({ label: 'Cost', value: '~' + formatUsd(this.tally.cost),
          note: 'incl. failed attempts' }).layoutWeight(1)
      }.width('100%')
      Row({ space: 8 }) {
        StatCell({ label: 'LLM wall', value: formatMs(this.tally.llmMs), note: 'all calls' }).layoutWeight(1)
        StatCell({ label: 'On device', value: formatMs(this.tally.deviceMs), note: 'compiler only' }).layoutWeight(1)
      }.width('100%')
      Row({ space: 8 }) {
        StatCell({ label: 'Input', value: this.tally.input.toString() + ' toks',
          note: 'rules, history, request' }).layoutWeight(1)
        StatCell({ label: 'Cached', value: this.tally.cached.toString() + ' toks', note: this.cacheNote() }).layoutWeight(1)
      }.width('100%')
      Row({ space: 8 }) {
        StatCell({ label: 'Fresh', value: this.fresh().toString() + ' toks',
          note: 'input at full price' }).layoutWeight(1)
        StatCell({ label: 'Output', value: this.tally.output.toString() + ' toks',
          note: 'text and programs' }).layoutWeight(1)
      }.width('100%')
      if (this.tally.searches > 0) {
        Row({ space: 8 }) {
          StatCell({ label: 'Web search', value: this.tally.searches.toString() + ' calls',
            note: formatMs(this.tally.searchMs) + ' in all' }).layoutWeight(1)
          StatCell({ label: 'Apps', value: this.tally.widgets.toString(),
            note: this.tally.attempts.toString() + (this.tally.attempts === 1 ? ' build attempt' : ' build attempts') }).layoutWeight(1)
        }.width('100%')
      } else if (this.tally.attempts > 0) {
        Row({ space: 8 }) {
          StatCell({ label: 'Apps', value: this.tally.widgets.toString(),
            note: this.tally.attempts.toString() + (this.tally.attempts === 1 ? ' build attempt' : ' build attempts') }).layoutWeight(1)
        }.width('100%')
      }
      ForEach(this.attempts, (a: AttemptStat) => {
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Text('#' + a.attempt.toString()).fontSize(13).fontWeight(FontWeight.Bold)
            Text(a.success ? '✓' : '✗ ' + a.verdict)
              .fontSize(11)
              .fontColor(a.success ? app.successInk : app.dangerInk)
              .backgroundColor(a.success ? app.successFill : app.dangerFill)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(6)
              .maxLines(2)
          }.width('100%')
          Row({ space: 8 }) {
            StatCell({ label: 'Wait', value: a.ttftMs > 0 ? formatMs(a.ttftMs) : '—',
              note: 'until first token' }).layoutWeight(1)
            if (a.thinkMs > 0) {
              StatCell({ label: 'Think', value: formatMs(a.thinkMs), note: 'reasoning' }).layoutWeight(1)
            }
            StatCell({ label: 'Write', value: formatMs(Math.max(0, a.genMs - a.ttftMs - a.thinkMs)),
              note: 'streaming code' }).layoutWeight(1)
          }.width('100%').alignItems(VerticalAlign.Top)
          Row({ space: 8 }) {
            StatCell({ label: 'Compile', value: a.compileMs > 0 ? formatMs(a.compileMs) : '—',
              note: 'on device' }).layoutWeight(1)
            StatCell({ label: 'Speed', value: speedOf(a), note: 'output after the wait' }).layoutWeight(1)
          }.width('100%').alignItems(VerticalAlign.Top)
          Row({ space: 8 }) {
            StatCell({ label: 'Preview', value: a.previewMs > 0 ? formatMs(a.previewMs) : '—',
              note: 'picture before handlers' }).layoutWeight(1)
            StatCell({ label: 'Lead', value: a.previewMs > 0 ? formatMs(Math.max(0, a.genMs - a.previewMs)) : '—',
              note: 'shown before done' }).layoutWeight(1)
          }.width('100%').alignItems(VerticalAlign.Top)
        }
        .width('100%')
        .padding(10)
        .backgroundColor(app.surface)
        .borderRadius(8)
      })
    }
    .width('100%')
    .padding(10)
    .backgroundColor(app.background)
    .borderRadius(10)
  }
}

@Component
struct MessageBubble {
  @ObjectLink msg: ChatMessage
  @Prop showStats: boolean = false
  @Prop chatId: string = ''
  @Prop destinationHidden: boolean = false
  @State showCode: boolean = false

  build() {
    Column({ space: 8 }) {
      if (this.msg.outdated) {
        Text('Outdated')
          .fontSize(10)
          .fontColor(app.inkMuted)
          .padding({ left: 8, right: 8, top: 2, bottom: 2 })
          .backgroundColor(app.surface)
          .borderRadius(6)
      }
      if (this.msg.before.length > 0) {
        Text(this.msg.before)
          .fontSize(16)
          .fontColor(this.msg.role === 'user' ? app.surface : app.inkStrong)
          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
          .backgroundColor(this.msg.role === 'user' ? app.primary : app.surface)
          .borderRadius(14)
          .constraintSize({ maxWidth: '85%' })
          .copyOption(CopyOptions.LocalDevice)
      }
      if (this.msg.appState === APP_DESCRIBING) {
        Text('Planning an app...')
          .fontSize(13)
          .fontColor(app.inkSoft)
          .padding(12)
          .backgroundColor(app.surface)
          .borderRadius(14)
      }
      if (this.msg.appState === APP_BUILDING && this.msg.previewVbc2.length === 0) {
        Row({ space: 8 }) {
          LoadingProgress().width(18).height(18)
          Text(this.msg.buildStatus.length > 0 ? this.msg.buildStatus : 'Building an app...')
            .fontSize(13).fontColor(app.inkSoft).layoutWeight(1)
        }
        .padding(12)
        .backgroundColor(app.surface)
        .borderRadius(14)
      } else if (this.msg.appState === APP_FAILED) {
        Text(this.msg.error === 'Stopped' ? 'App stopped' : 'The app could not be built: ' + this.msg.error.substring(0, 240))
          .fontSize(12)
          .fontColor(app.dangerInk)
          .padding(10)
          .backgroundColor(app.dangerFill)
          .borderRadius(10)
          .copyOption(CopyOptions.LocalDevice)
      }
      // One branch for the preview and the finished widget, so the same
      // renderer is handed the finished program in place instead of a new one
      // appearing where the picture was.
      if (this.msg.appState === APP_READY || (this.msg.appState === APP_BUILDING && this.msg.previewVbc2.length > 0)) {
        VeraPreview({ controller: this.msg.previewController,
          previewOnly: this.msg.appState !== APP_READY, destinationHidden: this.destinationHidden,
          vbc2: this.msg.appState === APP_READY ? this.msg.vbc2 : this.msg.previewVbc2, embedded: true,
          persistKey: this.msg.stateKey.length > 0 ? this.msg.stateKey : '' })
          .width('100%')
          .borderRadius(14)
          .clip(true)
          .backgroundColor(app.surface)
          .opacity(this.msg.appState === APP_READY ? 1 : 0.6)
        if (this.msg.appState === APP_BUILDING) {
          Row({ space: 8 }) {
            LoadingProgress().width(14).height(14)
            Text(this.msg.buildStatus.length > 0 ? this.msg.buildStatus : 'Finishing the app...')
              .fontSize(12).fontColor(app.inkMuted).layoutWeight(1)
          }
          .width('100%')
          .padding({ left: 4, right: 4 })
        }
      }
      if (this.showStats && this.msg.role === 'assistant' && this.msg.chatInput + this.msg.attempts.length > 0) {
        StatsPanel({ tally: tallyOf([this.msg]), attempts: this.msg.attempts, heading: 'This reply',
          widgetLine: this.msg.appDescription, widgetUpdate: this.msg.update })
      }
      // The program behind the widget, next to the numbers about how it was
      // built. Collapsed by default: a whole program would push the next
      // message out of view.
      if (this.showStats && this.msg.role === 'assistant' && this.msg.source.length > 0) {
        Column({ space: 6 }) {
          Row() {
            Text('App code').fontSize(13).fontColor(app.inkSoft).layoutWeight(1)
            Text(this.showCode ? 'Hide' : 'Show').fontSize(13).fontColor(app.primary)
          }
          .width('100%')
          .onClick(() => { this.showCode = !this.showCode })
          if (this.showCode) {
            Scroll() {
              Text(this.msg.source)
                .fontSize(11)
                .fontFamily('monospace')
                .fontColor(app.inkStrong)
                .width('100%')
                .copyOption(CopyOptions.LocalDevice)
            }
            .width('100%')
            .constraintSize({ maxHeight: 420 })
            .scrollBar(BarState.Auto)
          }
        }
        .width('100%')
        .padding(10)
        .backgroundColor(app.surface)
        .borderRadius(10)
      }
    }
    .width('100%')
    .alignItems(this.msg.role === 'user' ? HorizontalAlign.End : HorizontalAlign.Start)
  }
}

class ChatPageParams extends AppRouteParams {
  prompt: string = ''
  run: string = ''
}

/**
 * Lifetime of one user turn. A turn owns its reply and any widget build
 * started from that reply. It remains valid after ChatHarness.run completes while
 * its queued widget build is still running.
 */
class ChatRunContext implements OperationCancellation {
  id: number = 0
  pageGeneration: number = 0
  cancelled: boolean = false
  replyFinished: boolean = false
  pendingBuilds: number = 0
  private cancelCallbacks: (() => void)[] = []

  constructor(id: number, pageGeneration: number) {
    this.id = id
    this.pageGeneration = pageGeneration
  }

  isCancelled(): boolean {
    return this.cancelled
  }

  onCancel(callback: () => void): () => void {
    if (this.cancelled) {
      callback()
      return (): void => {}
    }
    this.cancelCallbacks.push(callback)
    return (): void => {
      this.cancelCallbacks = this.cancelCallbacks.filter((item: () => void): boolean => item !== callback)
    }
  }

  cancel(): void {
    if (this.cancelled) { return }
    this.cancelled = true
    let callbacks = this.cancelCallbacks
    this.cancelCallbacks = []
    for (let callback of callbacks) {
      try { callback() } catch (_e) {}
    }
  }
}

@Component
export struct ChatPage {
  params: AppRouteParams = new AppRouteParams()
  private disposed: boolean = false
  /** Monotonically changes on each appearance/disappearance of this page. */
  private lifecycleGeneration: number = 0
  private nextRunId: number = 1
  private activeRuns: ChatRunContext[] = []

  @Consume('navPathStack') pathStack: NavPathStack

  @State messages: ChatMessage[] = []
  @State draft: string = ''
  @State busy: boolean = false
  @State canStop: boolean = false
  @State status: string = ''
  // The active model, mirrored from settings so the idle status line can show it
  // and re-render when it changes (e.g. the model was picked on the Generate page
  // while Chat was in the background). settings is not @State, so reading it
  // directly would not refresh; synced in aboutToAppear and NavDestination.onShow.
  @State selectedModel: string = ''
  @State showStats: boolean = false
  @State destinationHidden: boolean = false
  @State chatId: string = ''
  @State title: string = ''
  private chatSession: AgentSession | null = null
  private widgetService: WidgetDevelopmentService = new WidgetDevelopmentService()
  private scroller: Scroller = new Scroller()
  private skillPrompt: string = ''
  private resourcesReady: Promise<void> | null = null
  private resourcesLoaded: boolean = false
  private nextId: number = 1
  private lastScrollAt: number = 0
  /** Widget builds run one at a time: the DeepSeek engine has a single generation in flight. */
  private buildQueue: Promise<void> = Promise.resolve()
  /** The composed template a completion started from, kept for when the model cannot finish it. */

  private isPageActive(generation: number): boolean {
    return !this.disposed && generation === this.lifecycleGeneration
  }

  private isRunActive(run: ChatRunContext): boolean {
    return !run.cancelled && this.isPageActive(run.pageGeneration)
  }

  private createRun(): ChatRunContext {
    let run = new ChatRunContext(this.nextRunId++, this.lifecycleGeneration)
    this.activeRuns.push(run)
    this.canStop = true
    return run
  }

  private releaseRunIfIdle(run: ChatRunContext): void {
    if (run.cancelled || (run.replyFinished && run.pendingBuilds === 0)) {
      this.activeRuns = this.activeRuns.filter((item: ChatRunContext): boolean => item.id !== run.id)
    }
    if (!this.disposed) { this.canStop = this.activeRuns.length > 0 }
  }

  private cancelActiveRuns(): void {
    for (let run of this.activeRuns) {
      run.cancel()
    }
    this.activeRuns = []
    if (!this.disposed) { this.canStop = false }
  }

  private stopChat(): void {
    if (this.disposed || !this.canStop) { return }
    this.cancelActiveRuns()
    for (let msg of this.messages) {
      if (msg.appState === APP_DESCRIBING || msg.appState === APP_BUILDING) {
        msg.previewGeneration++
        msg.appState = APP_FAILED
        msg.error = 'Stopped'
      }
      msg.previewVbc2 = ''
      msg.buildStatus = ''
    }
    this.busy = false
    this.status = 'Stopped'
    this.scrollDown(true)
  }

  private hostContext(): common.Context {
    let context = this.getUIContext().getHostContext()
    if (context === undefined) {
      this.status = 'Chat host context is unavailable'
      throw new Error(this.status)
    }
    return context
  }

  aboutToAppear(): void {
    this.disposed = false
    this.lifecycleGeneration++
    this.busy = false
    this.canStop = false
    let generation = this.lifecycleGeneration
    let dir = this.hostContext().filesDir
    settings.init(dir)
    this.selectedModel = settings.getModel()
    consent.init(dir)
    // The store VeraPreview saves a widget's state in, and the chats themselves.
    store.init(dir)
    sessions.init(dir)
    widgets.init(dir)
    initTrace(dir)
    this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE)
    let params = this.params as ChatPageParams
    let runOnOpen = false
    if (params.chatId.length > 0) {
      this.openChat(params.chatId)
    } else {
      this.draft = params.prompt || ''
      runOnOpen = (params.run || '').length > 0 && this.draft.trim().length > 0
    }
    this.loadResources(generation).then((): void => {
      if (this.isPageActive(generation) && runOnOpen) { this.send().catch((_e: Error): void => {}) }
    }).catch((_e: Error): void => {})
  }

  aboutToDisappear(): void {
    // Fence first: any continuation/callback arriving below this point is stale.
    this.disposed = true
    this.lifecycleGeneration++
    this.cancelActiveRuns()
    for (let msg of this.messages) {
      // Invalidate callbacks held by VeraPreview instances from this page lifetime.
      msg.previewGeneration++
    }
    // A not-yet-completed resource load belonged to the old page generation.
    // Let its underlying reads finish, but allow a new appearance to retry.
    if (!this.resourcesLoaded) { this.resourcesReady = null }
  }

  private destinationShown(): void {
    if (this.disposed) { return }
    this.destinationHidden = false
    // The model may have been changed on the Generate page while this page was in
    // the background; re-read it so the idle status line shows what a reply will use.
    this.selectedModel = settings.getModel()
    if (!settings.hasApiKey()) {
      this.status = 'No cloud API key yet (see CLAUDE.md)'
    } else if (this.status.startsWith('No cloud API key') || this.status.startsWith('No DeepSeek')) {
      this.status = ''
    }
  }

  /**
   * The idle status line: the ready line plus the model-support note (stub-build
   * warning) when there is one, so the note no longer hides the provider/model.
   * With no key, just the note (if any). Shown only when status is empty -- i.e.
   * not Thinking, not an error, not the no-key prompt.
   */
  private idleLine(): string {
    let note = modelSupportNote()
    // Provider, model and key are for working on the app: the line speaks only when something needs saying.
    return note
  }

  /** Brings a saved chat back. A widget that was still building when it was closed cannot be resumed. */
  /** Rebuild UI rows from the durable session and widget artifacts. */
  private openChat(id: string): void {
    let session = sessions.load(id)
    if (session === null) { return }
    this.chatSession = session
    this.chatId = session.id
    this.title = ''
    let maxId = 0
    for (let m of session.messages) { if (m.messageId > maxId) { maxId = m.messageId } }
    this.nextId = maxId + 1
    this.messages = this.projectSession(session, true)
  }

  private projectSession(session: AgentSession, loaded: boolean): ChatMessage[] {
    let rows: ChatMessage[] = []
    let attachments = widgets.attachmentsForSession(session.id)
    let inactiveTurns = session.inactiveTurnIds()
    let inactiveMessages = session.inactiveMessageIds()
    for (let message of session.allMessages()) {
      if (message.turnId.length === 0) { continue }
      if (message.body.role !== 'user' && message.body.role !== 'assistant') { continue }
      if (message.body.content.length === 0 && message.body.toolCalls.length === 0) { continue }
      if (message.origin === 'agent_context' || message.origin === 'loop_policy' || message.origin === 'compaction') { continue }
      if (message.body.role === 'assistant' && message.body.toolCalls.length > 0 && message.body.content.trim().length === 0) {
        let attached = false
        for (let a of attachments) { if (a.messageId === message.messageId) { attached = true; break } }
        if (!attached) { continue }
      }
      let row = new ChatMessage()
      row.id = message.messageId
      row.role = message.body.role
      row.before = message.body.content
      row.turnId = message.turnId
      row.sessionAttached = true
      row.outdated = inactiveMessages.indexOf(message.messageId) >= 0 || inactiveTurns.indexOf(message.turnId) >= 0
      for (let record of session.invocations) {
        if (record.turnId !== message.turnId) { continue }
        let usage = record.invocation.usage
        if (usage.inputTokens >= 0) { row.chatInput += usage.inputTokens }
        if (usage.cachedTokens >= 0) { row.chatCached += usage.cachedTokens }
        if (usage.outputTokens >= 0) { row.chatOutput += usage.outputTokens }
        let timings = record.invocation.timings
        if (timings.firstContentAt > 0 && timings.sentAt > 0 && row.chatTtftMs === 0) {
          row.chatTtftMs = timings.firstContentAt - timings.sentAt
        }
        if (timings.endAt > timings.sentAt) { row.chatMs += timings.endAt - timings.sentAt }
      }
      for (let a of attachments) {
        if (a.messageId !== message.messageId) { continue }
        row.widgetId = a.widgetId
        row.revisionId = a.revisionId
        row.stateKey = a.stateKey
        row.widgetAttached = true
        let revision = widgets.revision(a.widgetId, a.revisionId)
        if (revision !== null) {
          row.appDescription = revision.description
          row.source = revision.source
          row.vbc2 = revision.vbc2
          row.originalRequest = revision.originalRequest
          row.update = revision.parentRevisionId.length > 0
          row.error = revision.error
          row.appState = revision.status === 'ready' ? APP_READY :
            (revision.status === 'building' ? (loaded ? APP_FAILED : APP_BUILDING) : APP_FAILED)
          if (revision.status === 'building' && loaded) {
            row.error = 'The chat was closed while this app was still being built.'
          }
          row.attempts = revision.attempts as AttemptStat[]
        }
      }
      rows.push(row)
    }
    if (rows.length > 0) {
      let first = rows.find((r: ChatMessage): boolean => r.role === 'user')
      if (first !== undefined) {
        this.title = first!.before.length > 48 ? first!.before.substring(0, 48) + '...' : first!.before
      }
    }
    return rows
  }

  private async loadResources(pageGeneration: number): Promise<void> {
    if (this.resourcesLoaded) { return }
    if (this.resourcesReady === null) {
      this.resourcesReady = (async (): Promise<void> => {
        try {
          let context = this.hostContext()
          let capabilities = ensureCapabilities(context)
          loadCatalogFile(context.filesDir)
          let skill = await loadRawfileText(context.resourceManager, 'vera-skill.txt')
          if (!this.isPageActive(pageGeneration)) { return }
          let widget = await loadRawfileText(context.resourceManager, 'vera-widget.txt')
          if (!this.isPageActive(pageGeneration)) { return }
          if (skill.trim().length === 0 || widget.trim().length === 0) {
            throw new Error('Widget prompt resources are empty.')
          }
          let prompt = skill
            .replace('{{UI_CATALOG}}', describeCatalogForPrompt())
            .replace('{{UI_TOOL_NOTE}}\n', '') + widget
          await capabilities
          if (!this.isPageActive(pageGeneration)) { return }
          this.skillPrompt = prompt
          this.resourcesLoaded = true
          // The model-support note (stub-build warning) is shown by idleLine()
          // alongside the provider/model, not parked in status where it would
          // hide the ready line on a stub build.
        } catch (e) {
          if (this.isPageActive(pageGeneration)) {
            this.status = 'Failed to load resources: ' + (e as Error).message
          }
          throw e as Error
        }
      })()
    }
    await this.resourcesReady!
  }

  private scrollDown(force: boolean = false): void {
    let generation = this.lifecycleGeneration
    if (!this.isPageActive(generation)) { return }
    let now = Date.now()
    if (!force && now - this.lastScrollAt < SCROLL_EVERY_MS) { return }
    this.lastScrollAt = now
    setTimeout((): void => {
      if (this.isPageActive(generation)) {
        this.scroller.scrollEdge(Edge.Bottom)
      }
    }, 60)
  }

  /** Stream visible text. The tool handoff has no inline marker, so all streamed text is the prose before a widget. */
  private showReplyText(msg: ChatMessage, text: string, run: ChatRunContext): void {
    if (!this.isRunActive(run)) { return }
    if (this.disposed) { return }
    msg.before = text.trim()
    this.scrollDown()
  }

  /**
   * The saved chats. This page is replaced by the list rather than covered by
   * it, so Back from a chat opened there returns to the list, and from the
   * list to the projects. The chat is saved on the way out, as on Back.
   */
  private openHistory(): void {
    if (this.disposed) { return }
    if (this.pathStack.getAllPathName().indexOf('chatList') >= 0) {
      this.pathStack.popToName('chatList')
      return
    }
    this.pathStack.replacePath({ name: 'chatList', param: new AppRouteParams() })
  }

  /** Marks the previous attempt outdated, keeps its rows visible, and sends a new attempt. */
  private retryLast(): void {
    if (this.busy || this.messages.length === 0) { return }
    let last = this.messages[this.messages.length - 1]
    if (last.role !== 'user') { return }
    let session = this.chatSession
    if (session !== null) {
      let turnId = last.turnId
      if (turnId.length === 0) {
        for (let i = session.messages.length - 1; i >= 0; i--) {
          let m = session.messages[i]
          if (m.body.role === 'user' && m.turnId.length > 0) { turnId = m.turnId; break }
        }
      }
      if (turnId.length > 0) { session.markHistory([turnId], [], 'outdated', 'retried') }
    }
    last.outdated = true
    this.draft = last.before
    this.send().catch((_e: Error): void => {})
  }

  private async send(): Promise<void> {
    let text = this.draft.trim()
    if (this.disposed || text.length === 0 || this.busy) { return }
    if (this.chatSession === null) {
      this.chatSession = sessions.create('chat')
      this.chatId = this.chatSession.id
    }
    let session = this.chatSession!
    let gateway = new ModelGateway(new ModelSettings(settings))
    let run = this.createRun()
    this.busy = true
    if (this.draft.trim() === text) { this.draft = '' }
    if (this.title.length === 0) {
      this.title = text.length > 48 ? text.substring(0, 48) + '...' : text
    }
    let mine = new ChatMessage()
    mine.id = this.nextId++
    mine.role = 'user'
    mine.before = text
    let reply = new ChatMessage()
    reply.id = this.nextId++
    reply.role = 'assistant'
    this.messages = [...this.messages, mine, reply]
    this.scrollDown(true)
    this.status = 'Thinking...'
    let stats = new ReplyStats()
    let turnsBefore = session.turns.length
    let sawText = false
    logMark('chat-send', 'chars=' + text.length.toString())
    try {
      let capsStartedAt = Date.now()
      await ensureCapabilities(this.hostContext())
      if (!this.isRunActive(run)) { return }
      logStep('ensure-capabilities', capsStartedAt)
      let proposeWidget = new ProposeWidgetTool((proposal: WidgetProposal): WidgetProposalOutcome =>
        this.handleWidgetProposal(proposal, reply, text, run, gateway))
      let harness = new ChatHarness(gateway, proposeWidget)
      harness.prepare(session)
      let annotations: string[] = []
      for (let a of widgets.attachmentsForSession(session.id)) {
        let rev = widgets.revision(a.widgetId, a.revisionId)
        if (rev !== null && rev.status === 'ready') {
          annotations.push('[widget messageId=' + a.messageId.toString() + ', status=ready: ' + rev.description + ']')
        }
      }
      if (annotations.length > 0) {
        session.appendContext(InferenceMessage.system('Earlier widgets in this conversation:\n' + annotations.join('\n')), 'agent_context')
      }
      let raw = await harness.run(session, InferenceMessage.user(text),
        (soFar: string): void => {
          if (!this.isRunActive(run)) { return }
          if (!sawText) { sawText = true; logMark('chat-first-text') }
          if (this.status === 'Thinking...') { this.status = '' }
          this.showReplyText(reply, soFar, run)
        }, (status: string): void => {
          if (!this.isRunActive(run)) { return }
          this.status = status.length > 0 ? status : 'Thinking...'
        }, stats, (verified: string): void => {
          if (!this.isRunActive(run)) { return }
          reply.searchResults.push(verified)
        }, run)
      if (!this.isRunActive(run)) { return }
      if (raw.trim().length === 0 && reply.appState === APP_NONE) {
        throw new Error('The model did not send a reply or propose a widget. Try again.')
      }
      this.status = ''
      logMark('chat-reply-done')
      console.info('VERA-CHAT reply: ' + raw)
      this.showReplyText(reply, raw, run)
    } catch (e) {
      if (this.isRunActive(run)) {
        this.status = (e as Error).message
        if (reply.appState === APP_DESCRIBING) {
          reply.appState = APP_FAILED
          reply.error = 'The reply ended before the app request was complete.'
        }
        // An empty transient placeholder was never a session message; leave the user turn visible.
        if (reply.before.length === 0 && reply.appState === APP_NONE) {
          this.messages = this.messages.filter((m: ChatMessage): boolean => m.id !== reply.id)
        }
      }
    } finally {
      try {
        if (this.isRunActive(run)) {
          if (session.turns.length > turnsBefore) { this.attachTurnRows(session, mine, reply) }
          reply.chatMs = stats.ms
          reply.chatTtftMs = stats.ttftMs
          reply.chatInput = stats.inputTokens
          reply.chatCached = stats.cachedTokens
          reply.chatOutput = stats.outputTokens
          reply.searches = stats.searches
          reply.searchMs = stats.searchMs
          this.busy = false
          this.scrollDown(true)
        }
      } finally {
        run.replyFinished = true
        this.releaseRunIfIdle(run)
      }
    }
  }

  /** Bind transient rows to the message ids allocated by the session and attach a queued widget card. */
  private attachTurnRows(session: AgentSession, mine: ChatMessage, reply: ChatMessage): void {
    if (session.turns.length === 0) { return }
    let turnId = session.turns[session.turns.length - 1].turnId
    let userMessage: SessionMessage | null = null
    let assistantMessage: SessionMessage | null = null
    for (let message of session.messages) {
      if (message.turnId !== turnId) { continue }
      if (message.body.role === 'user') { userMessage = message }
      if (message.body.role === 'assistant') {
        if (message.body.content.trim().length > 0 || message.body.toolCalls.length > 0) { assistantMessage = message }
      }
    }
    if (userMessage !== null) {
      mine.id = userMessage.messageId
      mine.turnId = turnId
      mine.sessionAttached = true
    }
    if (assistantMessage !== null) {
      reply.id = assistantMessage.messageId
      reply.turnId = turnId
      reply.sessionAttached = true
    }
    if (mine.id >= this.nextId) { this.nextId = mine.id + 1 }
    if (reply.id >= this.nextId) { this.nextId = reply.id + 1 }
    this.attachCard(reply)
  }

  private attachCard(msg: ChatMessage): void {
    if (msg.widgetAttached || msg.widgetId.length === 0 || msg.revisionId.length === 0 ||
        !msg.sessionAttached || this.chatId.length === 0) { return }
    widgets.attach(this.chatId, msg.id, msg.widgetId, msg.revisionId, msg.stateKey)
    msg.widgetAttached = true
  }

  /** Accept one proposal and queue a revision in its widget development session. */
  private handleWidgetProposal(proposal: WidgetProposal, reply: ChatMessage, triggerText: string,
      run: ChatRunContext, gateway: ModelGateway): WidgetProposalOutcome {
    let outcome = new WidgetProposalOutcome()
    if (!this.isRunActive(run) || this.disposed) {
      outcome.result = 'The chat turn is no longer active.'
      return outcome
    }
    if (reply.appState === APP_BUILDING || reply.appState === APP_READY) {
      outcome.result = 'A widget proposal was already accepted.'
      return outcome
    }
    if (proposal.mode === 'refine' && widgets.attachmentForMessage(this.chatId, proposal.targetMessageId) === null) {
      let ids: string[] = []
      for (let a of widgets.attachmentsForSession(this.chatId)) { ids.push(a.messageId.toString()) }
      outcome.result = ids.length > 0
        ? 'The selected app is unavailable. Specify an existing app. Available widget messageIds: ' + ids.join(', ') + '.'
        : 'The selected app is unavailable. Specify an existing app. No existing widgets are available.'
      return outcome
    }
    reply.appDescription = proposal.description
    reply.update = proposal.mode === 'refine'
    reply.appState = APP_BUILDING
    reply.error = ''
    outcome.accepted = true
    outcome.result = 'queued'
    logMark('widget-queued')
    this.queueBuild(reply, proposal, triggerText, reply.searchResults.slice(), run, gateway)
    return outcome
  }

  private queueBuild(msg: ChatMessage, proposal: WidgetProposal, triggerText: string, evidence: string[],
      run: ChatRunContext, gateway: ModelGateway): void {
    run.pendingBuilds++
    this.buildQueue = this.buildQueue.catch((_e: Error): void => {}).then(async (): Promise<void> => {
      let startedAt = 0
      let sawPreview = false
      try {
        if (!this.isRunActive(run) || msg.appState === APP_FAILED) { return }
        startedAt = Date.now()
        logMark('widget-build-start')
        await this.loadResources(run.pageGeneration)
        if (!this.isRunActive(run)) { return }
        logStep('load-resources', startedAt)
        let callbacks = new WidgetBuildCallbacks()
        callbacks.cancellation = run
        callbacks.cancelled = (): boolean => !this.isRunActive(run)
        callbacks.onStatus = (s: string): void => {
          if (this.isRunActive(run) && msg.buildStatus !== s) { msg.buildStatus = s }
        }
        callbacks.onPreview = (vbc2: string): void => {
          if (!this.isRunActive(run) || msg.appState !== APP_BUILDING) { return }
          if (!sawPreview) { sawPreview = true; logMark('widget-preview') }
          msg.previewVbc2 = vbc2
          this.scrollDown(true)
        }
        callbacks.onRevision = (revision: WidgetRevision): void => {
          if (this.isRunActive(run)) {
            msg.widgetId = revision.widgetId
            msg.revisionId = revision.revisionId
            msg.stateKey = revision.stateKey
            this.attachCard(msg)
          }
        }
        let result = await this.widgetService.build(this.chatId, 0, triggerText, proposal,
          this.skillPrompt, evidence, gateway, callbacks)
        if (!this.isRunActive(run)) { return }
        let revision = result.revision
        msg.attempts = revision.attempts as AttemptStat[]
        msg.widgetId = revision.widgetId
        msg.revisionId = revision.revisionId
        msg.stateKey = revision.stateKey
        msg.originalRequest = revision.originalRequest
        if (msg.appState === APP_FAILED) {
          // The reply was stopped or failed while the build was running.
        } else if (result.ok) {
          msg.vbc2 = revision.vbc2
          msg.source = revision.source
          msg.appState = APP_READY
          msg.error = ''
          logMark('widget-ready')
        } else {
          msg.error = result.error.length > 0 ? result.error : revision.error
          msg.appState = APP_FAILED
        }
        this.attachCard(msg)
      } catch (e) {
        if (this.isRunActive(run)) {
          msg.error = (e as Error).message
          msg.appState = APP_FAILED
        }
      } finally {
        try {
          if (startedAt > 0 && this.isRunActive(run)) {
            msg.widgetMs = Date.now() - startedAt
            msg.previewVbc2 = ''
            msg.buildStatus = ''
            this.scrollDown(true)
            this.attachCard(msg)
          }
        } finally {
          run.pendingBuilds--
          this.releaseRunIfIdle(run)
        }
      }
    })
  }

  build() {
    NavDestination() {
      Column() {
        // The same numbers the Generate screen shows for a program, for the
        // whole chat; each reply carries its own underneath when this is on.
        Row() {
          Text(this.title.length > 0 ? this.title : 'New chat')
            .fontSize(13).fontColor(app.inkSoft).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          Text('Stats').fontSize(13).fontColor(app.inkSoft).margin({ right: 8 })
          Toggle({ type: ToggleType.Switch, isOn: this.showStats })
            .onChange((on: boolean) => { this.showStats = on })
        }
        .width('100%')
        .padding({ left: 16, right: 12, top: 4, bottom: 4 })

        List({ space: 10, scroller: this.scroller }) {
          if (this.showStats && this.messages.length > 0) {
            ListItem() {
              StatsPanel({ tally: tallyOf(this.messages), attempts: [], heading: 'Whole chat' })
            }
          }
          // An empty chat offers ready-made first messages; a tap sends one, as if typed.
          if (this.messages.length === 0) {
            ListItem() {
              ChatStarters({ zh: STARTERS_ZH, en: STARTERS_EN, onPick: (prompt: string): void => {
                if (this.busy) { return }
                this.draft = prompt
                this.send()
              } })
            }
          }
          ForEach(this.messages, (m: ChatMessage) => {
            ListItem() {
              MessageBubble({ msg: m, showStats: this.showStats, chatId: this.chatId,
                destinationHidden: this.destinationHidden })
            }
          }, (m: ChatMessage) => m.id.toString())
          // A question with nothing under it (the chat was closed before the answer came): say so, and offer to ask again.
          if (!this.busy && this.messages.length > 0 && this.messages[this.messages.length - 1].role === 'user') {
            ListItem() {
              Row({ space: 12 }) {
                Text('No answer was saved for this message.').fontSize(14).fontColor(app.inkSoft).layoutWeight(1)
                Button('Retry')
                  .attributeModifier(new TonalButton())
                  .onClick(() => { this.retryLast() })
              }
              .width('100%')
              .padding({ left: 14, right: 14, top: 10, bottom: 10 })
              .borderRadius(12)
              .backgroundColor(app.surface)
            }
          }
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .scrollBar(BarState.Off)

        if (this.status.length > 0) {
          Text(this.status).fontSize(12).fontColor(app.inkMuted).width('100%').padding({ left: 16, right: 16, bottom: 4 })
        } else if (this.idleLine().length > 0) {
          // Idle: show which provider/model a reply will use (plus the stub-build
          // note when there is one), since the chat request reads settings.getModel()
          // and the model is picked on the Generate page.
          Text(this.idleLine()).fontSize(12).fontColor(app.inkMuted).width('100%').padding({ left: 16, right: 16, bottom: 4 })
        }

        Row({ space: 8 }) {
          TextInput({ placeholder: 'Message', text: this.draft })
            .onChange((value: string) => {
              this.draft = value
              // The key can arrive while this page is open, and NavDestination.onShow does not fire for that.
              if (this.status.startsWith('No cloud API key') && settings.hasApiKey()) { this.status = '' }
            })
            .onSubmit(() => { this.send() })
            .layoutWeight(1)
            .height(44)
          if (this.canStop) {
            Button({ type: ButtonType.Circle }) {
              SymbolGlyph($r('sys.symbol.square_fill')).fontSize(20).fontColor([app.onPrimary])
            }
            .width(44).height(44)
            .backgroundColor(app.primary)
            .accessibilityText('Stop')
            .onClick(() => { this.stopChat() })
          }
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.arrow_up')).fontSize(20).fontColor([app.onPrimary])
          }
          .width(44).height(44)
          .backgroundColor(app.primary)
          .opacity(!this.busy && this.draft.trim().length > 0 ? 1 : 0.4)
          .enabled(!this.busy && this.draft.trim().length > 0)
          .accessibilityText('Send')
          .onClick(() => { this.send() })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 6, bottom: 10 })
        .backgroundColor(app.surface)
      }
      .width('100%')
      .height('100%')
      .backgroundColor(app.background)
    }
    .title('Chat')
    .menus([{
      value: 'History',
      symbolIcon: new SymbolGlyphModifier($r('sys.symbol.clock')),
      action: () => { this.openHistory() }
    }, settingsMenuItem(this.pathStack)])
    .onShown(() => { this.destinationShown() })
    .onHidden(() => { this.destinationHidden = true })
  }
}
