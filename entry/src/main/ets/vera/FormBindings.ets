import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { taskpool, util } from '@kit.ArkTS'
import { formInfo, formProvider } from '@kit.FormKit'
import { BusinessError } from '@kit.BasicServicesKit'
import {
  FormRegistryToken, FormRegistryReadRequest, FormRegistryReadReply, formRegistryRoot,
  runFormRegistryRead, parseFormRegistry, parseFormSizes, validFormId, validFormProject, registryRecord,
  sameFormRegistryToken, validFormDimension
} from './FormBindingIo'

interface FormRegistryView {
  formsStatToken: FormRegistryToken | null
  formSizesStatToken: FormRegistryToken | null
  forms: Record<string, string>
  sizes: Record<string, number>
  running: string[]
  owned: string[]
  tail: Promise<void>
}

const views: Map<string, FormRegistryView> = new Map<string, FormRegistryView>()

@Concurrent
function formRegistryReadTask(root: string, request: FormRegistryReadRequest): FormRegistryReadReply {
  return runFormRegistryRead(root, request)
}

function viewFor(root: string): FormRegistryView {
  let known: FormRegistryView | undefined = views.get(root)
  if (known !== undefined) { return known }
  let created: FormRegistryView = {
    formsStatToken: null, formSizesStatToken: null, forms: {}, sizes: {}, running: [], owned: [], tail: Promise.resolve()
  }
  views.set(root, created)
  return created
}

function validRegistryToken(token: FormRegistryToken): boolean {
  return registryRecord(token) && Object.keys(token).length === 4 && typeof token.missing === 'boolean' &&
    Number.isFinite(token.mtime) && typeof token.mtimeNs === 'string' &&
    Number.isSafeInteger(token.size) && token.size >= 0 && token.size <= 1048576 &&
    (!token.missing || (token.mtime === 0 && token.mtimeNs === '' && token.size === 0))
}

function copyValidatedFormRegistry(value: Record<string, string>): Record<string, string> {
  let result: Record<string, string> = {}
  for (let id of Object.keys(value)) {
    let projectId: string = value[id]
    if (!validFormId(id) || !validFormProject(projectId)) { throw new Error('Invalid form bindings') }
    result[id] = projectId
  }
  return result
}

function copyValidatedFormSizes(value: Record<string, number>): Record<string, number> {
  let result: Record<string, number> = {}
  for (let id of Object.keys(value)) {
    let dimension: number = value[id]
    if (!validFormId(id) || !validFormDimension(dimension)) { throw new Error('Invalid form dimensions') }
    result[id] = dimension
  }
  return result
}

let registryChanged: (() => void) | null = null
let formRemoved: ((formId: string) => void) | null = null

export function setFormRegistryChanged(listener: () => void): void { registryChanged = listener }
export function setFormRemoved(listener: (formId: string) => void): void { formRemoved = listener }
export function notifyFormRemoved(formId: string): void { if (formRemoved !== null) { formRemoved(formId) } }

export async function refreshFormBindings(context: common.Context,
  appliedOperation: 'BIND' | 'UNBIND' | 'SET_DIMENSION' | '' = ''): Promise<void> {
  let root: string = formRegistryRoot(context.filesDir)
  let view: FormRegistryView = viewFor(root)
  let pending: Promise<void> = view.tail.then(async (): Promise<void> => {
    let request: FormRegistryReadRequest = {
      requestId: util.generateRandomUUID(),
      formsStatToken: appliedOperation === 'BIND' || appliedOperation === 'UNBIND' ? null : view.formsStatToken,
      formSizesStatToken: appliedOperation !== '' ? null : view.formSizesStatToken
    }
    let task: taskpool.Task = new taskpool.Task(formRegistryReadTask, root, request)
    task.setTransferList([])
    let reply: FormRegistryReadReply = await taskpool.execute(task, taskpool.Priority.MEDIUM) as FormRegistryReadReply
    if (!registryRecord(reply) || Object.keys(reply).length !== 5 || reply.requestId !== request.requestId ||
        !validRegistryToken(reply.formsStatToken) || !validRegistryToken(reply.formSizesStatToken) ||
        (reply.forms !== null && !registryRecord(reply.forms)) ||
        (reply.sizes !== null && !registryRecord(reply.sizes)) ||
        (reply.forms === null && !sameFormRegistryToken(request.formsStatToken, reply.formsStatToken)) ||
        (reply.sizes === null && !sameFormRegistryToken(request.formSizesStatToken, reply.formSizesStatToken))) {
      throw new Error('Invalid form registry read reply')
    }
    let nextForms: Record<string, string> = reply.forms === null ? view.forms :
      copyValidatedFormRegistry(reply.forms)
    let nextSizes: Record<string, number> = reply.sizes === null ? view.sizes :
      copyValidatedFormSizes(reply.sizes)
    let infos: formInfo.RunningFormInfo[] = await formProvider.getPublishedRunningFormInfos()
    let owned = infos.filter((info: formInfo.RunningFormInfo): boolean =>
      info.bundleName === context.applicationInfo.name && info.moduleName === 'entry' &&
      info.abilityName === 'VeraFormAbility' &&
      (info.formName === 'live' || info.formName === 'widget') && validFormId(info.formId))
    let running: string[] = owned.filter((info: formInfo.RunningFormInfo): boolean => info.formName === 'live')
      .map((info: formInfo.RunningFormInfo): string => info.formId)
    view.formsStatToken = reply.formsStatToken
    view.formSizesStatToken = reply.formSizesStatToken
    view.forms = nextForms
    view.sizes = nextSizes
    view.running = running
    view.owned = owned.map((info: formInfo.RunningFormInfo): string => info.formId)
    if (registryChanged !== null) { registryChanged() }
  })
  view.tail = pending.then((): void => {}, (): void => {})
  await pending
}

export async function formsFor(context: common.Context, projectId: string): Promise<string[]> {
  if (!validFormProject(projectId)) { throw new Error('Invalid form project') }
  await refreshFormBindings(context)
  let view: FormRegistryView = viewFor(formRegistryRoot(context.filesDir))
  return view.running.filter((id: string): boolean => view.forms[id] === projectId)
}

export async function boundProject(context: common.Context, formId: string): Promise<string> {
  if (!validFormId(formId)) { throw new Error('Invalid form ID') }
  await refreshFormBindings(context)
  let view: FormRegistryView = viewFor(formRegistryRoot(context.filesDir))
  return view.running.indexOf(formId) >= 0 ? view.forms[formId] || '' : ''
}

export async function formDimension(context: common.Context, formId: string): Promise<number> {
  if (!validFormId(formId)) { throw new Error('Invalid form ID') }
  await refreshFormBindings(context)
  let view: FormRegistryView = viewFor(formRegistryRoot(context.filesDir))
  if (view.running.indexOf(formId) < 0 || !view.forms[formId]) { throw new Error('Form is not currently bound') }
  return view.sizes[formId] || 2
}

/** Refresh the UI view and reload in the form extension: they run in different processes. */
export class FormBindings {
  private filesDir: string = ''
  private formProcess: boolean = false
  private consumedOffer: string = ''

  init(filesDir: string): void {
    formRegistryRoot(filesDir)
    this.filesDir = filesDir
  }

  initForm(context: common.Context): void {
    this.init(context.filesDir)
    this.formProcess = true
  }

  private root(): string { return formRegistryRoot(this.filesDir) }

  private read(): Record<string, string> {
    if (!this.formProcess) {
      let view: FormRegistryView = viewFor(this.root())
      let kept: Record<string, string> = {}
      for (let id of view.running) { if (view.forms[id]) { kept[id] = view.forms[id] } }
      return kept
    }
    try { return parseFormRegistry(fs.readTextSync(this.root() + '/forms.json')) }
    catch (error) {
      if ((error as BusinessError).code !== 13900002) { throw error as Error }
      let empty: Record<string, string> = {}
      return empty
    }
  }

  runningIds(): string[] { return viewFor(this.root()).owned.slice() }

  liveIds(): string[] { return viewFor(this.root()).running.slice() }

  projectFor(formId: string): string { return this.read()[formId] || '' }

  /** How many cards show each project, read once: for a list of projects. */
  countsByProject(): Record<string, number> {
    let entries: Record<string, string> = this.read()
    let counts: Record<string, number> = {}
    for (let id of Object.keys(entries)) { counts[entries[id]] = (counts[entries[id]] || 0) + 1 }
    return counts
  }

  formsFor(projectId: string): string[] {
    let entries: Record<string, string> = this.read()
    return Object.keys(entries).filter((id: string): boolean => entries[id] === projectId)
  }

  /** The size a card was added at or resized to, as the system numbers it (2 is 2x2, 3 is 2x4, 4 is 4x4); 2 when it never said. */
  dimensionFor(formId: string): number {
    if (!this.formProcess) { return viewFor(this.root()).sizes[formId] || 2 }
    try { return parseFormSizes(fs.readTextSync(this.root() + '/form-sizes.json'))[formId] || 2 }
    catch (error) {
      if ((error as BusinessError).code !== 13900002) { throw error as Error }
      return 2
    }
  }

  /**
   * Add widget, where the system widget manager adds the card: the manager does not pass our parameters on, so the
   * project waits here for the next live card added within OFFER_MS.
   */
  async offer(projectId: string, at: number = Date.now()): Promise<void> {
    if (this.formProcess || !validFormProject(projectId) || !Number.isSafeInteger(at) || at < 0) {
      throw new Error('Invalid Main form offer')
    }
    let offer: Record<string, Object> = {}
    offer['projectId'] = projectId
    offer['at'] = at
    let root: string = this.root()
    try { await fs.mkdir(root, true) }
    catch (error) {
      if ((error as BusinessError).code !== 13900015) { throw error as Error }
    }
    let path: string = root + '/form-offer.json'
    let temp: string = path + '.' + util.generateRandomUUID() + '.tmp'
    try {
      let file: fs.File = await fs.open(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
      try {
        let text: string = JSON.stringify(offer)
        if (await fs.write(file.fd, text) !== new util.TextEncoder().encodeInto(text).byteLength) {
          throw new Error('Incomplete form offer write')
        }
      } finally { await fs.close(file) }
      await fs.rename(temp, path)
    } catch (error) {
      throw error as Error
    } finally { try { await fs.unlink(temp) } catch (_error) {} }
  }

  /** The project offered for a card added now, once: a later card is not bound to it. */
  takeOffer(now: number = Date.now()): string {
    if (!this.formProcess) { throw new Error('Only the Form may take a form offer') }
    let text: string
    try { text = fs.readTextSync(this.root() + '/form-offer.json') }
    catch (error) {
      if ((error as BusinessError).code !== 13900002) { throw error as Error }
      return ''
    }
    if (text === this.consumedOffer) { return '' }
    try {
      if (fs.readTextSync(this.root() + '/form-offer-consumed.json') === text) { return '' }
    } catch (error) {
      if ((error as BusinessError).code !== 13900002) { throw error as Error }
    }
    let offer: Record<string, Object> = JSON.parse(text) as Record<string, Object>
    if (!registryRecord(offer)) { throw new Error('Invalid form offer') }
    let at: Object = offer['at']
    let projectId: Object = offer['projectId']
    if (typeof at !== 'number' || !Number.isSafeInteger(at) || at < 0 ||
        typeof projectId !== 'string' || !validFormProject(projectId) ||
        now - at < 0 || now - at > OFFER_MS) { return '' }
    writeAuxiliaryFile(this.root() + '/form-offer-consumed.json', text)
    this.consumedOffer = text
    return projectId
  }
}

/** How long Add widget waits for the card to be placed in the system widget manager. */
export const OFFER_MS: number = 5 * 60 * 1000
export const formBindings: FormBindings = new FormBindings()

/** A sibling written whole, then renamed over the file: a reader in the other process sees the old file or the new one. */
function writeAuxiliaryFile(path: string, text: string): void {
  let temp: string = path + '.' + util.generateRandomUUID() + '.tmp'
  try {
    let file: fs.File = fs.openSync(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
    try {
      if (fs.writeSync(file.fd, text) !== new util.TextEncoder().encodeInto(text).byteLength) {
        throw new Error('Incomplete form auxiliary write')
      }
      fs.fsyncSync(file.fd)
    } finally { fs.closeSync(file) }
    fs.renameSync(temp, path)
    let directory: fs.File = fs.openSync(path.substring(0, path.lastIndexOf('/')),
      fs.OpenMode.READ_ONLY | fs.OpenMode.DIR | fs.OpenMode.NOFOLLOW)
    try { fs.fsyncSync(directory.fd) } finally { fs.closeSync(directory) }
  } catch (error) {
    throw error as Error
  } finally { try { fs.unlinkSync(temp) } catch (_error) {} }
}

/**
 * When each project's widgetRefresh last ran, in Unix ms. The system updates every card on its own schedule; a project shown
 * on two cards is still brought up to date once per period, not once per card.
 */
export class RefreshLedger {
  private path: string = ''

  init(filesDir: string): void { this.path = formRegistryRoot(filesDir) + '/widget-refresh.json' }

  private read(): Record<string, number> {
    if (this.path.length === 0) { throw new Error('Widget refresh ledger is not initialised') }
    try { return JSON.parse(fs.readTextSync(this.path)) as Record<string, number> }
    catch (_error) {
      let empty: Record<string, number> = {}
      return empty
    }
  }

  lastRun(projectId: string): number {
    let at: number = this.read()[projectId]
    return typeof at === 'number' ? at : 0
  }

  markRun(projectId: string, at: number): void {
    let entries: Record<string, number> = this.read()
    entries[projectId] = at
    writeAuxiliaryFile(this.path, JSON.stringify(entries))
  }
}

export const refreshLedger: RefreshLedger = new RefreshLedger()
