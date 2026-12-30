import { fileIo as fs } from '@kit.CoreFileKit'
import { AttemptStat } from '../VeraChatStats'
import { ensureDir, readText, writeTextAtomic } from '../FileTextUtil'

export class WidgetAttachment {
  chatSessionId: string = ''
  messageId: number = 0
  widgetId: string = ''
  revisionId: string = ''
  stateKey: string = ''
}

export class WidgetRevision {
  revisionId: string = ''
  widgetId: string = ''
  parentRevisionId: string = ''
  stateKey: string = ''
  description: string = ''
  request: string = ''
  originalRequest: string = ''
  triggerMessageId: number = 0
  status: string = 'building'
  source: string = ''
  vbc2: string = ''
  error: string = ''
  attempts: AttemptStat[] = []
}

export class WidgetRecord {
  widgetId: string = ''
  developmentSessionId: string = ''
  revisions: WidgetRevision[] = []
}

export class WidgetBuildResult {
  ok: boolean = false
  revision: WidgetRevision = new WidgetRevision()
  error: string = ''
}

/** Durable widget lineages, immutable revision blobs, revision status and chat attachments. */
export class WidgetStore {
  private root: string = ''

  init(filesDir: string): void {
    this.root = filesDir + '/vera/widgets'
    ensureDir(this.root)
  }

  newId(): string { return 'w' + Date.now().toString(36) + Math.floor(Math.random() * 0xFFFFFF).toString(36) }

  private dir(widgetId: string): string { return this.root + '/' + widgetId }
  private logPath(widgetId: string): string { return this.dir(widgetId) + '/log' }

  private append(widgetId: string, event: Record<string, Object>): void {
    ensureDir(this.dir(widgetId))
    let file: fs.File | null = null
    try {
      file = fs.openSync(this.logPath(widgetId), fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.APPEND)
      fs.writeSync(file.fd, JSON.stringify(event) + '\n')
      try { fs.fsyncSync(file.fd) } catch (_e) {}
    } finally {
      if (file !== null) { fs.closeSync(file) }
    }
  }

  private events(widgetId: string): Record<string, Object>[] {
    let out: Record<string, Object>[] = []
    let text = readText(this.logPath(widgetId))
    for (let line of text.split('\n')) {
      if (line.length === 0) { continue }
      try { out.push(JSON.parse(line) as Record<string, Object>) } catch (_e) {}
    }
    return out
  }

  createWidget(developmentSessionId: string): WidgetRecord {
    let widget = new WidgetRecord()
    widget.widgetId = this.newId()
    widget.developmentSessionId = developmentSessionId
    let event: Record<string, Object> = {}
    event['kind'] = 'widget-created'
    event['developmentSessionId'] = developmentSessionId
    this.append(widget.widgetId, event)
    return widget
  }

  private sourcePath(widgetId: string, revisionId: string): string {
    return this.dir(widgetId) + '/revisions/' + revisionId + '/source.vera'
  }

  private vbc2Path(widgetId: string, revisionId: string): string {
    return this.dir(widgetId) + '/revisions/' + revisionId + '/program.vbc2'
  }

  addRevision(widgetId: string, parentRevisionId: string, description: string, request: string,
      originalRequest: string, triggerMessageId: number): WidgetRevision {
    let existing = this.getWidget(widgetId)
    let revision = new WidgetRevision()
    revision.widgetId = widgetId
    revision.revisionId = 'r' + ((existing !== null ? existing.revisions.length : 0) + 1).toString()
    revision.parentRevisionId = parentRevisionId
    revision.stateKey = 'widget-' + widgetId + '/' + revision.revisionId
    revision.description = description
    revision.request = request
    revision.originalRequest = originalRequest
    revision.triggerMessageId = triggerMessageId
    let event: Record<string, Object> = {}
    event['kind'] = 'revision'
    event['revision'] = revision
    this.append(widgetId, event)
    return revision
  }

  updateRevision(widgetId: string, revision: WidgetRevision): void {
    ensureDir(this.dir(widgetId) + '/revisions/' + revision.revisionId)
    writeTextAtomic(this.sourcePath(widgetId, revision.revisionId), revision.source)
    writeTextAtomic(this.vbc2Path(widgetId, revision.revisionId), revision.vbc2)
    let event: Record<string, Object> = {}
    event['kind'] = 'revision'
    event['revision'] = revision
    this.append(widgetId, event)
  }

  attach(chatSessionId: string, messageId: number, widgetId: string, revisionId: string, stateKey: string): void {
    let attachment = new WidgetAttachment()
    attachment.chatSessionId = chatSessionId
    attachment.messageId = messageId
    attachment.widgetId = widgetId
    attachment.revisionId = revisionId
    attachment.stateKey = stateKey
    let event: Record<string, Object> = {}
    event['kind'] = 'card-attached'
    event['attachment'] = attachment
    this.append(widgetId, event)
  }

  getWidget(widgetId: string): WidgetRecord | null {
    let events = this.events(widgetId)
    if (events.length === 0) { return null }
    let widget = new WidgetRecord()
    widget.widgetId = widgetId
    for (let event of events) {
      if ((event['kind'] as string) === 'widget-created') {
        widget.developmentSessionId = event['developmentSessionId'] as string
      } else if ((event['kind'] as string) === 'revision') {
        let revision = event['revision'] as WidgetRevision
        revision.source = readText(this.sourcePath(widgetId, revision.revisionId))
        revision.vbc2 = readText(this.vbc2Path(widgetId, revision.revisionId))
        let index = widget.revisions.findIndex((r: WidgetRevision): boolean => r.revisionId === revision.revisionId)
        if (index >= 0) { widget.revisions[index] = revision } else { widget.revisions.push(revision) }
      }
    }
    return widget
  }

  revision(widgetId: string, revisionId: string): WidgetRevision | null {
    let widget = this.getWidget(widgetId)
    if (widget === null) { return null }
    for (let r of widget.revisions) { if (r.revisionId === revisionId) { return r } }
    return null
  }

  widgetIds(): string[] {
    try { return fs.listFileSync(this.root) } catch (_e) { return [] }
  }

  attachments(): WidgetAttachment[] {
    let out: WidgetAttachment[] = []
    for (let id of this.widgetIds()) {
      for (let event of this.events(id)) {
        if ((event['kind'] as string) === 'card-attached') { out.push(event['attachment'] as WidgetAttachment) }
      }
    }
    return out
  }

  attachmentsForSession(chatSessionId: string): WidgetAttachment[] {
    let out: WidgetAttachment[] = []
    for (let a of this.attachments()) { if (a.chatSessionId === chatSessionId) { out.push(a) } }
    return out
  }

  attachmentForMessage(chatSessionId: string, messageId: number): WidgetAttachment | null {
    for (let a of this.attachmentsForSession(chatSessionId)) {
      if (a.messageId === messageId) { return a }
    }
    return null
  }

  /** Explicit chat deletion removes its widget lineages, revision blobs and attachment log. */
  removeForChatSession(chatSessionId: string): void {
    let ids: string[] = []
    for (let a of this.attachmentsForSession(chatSessionId)) {
      if (ids.indexOf(a.widgetId) < 0) { ids.push(a.widgetId) }
    }
    for (let id of ids) {
      let widget = this.getWidget(id)
      if (widget !== null) {
        for (let revision of widget.revisions) {
          let dir = this.dir(id) + '/revisions/' + revision.revisionId
          try { fs.unlinkSync(dir + '/source.vera') } catch (_e) {}
          try { fs.unlinkSync(dir + '/program.vbc2') } catch (_e) {}
          try { fs.rmdirSync(dir) } catch (_e) {}
        }
      }
      try { fs.rmdirSync(this.dir(id) + '/revisions') } catch (_e) {}
      try { fs.unlinkSync(this.logPath(id)) } catch (_e) {}
      try { fs.rmdirSync(this.dir(id)) } catch (_e) {}
    }
  }
}

export const widgets: WidgetStore = new WidgetStore()
