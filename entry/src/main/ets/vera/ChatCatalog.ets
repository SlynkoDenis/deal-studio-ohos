import { fileIo as fs } from '@kit.CoreFileKit'
import { sessions } from './harness/session/FileSessionStore'
import { AgentSession } from './harness/session/AgentSession'
import { widgets } from './widgets/WidgetStore'
import { costOf } from './VeraChatStats'
import { readText, writeTextAtomic } from './FileTextUtil'

export class ChatSummary {
  id: string = ''
  title: string = ''
  updatedAt: number = 0
  messages: number = 0
  costUsd: number = 0
  widgets: number = 0
  pinned: boolean = false
}

/** Derived session list and the one small separate pin index. */
export class ChatCatalog {
  private base: string = ''
  private pinPath: string = ''
  private pins: string[] = []

  init(filesDir: string): void {
    this.base = filesDir + '/vera'
    this.pinPath = this.base + '/session-pins.json'
    sessions.init(filesDir)
    widgets.init(filesDir)
    this.readPins()
  }

  private readPins(): void {
    this.pins = []
    let text = readText(this.pinPath)
    if (text.length === 0) { return }
    try {
      let raw = JSON.parse(text) as Object[]
      for (let item of raw) { if (typeof item === 'string') { this.pins.push(item as string) } }
    } catch (_e) {}
  }

  isPinned(id: string): boolean { return this.pins.indexOf(id) >= 0 }

  setPinned(id: string, pinned: boolean): void {
    if (this.isPinned(id) === pinned) { return }
    this.pins = pinned ? [...this.pins, id] : this.pins.filter((p: string): boolean => p !== id)
    try {
      if (this.base.length > 0) { writeTextAtomic(this.pinPath, JSON.stringify(this.pins)) }
    } catch (_e) {}
  }

  private summary(session: AgentSession): ChatSummary {
    let out = new ChatSummary()
    out.id = session.id
    out.updatedAt = session.createdAt
    let title = ''
    for (let message of session.messages) {
      let role = message.body.role
      if (role !== 'user' && role !== 'assistant') { continue }
      if (message.turnId.length === 0 || message.origin === 'agent_context' || message.origin === 'loop_policy') { continue }
      if (message.body.content.trim().length === 0) { continue }
      out.messages++
      if (title.length === 0 && role === 'user') {
        title = message.body.content.trim()
        out.title = title.length > 48 ? title.substring(0, 48) + '...' : title
      }
      if (message.recordedAt > out.updatedAt) { out.updatedAt = message.recordedAt }
    }
    for (let record of session.invocations) {
      let usage = record.invocation.usage
      out.costUsd += costOf(usage.inputTokens < 0 ? 0 : usage.inputTokens,
        usage.cachedTokens < 0 ? 0 : usage.cachedTokens, usage.outputTokens < 0 ? 0 : usage.outputTokens)
    }
    for (let attachment of widgets.attachmentsForSession(session.id)) { out.widgets++ }
    out.pinned = this.isPinned(session.id)
    return out
  }

  list(): ChatSummary[] {
    let out: ChatSummary[] = []
    for (let session of sessions.list('chat')) { out.push(this.summary(session)) }
    out.sort((a: ChatSummary, b: ChatSummary): number => b.updatedAt - a.updatedAt)
    return out
  }

  remove(id: string): void {
    widgets.removeForChatSession(id)
    try { fs.unlinkSync(this.base + '/sessions/' + id + '.log') } catch (_e) {}
    this.setPinned(id, false)
  }
}

export const chatCatalog: ChatCatalog = new ChatCatalog()
