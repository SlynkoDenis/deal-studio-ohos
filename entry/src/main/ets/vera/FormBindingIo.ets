import { fileIo as fs, ReadOptions } from '@kit.CoreFileKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'

export interface FormRegistryToken {
  missing: boolean
  mtime: number
  mtimeNs: string
  size: number
}

export interface FormRegistryReadRequest {
  requestId: string
  formsStatToken: FormRegistryToken | null
  formSizesStatToken: FormRegistryToken | null
}

export interface FormRegistryReadReply {
  requestId: string
  formsStatToken: FormRegistryToken
  formSizesStatToken: FormRegistryToken
  forms: Record<string, string> | null
  sizes: Record<string, number> | null
}

export function validFormId(value: string): boolean {
  return typeof value === 'string' && /^[1-9][0-9]{0,19}$/.test(value)
}

export function validFormProject(value: string): boolean {
  return typeof value === 'string' && /^[A-Za-z0-9_-]{1,128}$/.test(value)
}

export function validFormDimension(value: number): boolean {
  return value === 2 || value === 3 || value === 4
}

export function formRegistryRoot(filesDir: string): string {
  if (typeof filesDir !== 'string' || !filesDir.startsWith('/') || /[\u0000-\u001f]/.test(filesDir) ||
      filesDir.split('/').some((part: string): boolean => part === '.' || part === '..')) {
    throw new Error('Invalid form registry directory')
  }
  return filesDir.replace(/\/$/, '') + '/vera'
}

export function registryRecord(value: Object): boolean {
  return value !== null && typeof value === 'object' && !Array.isArray(value) &&
    !(value instanceof Date) && !(value instanceof Map) && !(value instanceof Set) &&
    !(value instanceof ArrayBuffer) && !ArrayBuffer.isView(value)
}

export function parseFormRegistry(text: string): Record<string, string> {
  let value: Record<string, string> = JSON.parse(text) as Record<string, string>
  if (!registryRecord(value) || Object.keys(value).some((key: string): boolean =>
    !validFormId(key) || !validFormProject(value[key]))) { throw new Error('Invalid form bindings') }
  return value
}

export function parseFormSizes(text: string): Record<string, number> {
  let value: Record<string, number> = JSON.parse(text) as Record<string, number>
  if (!registryRecord(value) || Object.keys(value).some((key: string): boolean =>
    !validFormId(key) || !validFormDimension(value[key]))) { throw new Error('Invalid form dimensions') }
  return value
}

function tokenForStat(stat: fs.Stat): FormRegistryToken {
  try {
    if (!stat.isFile() || !Number.isFinite(stat.mtime) || !Number.isSafeInteger(stat.size) ||
        stat.size < 0 || stat.size > 1048576) { throw new Error('Invalid form registry stat') }
    let token: FormRegistryToken = {
      missing: false, mtime: stat.mtime, mtimeNs: typeof stat.mtimeNs === 'bigint' ? stat.mtimeNs.toString() : '',
      size: stat.size
    }
    return token
  } catch (error) { throw error as Error }
}

export function formRegistryStat(path: string): FormRegistryToken {
  try {
    return tokenForStat(fs.lstatSync(path))
  } catch (error) {
    if ((error as BusinessError).code !== 13900002) { throw error as Error }
    let absent: FormRegistryToken = { missing: true, mtime: 0, mtimeNs: '', size: 0 }
    return absent
  }
}

function equalFormRegistryToken(left: FormRegistryToken, right: FormRegistryToken): boolean {
  return left.missing === right.missing && left.mtime === right.mtime && left.mtimeNs === right.mtimeNs &&
    left.size === right.size
}

export function sameFormRegistryToken(left: FormRegistryToken | null, right: FormRegistryToken): boolean {
  return left !== null && (right.missing || (typeof right.mtimeNs === 'string' && right.mtimeNs.length > 0)) &&
    equalFormRegistryToken(left, right)
}

export function readFormRegistryText(path: string, token: FormRegistryToken): string {
  if (token.missing) { return '{}' }
  try {
    let file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW)
    try {
      let stat: fs.Stat = fs.statSync(file.fd)
      if (!equalFormRegistryToken(token, tokenForStat(stat))) {
        throw new Error('Form registry changed during read')
      }
      let buffer: ArrayBuffer = new ArrayBuffer(token.size)
      let options: ReadOptions = { offset: 0, length: token.size }
      if (fs.readSync(file.fd, buffer, options) !== token.size) { throw new Error('Incomplete form registry read') }
      let decoderOptions: util.TextDecoderOptions = { fatal: true }
      return util.TextDecoder.create('utf-8', decoderOptions).decodeToString(new Uint8Array(buffer))
    } finally { fs.closeSync(file) }
  } catch (error) { throw error as Error }
}

export function runFormRegistryRead(root: string, request: FormRegistryReadRequest): FormRegistryReadReply {
  let formsPath: string = root + '/forms.json'
  let sizesPath: string = root + '/form-sizes.json'
  let formsToken: FormRegistryToken = formRegistryStat(formsPath)
  let sizesToken: FormRegistryToken = formRegistryStat(sizesPath)
  let forms: Record<string, string> | null = sameFormRegistryToken(request.formsStatToken, formsToken) ? null :
    parseFormRegistry(readFormRegistryText(formsPath, formsToken))
  let sizes: Record<string, number> | null = sameFormRegistryToken(request.formSizesStatToken, sizesToken) ? null :
    parseFormSizes(readFormRegistryText(sizesPath, sizesToken))
  if (!equalFormRegistryToken(formsToken, formRegistryStat(formsPath)) ||
      !equalFormRegistryToken(sizesToken, formRegistryStat(sizesPath))) {
    throw new Error('Form registries changed during refresh')
  }
  let reply: FormRegistryReadReply = {
    requestId: request.requestId, formsStatToken: formsToken, formSizesStatToken: sizesToken, forms: forms, sizes: sizes
  }
  return reply
}
