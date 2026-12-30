import { InferenceMessage, InferenceToolCall, ModelInvocation } from '../model/Inference'
import {
  ContextRevision, InvocationRecord, MessageRef, SessionFrame, SessionMessage, HistoryMark, ToolEffectRecord, TurnRecord
} from './SessionTypes'

/** A store that durably commits one frame. In-memory tests use the no-op journal. */
export interface SessionJournal {
  append(sessionId: string, frame: SessionFrame): void
}

export class MemorySessionJournal implements SessionJournal {
  frames: SessionFrame[] = []
  append(_sessionId: string, frame: SessionFrame): void { this.frames.push(frame) }
}

/** The generic durable conversation/agent state. It knows nothing about widgets or compilation. */
export class AgentSession {
  readonly id: string
  readonly kind: string
  readonly createdAt: number
  private readonly journal: SessionJournal
  messages: SessionMessage[] = []
  revisions: ContextRevision[] = []
  marks: HistoryMark[] = []
  invocations: InvocationRecord[] = []
  effects: ToolEffectRecord[] = []
  turns: TurnRecord[] = []
  frameSeq: number = 0
  private nextMessageId: number = 1
  private activeTurnIdValue: string = ''

  constructor(id: string, kind: string = 'agent', createdAt: number = Date.now(),
      journal: SessionJournal = new MemorySessionJournal()) {
    this.id = id
    this.kind = kind
    this.createdAt = createdAt
    this.journal = journal
  }

  private commit(frame: SessionFrame): void {
    frame.sessionId = this.id
    frame.seq = this.frameSeq + 1
    frame.at = Date.now()
    this.journal.append(this.id, frame)
    this.applyFrame(frame)
  }

  /** Replay one already-committed frame. */
  applyFrame(frame: SessionFrame): void {
    if (frame.seq > this.frameSeq) { this.frameSeq = frame.seq }
    for (let message of frame.messages) {
      this.messages.push(message)
      if (message.messageId >= this.nextMessageId) { this.nextMessageId = message.messageId + 1 }
    }
    for (let invocation of frame.invocations) { this.invocations.push(invocation) }
    for (let effect of frame.effects) {
      let index = this.effects.findIndex((item: ToolEffectRecord): boolean => item.effectId === effect.effectId)
      if (index >= 0) { this.effects[index] = effect } else { this.effects.push(effect) }
    }
    if (frame.revision !== null) { this.revisions.push(frame.revision) }
    if (frame.mark !== null) { this.marks.push(frame.mark) }
    if (frame.turn !== null) {
      let turn = frame.turn
      if (turn.state === 'active') {
        this.activeTurnIdValue = turn.turnId
      } else if (this.activeTurnIdValue === turn.turnId) {
        this.activeTurnIdValue = ''
      }
      this.turns = this.turns.filter((item: TurnRecord): boolean => item.turnId !== turn.turnId)
      this.turns.push(turn)
    }
  }

  start(): void {
    if (this.frameSeq > 0) { return }
    let frame = new SessionFrame()
    frame.sessionKind = this.kind
    this.commit(frame)
  }

  activeTurnId(): string { return this.activeTurnIdValue }

  private allocateMessageId(): number {
    let id = this.nextMessageId
    this.nextMessageId++
    return id
  }

  private newMessage(turnId: string, body: InferenceMessage, origin: string): SessionMessage {
    let message = new SessionMessage()
    message.messageId = this.allocateMessageId()
    message.turnId = turnId
    message.body = body
    message.origin = origin
    message.recordedAt = Date.now()
    return message
  }

  /** Begin a turn with the caller's one input message. Returns the new turn id. */
  beginTurn(input: InferenceMessage, origin: string = 'user'): string {
    if (this.activeTurnIdValue.length > 0) { throw new Error('Session already has an active turn') }
    if (this.frameSeq === 0) { this.start() }
    let turnId = 't' + (this.turns.length + 1).toString()
    let inputMessage = this.newMessage(turnId, input, origin)
    let turn = new TurnRecord()
    turn.turnId = turnId
    turn.inputMessageId = inputMessage.messageId
    turn.state = 'active'
    let frame = new SessionFrame()
    frame.messages = [inputMessage]
    frame.turn = turn
    this.commit(frame)
    return turnId
  }

  /** Append one model-visible context message inside a turn (provider/loop notes). */
  appendContextMessage(turnId: string, body: InferenceMessage, origin: string): SessionMessage {
    let message = this.newMessage(turnId, body, origin)
    let frame = new SessionFrame()
    frame.messages = [message]
    this.commit(frame)
    return message
  }

  /** Append standalone session context (for example the initial system prompt). */
  appendContext(body: InferenceMessage, origin: string): SessionMessage {
    if (this.frameSeq === 0) { this.start() }
    let message = this.newMessage('', body, origin)
    let frame = new SessionFrame()
    frame.messages = [message]
    this.commit(frame)
    return message
  }

  /** Record side-effect intents before any tool runs. */
  recordToolIntents(turnId: string, calls: InferenceToolCall[]): ToolEffectRecord[] {
    let out: ToolEffectRecord[] = []
    let frame = new SessionFrame()
    let base = this.effects.length
    for (let i = 0; i < calls.length; i++) {
      let effect = new ToolEffectRecord()
      effect.effectId = turnId + '-e' + (base + i + 1).toString()
      effect.turnId = turnId
      effect.callId = calls[i].id
      effect.name = calls[i].name
      effect.status = 'intent'
      effect.at = Date.now()
      out.push(effect)
      frame.effects.push(effect)
    }
    this.commit(frame)
    return out
  }

  /** Commit an assistant tool-call message and all its results/effects as one transaction. */
  commitToolRound(turnId: string, assistant: InferenceMessage, invocation: ModelInvocation,
      results: InferenceMessage[], callIds: string[], intents: ToolEffectRecord[]): SessionMessage[] {
    let assistantMessage = this.newMessage(turnId, assistant, 'assistant')
    let invocationRecord = new InvocationRecord()
    invocationRecord.turnId = turnId
    invocationRecord.messageId = assistantMessage.messageId
    invocationRecord.invocation = invocation
    let messages: SessionMessage[] = [assistantMessage]
    let effects: ToolEffectRecord[] = []
    for (let i = 0; i < results.length; i++) {
      let result = this.newMessage(turnId, results[i], 'tool')
      let effect = new ToolEffectRecord()
      effect.effectId = i < intents.length ? intents[i].effectId : turnId + '-e' + (this.effects.length + i + 1).toString()
      effect.turnId = turnId
      effect.callId = i < callIds.length ? callIds[i] : ''
      effect.name = i < intents.length ? intents[i].name : ''
      effect.status = 'completed'
      effect.resultMessageId = result.messageId
      effect.at = Date.now()
      effects.push(effect)
      messages.push(result)
    }
    let frame = new SessionFrame()
    frame.messages = messages
    frame.invocations = [invocationRecord]
    frame.effects = effects
    this.commit(frame)
    return messages
  }

  /** Commit the final assistant answer (if any), its invocation and the terminal turn state. */
  finishTurn(turnId: string, assistant: InferenceMessage | null, invocation: ModelInvocation | null,
      state: string, reason: string): void {
    let frame = new SessionFrame()
    if (assistant !== null) {
      let assistantMessage = this.newMessage(turnId, assistant, 'assistant')
      if (invocation !== null) {
        let record = new InvocationRecord()
        record.turnId = turnId
        record.messageId = assistantMessage.messageId
        record.invocation = invocation
        frame.invocations = [record]
      }
      frame.messages = [assistantMessage]
    }
    let turn = new TurnRecord()
    turn.turnId = turnId
    turn.state = state
    turn.reason = reason
    frame.turn = turn
    this.commit(frame)
  }

  /** Append a context revision. Items are references to this or another session's messages. */
  appendContextRevision(items: MessageRef[], reason: string): ContextRevision {
    if (this.activeTurnIdValue.length > 0) { throw new Error('Cannot revise context during an active turn') }
    let revision = new ContextRevision()
    revision.revisionId = this.revisions.length + 1
    revision.parentRevisionId = this.revisions.length > 0 ? this.revisions[this.revisions.length - 1].revisionId : 0
    revision.throughMessageId = this.messages.length > 0 ? this.messages[this.messages.length - 1].messageId : 0
    revision.items = items
    revision.reason = reason
    revision.at = Date.now()
    let frame = new SessionFrame()
    frame.revision = revision
    this.commit(frame)
    return revision
  }

  /** Mark messages/turns outdated or superseded. The log is never changed; this appends a mark. */
  markHistory(targetTurnIds: string[], targetMessageIds: number[], status: string,
      reason: string, byTurnId: string = ''): HistoryMark {
    let mark = new HistoryMark()
    mark.targetTurnIds = targetTurnIds
    mark.targetMessageIds = targetMessageIds
    mark.status = status
    mark.reason = reason
    mark.byTurnId = byTurnId
    mark.at = Date.now()
    let frame = new SessionFrame()
    frame.mark = mark
    this.commit(frame)
    return mark
  }

  inactiveTurnIds(): string[] {
    let out: string[] = []
    for (let mark of this.marks) {
      for (let id of mark.targetTurnIds) { if (out.indexOf(id) < 0) { out.push(id) } }
    }
    return out
  }

  inactiveMessageIds(): number[] {
    let out: number[] = []
    for (let mark of this.marks) {
      for (let id of mark.targetMessageIds) { if (out.indexOf(id) < 0) { out.push(id) } }
    }
    return out
  }

  messageById(messageId: number): SessionMessage | null {
    for (let message of this.messages) { if (message.messageId === messageId) { return message } }
    return null
  }

  /** All messages in display order, including outdated ones. */
  allMessages(): SessionMessage[] { return this.messages.slice() }

  /** The effective inputs for the next model call. Explicit revision items may resolve across sessions. */
  messagesForModel(resolveExternal?: (ref: MessageRef) => InferenceMessage | null): InferenceMessage[] {
    let out: InferenceMessage[] = []
    let revision: ContextRevision | null = this.revisions.length > 0 ? this.revisions[this.revisions.length - 1] : null
    if (revision !== null) {
      for (let item of revision.items) {
        let resolved: InferenceMessage | null = null
        if (item.sessionId === this.id || item.sessionId.length === 0) {
          let local = this.messageById(item.messageId)
          resolved = local !== null ? local.body : null
        } else if (resolveExternal !== undefined) {
          resolved = resolveExternal(item)
        }
        if (resolved !== null) { out.push(resolved) }
      }
    }
    let inactiveTurns = this.inactiveTurnIds()
    let inactiveMessages = this.inactiveMessageIds()
    for (let message of this.messages) {
      if (revision !== null && message.messageId <= revision.throughMessageId) { continue }
      if (inactiveMessages.indexOf(message.messageId) >= 0 || inactiveTurns.indexOf(message.turnId) >= 0) { continue }
      out.push(message.body)
    }
    return out
  }

  /** Convert the current active turn to interrupted after loading a log that was stopped mid-run. */
  recoverInterruptedTurn(): void {
    if (this.activeTurnIdValue.length === 0) { return }
    this.finishTurn(this.activeTurnIdValue, null, null, 'interrupted', 'process ended during the turn')
  }

  lastAssistantText(): string {
    for (let i = this.messages.length - 1; i >= 0; i--) {
      let message = this.messages[i]
      if (message.body.role === 'assistant' && message.body.content.length > 0) { return message.body.content }
    }
    return ''
  }
}
