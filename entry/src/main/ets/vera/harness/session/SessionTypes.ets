import { InferenceMessage, ModelInvocation } from '../model/Inference'

/** A stable reference to one session message. */
export class MessageRef {
  sessionId: string = ''
  messageId: number = 0
  constructor(sessionId: string = '', messageId: number = 0) {
    this.sessionId = sessionId
    this.messageId = messageId
  }
}

/** A message record plus the identity/provenance the model never sees. */
export class SessionMessage {
  messageId: number = 0
  turnId: string = ''
  body: InferenceMessage = new InferenceMessage()
  origin: string = 'assistant'
  recordedAt: number = 0
}

export class InvocationRecord {
  turnId: string = ''
  messageId: number = 0
  invocation: ModelInvocation = new ModelInvocation()
}

export class ToolEffectRecord {
  effectId: string = ''
  turnId: string = ''
  callId: string = ''
  name: string = ''
  status: string = 'completed'
  resultMessageId: number = 0
  at: number = 0
}

export class ContextRevision {
  revisionId: number = 0
  parentRevisionId: number = 0
  throughMessageId: number = 0
  items: MessageRef[] = []
  reason: string = ''
  at: number = 0
}

export class HistoryMark {
  targetTurnIds: string[] = []
  targetMessageIds: number[] = []
  status: string = 'outdated'
  reason: string = ''
  byTurnId: string = ''
  at: number = 0
}

export class TurnRecord {
  turnId: string = ''
  inputMessageId: number = 0
  state: string = 'active'
  reason: string = ''
  at: number = 0
}

/** One atomic log commit. */
export class SessionFrame {
  v: number = 1
  sessionId: string = ''
  sessionKind: string = ''
  seq: number = 0
  at: number = 0
  messages: SessionMessage[] = []
  invocations: InvocationRecord[] = []
  effects: ToolEffectRecord[] = []
  revision: ContextRevision | null = null
  mark: HistoryMark | null = null
  turn: TurnRecord | null = null
}

/** Rebuild a frame from its JSON payload. Nested values are plain records with the same fields. */
export function decodeFrame(raw: Object): SessionFrame {
  let o = raw as Record<string, Object>
  if (o['v'] !== 1) { throw new Error('Unsupported session frame version') }
  let out = new SessionFrame()
  out.sessionId = (o['sessionId'] as string) || ''
  out.sessionKind = (o['sessionKind'] as string) || ''
  out.seq = (o['seq'] as number) || 0
  out.at = (o['at'] as number) || 0
  out.messages = Array.isArray(o['messages']) ? o['messages'] as SessionMessage[] : []
  out.invocations = Array.isArray(o['invocations']) ? o['invocations'] as InvocationRecord[] : []
  out.effects = Array.isArray(o['effects']) ? o['effects'] as ToolEffectRecord[] : []
  out.revision = o['revision'] !== undefined ? o['revision'] as ContextRevision : null
  out.mark = o['mark'] !== undefined ? o['mark'] as HistoryMark : null
  out.turn = o['turn'] !== undefined ? o['turn'] as TurnRecord : null
  return out
}
