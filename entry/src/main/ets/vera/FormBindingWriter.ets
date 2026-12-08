import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { notifyFormRemoved } from './FormBindings'
import {
  formRegistryRoot, formRegistryStat, readFormRegistryText,
  parseFormRegistry, parseFormSizes, validFormId, validFormProject, validFormDimension
} from './FormBindingIo'

export function writeFormRegistry(path: string, text: string): void {
  let temp: string = path + '.' + util.generateRandomUUID() + '.tmp'
  try {
    let file: fs.File = fs.openSync(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
    try {
      let bytes: number = new util.TextEncoder().encodeInto(text).byteLength
      if (fs.writeSync(file.fd, text) !== bytes) { throw new Error('Incomplete form registry write') }
      fs.fsyncSync(file.fd)
    } finally { fs.closeSync(file) }
    fs.renameSync(temp, path)
    let directory: fs.File = fs.openSync(path.substring(0, path.lastIndexOf('/')),
      fs.OpenMode.READ_ONLY | fs.OpenMode.DIR | fs.OpenMode.NOFOLLOW)
    try { fs.fsyncSync(directory.fd) } finally { fs.closeSync(directory) }
    if (readFormRegistryText(path, formRegistryStat(path)) !== text) {
      throw new Error('Form registry persistence readback failed')
    }
  } catch (error) {
    throw error as Error
  } finally {
    try { fs.unlinkSync(temp) } catch (_error) {}
  }
}

export function readFormBindings(filesDir: string): Record<string, string> {
  let path: string = formRegistryRoot(filesDir) + '/forms.json'
  return parseFormRegistry(readFormRegistryText(path, formRegistryStat(path)))
}

export function readFormDimensions(filesDir: string): Record<string, number> {
  let path: string = formRegistryRoot(filesDir) + '/form-sizes.json'
  return parseFormSizes(readFormRegistryText(path, formRegistryStat(path)))
}

function writerRoot(context: common.Context, formId: string): string {
  if (!validFormId(formId)) { throw new Error('Invalid form ID') }
  let root: string = formRegistryRoot(context.filesDir)
  try { fs.mkdirSync(root, true) }
  catch (error) {
    if ((error as BusinessError).code !== 13900015) { throw error as Error }
    try {
      if (!fs.lstatSync(root).isDirectory()) { throw error as Error }
    } catch (statError) { throw statError as Error }
  }
  return root
}

export function bindForm(context: common.Context, formId: string, projectId: string,
  dimension?: number): void {
  if (!validFormProject(projectId)) { throw new Error('Invalid form project') }
  if (dimension !== undefined && !validFormDimension(dimension)) { throw new Error('Invalid form dimension') }
  let root: string = writerRoot(context, formId)
  let entries: Record<string, string> = readFormBindings(context.filesDir)
  let sizes: Record<string, number> = readFormDimensions(context.filesDir)
  if (entries[formId] !== projectId) {
    entries[formId] = projectId
    writeFormRegistry(root + '/forms.json', JSON.stringify(entries))
  }
  if (dimension !== undefined && sizes[formId] !== dimension) {
    sizes[formId] = dimension
    writeFormRegistry(root + '/form-sizes.json', JSON.stringify(sizes))
  }
}

export function unbindForm(context: common.Context, formId: string): void {
  let root: string = writerRoot(context, formId)
  notifyFormRemoved(formId)
  let entries: Record<string, string> = readFormBindings(context.filesDir)
  let sizes: Record<string, number> = readFormDimensions(context.filesDir)
  if (Object.keys(sizes).indexOf(formId) >= 0) {
    let keptSizes: Record<string, number> = {}
    for (let id of Object.keys(sizes)) { if (id !== formId) { keptSizes[id] = sizes[id] } }
    writeFormRegistry(root + '/form-sizes.json', JSON.stringify(keptSizes))
  }
  if (Object.keys(entries).indexOf(formId) >= 0) {
    let keptEntries: Record<string, string> = {}
    for (let id of Object.keys(entries)) { if (id !== formId) { keptEntries[id] = entries[id] } }
    writeFormRegistry(root + '/forms.json', JSON.stringify(keptEntries))
  }
}

export function setFormDimension(context: common.Context, formId: string, dimension: number): void {
  if (!validFormDimension(dimension)) { throw new Error('Invalid form dimension') }
  let root: string = writerRoot(context, formId)
  if (!readFormBindings(context.filesDir)[formId]) { throw new Error('Cannot size an unbound form') }
  let sizes: Record<string, number> = readFormDimensions(context.filesDir)
  if (sizes[formId] !== dimension) {
    sizes[formId] = dimension
    writeFormRegistry(root + '/form-sizes.json', JSON.stringify(sizes))
  }
}
