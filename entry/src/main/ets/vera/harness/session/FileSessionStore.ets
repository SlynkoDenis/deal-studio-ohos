import { fileIo as fs } from '@kit.CoreFileKit'
import { AgentSession, SessionJournal } from './AgentSession'
import { decodeFrame, SessionFrame } from './SessionTypes'
import { ensureDir, readText, writeTextAtomic } from '../../FileTextUtil'

function crc32(text: string): number {
  let crc = 0xFFFFFFFF
  for (let i = 0; i < text.length; i++) {
    let code = text.charCodeAt(i)
    crc = crc ^ (code & 0xFF)
    for (let b = 0; b < 8; b++) {
      crc = (crc >>> 1) ^ (0xEDB88320 & -(crc & 1))
    }
    if (code > 0xFF) {
      crc = crc ^ ((code >>> 8) & 0xFF)
      for (let b = 0; b < 8; b++) {
        crc = (crc >>> 1) ^ (0xEDB88320 & -(crc & 1))
      }
    }
  }
  return (crc ^ 0xFFFFFFFF) >>> 0
}

class FileSessionJournal implements SessionJournal {
  private readonly path: string

  constructor(path: string) { this.path = path }

  append(_sessionId: string, frame: SessionFrame): void {
    let payload = JSON.stringify(frame)
    let line = crc32(payload).toString(16) + '\t' + payload + '\n'
    let file: fs.File | null = null
    try {
      file = fs.openSync(this.path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.APPEND)
      fs.writeSync(file.fd, line)
      try { fs.fsyncSync(file.fd) } catch (_e) {}
    } finally {
      if (file !== null) { fs.closeSync(file) }
    }
  }
}

/** One append-only log per session. Replays complete/valid checksummed frames. */
export class FileSessionStore {
  private root: string = ''

  init(filesDir: string): void {
    this.root = filesDir + '/vera/sessions'
    ensureDir(this.root)
  }

  private path(id: string): string { return this.root + '/' + id + '.log' }

  newId(): string {
    return Date.now().toString(36) + Math.floor(Math.random() * 0xFFFFFF).toString(36)
  }

  create(kind: string = 'agent'): AgentSession {
    if (this.root.length === 0) { throw new Error('Session store is not initialized') }
    let id = this.newId()
    let session = new AgentSession(id, kind, Date.now(), new FileSessionJournal(this.path(id)))
    session.start()
    return session
  }

  load(id: string): AgentSession | null {
    if (this.root.length === 0 || id.length === 0) { return null }
    let text = readText(this.path(id))
    if (text.length === 0) { return null }
    let lines = text.split('\n')
    let frames: SessionFrame[] = []
    let validLines: string[] = []
    let torn = false
    for (let i = 0; i < lines.length; i++) {
      let line = lines[i]
      if (line.length === 0) { continue }
      let tab = line.indexOf('\t')
      if (tab < 0) { torn = true; break }
      let expected = line.substring(0, tab)
      let payload = line.substring(tab + 1)
      if (crc32(payload).toString(16) !== expected) { torn = true; break }
      try {
        frames.push(decodeFrame(JSON.parse(payload) as Object))
        validLines.push(line)
      } catch (_e) {
        torn = true
        break
      }
    }
    if (torn && validLines.length > 0) { writeTextAtomic(this.path(id), validLines.join('\n') + '\n') }
    if (frames.length === 0) { return null }
    let kind = frames[0].sessionKind.length > 0 ? frames[0].sessionKind : 'agent'
    let session = new AgentSession(id, kind, frames[0].at, new FileSessionJournal(this.path(id)))
    for (let frame of frames) { session.applyFrame(frame) }
    if (session.activeTurnId().length > 0) { session.recoverInterruptedTurn() }
    return session
  }

  ids(): string[] {
    let out: string[] = []
    if (this.root.length === 0) { return out }
    try {
      let files = fs.listFileSync(this.root)
      for (let file of files) {
        if (file.endsWith('.log')) { out.push(file.substring(0, file.length - 4)) }
      }
    } catch (_e) {}
    return out
  }

  list(kind: string = ''): AgentSession[] {
    let out: AgentSession[] = []
    for (let id of this.ids()) {
      let session = this.load(id)
      if (session !== null && (kind.length === 0 || session.kind === kind)) { out.push(session) }
    }
    out.sort((a: AgentSession, b: AgentSession): number => b.frameSeq - a.frameSeq)
    return out
  }
}

export const sessions: FileSessionStore = new FileSessionStore()
