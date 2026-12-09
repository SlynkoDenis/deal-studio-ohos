/**
 * Which on-device model the phone uses (LocalModel.ets), as rawfile/local-model.json describes it: where its files are, how
 * they are checked, the chat template and the form of requests it was trained in. A new model, or the same one published
 * elsewhere, is a change of that file only; vera-tuning has every value it holds. It ships inside the signed HAP and is not
 * fetched: the SHA-256 it pins is the only thing that says a downloaded file is the model, and the form of requests it names
 * has to be the one this build sends.
 *
 * The file can choose only among what the code knows: the templates in LOCAL_MODEL_TEMPLATES and the adapters in
 * LOCAL_MODEL_ADAPTERS (when each is put on: LocalModel.adapterFor). Anything else, or a value missing or malformed, is
 * refused whole: the phone then has no on-device model, and says why (localModelConfigError). The fields are those of
 * LocalModelRelease below, the files under "files": "base" and an adapter's name, each {"url", "bytes", "sha256"}.
 *
 * Imports nothing of the app's, so SettingsStore can read the model's name from here.
 */

import { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'

export const LOCAL_MODEL_CONFIG_FILE: string = 'local-model.json'
/** The chat templates QwenTemplate.ets renders. */
export const LOCAL_MODEL_TEMPLATES: string[] = ['qwen2.5', 'qwen3.5']
/** The adapters llama_chat.h loads and LocalModel.adapterFor puts on. */
export const LOCAL_MODEL_ADAPTERS: string[] = ['refine', 'repair']

const KEYS: string[] = ['name', 'label', 'template', 'nCtx', 'requestsV2', 'requestIndex', 'formOnly', 'rewrites', 'files']
const FILE_KEYS: string[] = ['url', 'bytes', 'sha256']

/** A file of the model beside its base: an adapter, named as llamaChatRun knows it ('refine' or 'repair'). */
export class LocalModelAdapter {
  name: string = ''
  bytes: number = 0
  sha256: string = ''
  /** Its name in {filesDir}/models. */
  file: string = ''
  url: string = ''
}

/** The model: where its GGUF is, how to check it, and what it was trained in. */
export class LocalModelRelease {
  /** The model's name wherever one is shown or recorded (SettingsStore.getModel), and its files' names on the phone. */
  name: string = ''
  label: string = ''
  /** 'qwen2.5' or 'qwen3.5': the base model's template (QwenTemplate.ets). */
  template: string = ''
  /** The context the model is loaded with: the longest request it was trained on (vera-tuning, --max-len). */
  nCtx: number = 0
  bytes: number = 0
  sha256: string = ''
  file: string = ''
  url: string = ''
  /** Over this very model: another model's are refused when they load. Empty when it answers every request by itself. */
  adapters: LocalModelAdapter[] = []
  /**
   * Trained on the requests as vera-tuning's data/v2 has them: with signatures, filled call hints (LocalRequest.ets) and
   * collapsed programs (LocalPassthrough.ets, AgentAppHost). A model without it is asked as data v1 was: none of them.
   */
  requestsV2: boolean = false
  /** With requestsV2: the version of the request index it was trained with, rawfile/local-requests.json's "version". */
  requestIndex: string = ''
  /**
   * With requestsV2: trained on system prompts of the answer's form alone (LocalPrompt.ets's localForm), the rules learned
   * from the answers, and a widget's card constructors in its request. Without it the system prompt is the cloud's with the
   * language cut out, the rules kept, as data/v2 had it.
   */
  formOnly: boolean = false
  /**
   * Writes a plain program again whole, with a change made, well enough to be offered when edits of it failed
   * (AgentSurfaceEdit's rewriteProgram, GeneratePage's refineByEdits). Set only for a model measured to pass such rewrites.
   */
  rewrites: boolean = false
}

/** The model the phone uses: empty (no name) until loadLocalModelConfig, or when the file was refused. */
export const LOCAL_MODEL: LocalModelRelease = new LocalModelRelease()

let configError: string = 'the on-device model\'s description (' + LOCAL_MODEL_CONFIG_FILE + ') was not read'

/** Why there is no on-device model, '' when there is one. */
export function localModelConfigError(): string { return configError }

function present(o: Record<string, Object>, key: string): boolean {
  return o[key] !== undefined && o[key] !== null
}

function textOf(o: Record<string, Object>, key: string, where: string): string {
  let v: Object | undefined = o[key]
  if (typeof v !== 'string' || (v as string).length === 0) { throw new Error(where + key + ' must be a non-empty string') }
  return v as string
}

function countOf(o: Record<string, Object>, key: string, where: string): number {
  let v: Object | undefined = o[key]
  if (typeof v !== 'number' || !Number.isInteger(v as number) || (v as number) <= 0) {
    throw new Error(where + key + ' must be a positive whole number')
  }
  return v as number
}

function flagOf(o: Record<string, Object>, key: string, where: string): boolean {
  if (!present(o, key)) { return false }
  let v: Object = o[key]
  if (typeof v !== 'boolean') { throw new Error(where + key + ' must be true or false') }
  return v as boolean
}

function objectOf(v: Object | undefined, where: string): Record<string, Object> {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) { throw new Error(where + ' must be an object') }
  return v as Record<string, Object>
}

function onlyKeys(o: Record<string, Object>, known: string[], where: string): void {
  for (let k of Object.keys(o)) {
    if (known.indexOf(k) < 0) { throw new Error(where + 'has an unknown field "' + k + '"') }
  }
}

class FileEntry {
  url: string = ''
  bytes: number = 0
  sha256: string = ''
}

function fileOf(v: Object | undefined, name: string): FileEntry {
  let where = 'files.' + name + '.'
  let o = objectOf(v, 'files.' + name)
  onlyKeys(o, FILE_KEYS, where)
  let f = new FileEntry()
  f.url = textOf(o, 'url', where)
  if (!f.url.startsWith('https://')) { throw new Error(where + 'url must be https') }
  f.bytes = countOf(o, 'bytes', where)
  f.sha256 = textOf(o, 'sha256', where)
  if (!new RegExp('^[0-9a-f]{64}$').test(f.sha256)) { throw new Error(where + 'sha256 must be 64 lowercase hex digits') }
  return f
}

/** The model a description gives; throws, naming the field, when it is not one the code can use. */
export function parseLocalModelConfig(text: string): LocalModelRelease {
  let parsed: Object
  try { parsed = JSON.parse(text) as Object } catch (e) { throw new Error('not JSON: ' + (e as Error).message) }
  let o = objectOf(parsed, 'the description')
  onlyKeys(o, KEYS, '')
  let r = new LocalModelRelease()
  r.name = textOf(o, 'name', '')
  // It names the files on the phone: no path in it.
  if (!new RegExp('^[A-Za-z0-9._-]+$').test(r.name)) { throw new Error('name may hold only letters, digits, ".", "_" and "-"') }
  r.label = textOf(o, 'label', '')
  r.template = textOf(o, 'template', '')
  if (LOCAL_MODEL_TEMPLATES.indexOf(r.template) < 0) {
    throw new Error('template "' + r.template + '" is not one of ' + LOCAL_MODEL_TEMPLATES.join(', '))
  }
  r.nCtx = countOf(o, 'nCtx', '')
  r.requestsV2 = flagOf(o, 'requestsV2', '')
  if (r.requestsV2) { r.requestIndex = textOf(o, 'requestIndex', '') }
  else if (present(o, 'requestIndex')) { throw new Error('requestIndex is for a model with requestsV2') }
  r.formOnly = flagOf(o, 'formOnly', '')
  if (r.formOnly && !r.requestsV2) { throw new Error('formOnly is for a model with requestsV2') }
  r.rewrites = flagOf(o, 'rewrites', '')
  let files = objectOf(o['files'], 'files')
  if (!present(files, 'base')) { throw new Error('files.base is missing') }
  for (let k of Object.keys(files)) {
    if (k !== 'base' && LOCAL_MODEL_ADAPTERS.indexOf(k) < 0) {
      throw new Error('files has "' + k + '": the adapters are ' + LOCAL_MODEL_ADAPTERS.join(', '))
    }
  }
  let base = fileOf(files['base'], 'base')
  r.url = base.url
  r.bytes = base.bytes
  r.sha256 = base.sha256
  r.file = r.name + '.gguf'
  for (let name of LOCAL_MODEL_ADAPTERS) {
    if (!present(files, name)) { continue }
    let f = fileOf(files[name], name)
    let a = new LocalModelAdapter()
    a.name = name
    a.url = f.url
    a.bytes = f.bytes
    a.sha256 = f.sha256
    a.file = r.name + '-' + name + '.gguf'
    r.adapters.push(a)
  }
  return r
}

/** Makes the description the model the phone uses: '' when it is, why not when it was refused (no model then). */
export function useLocalModelConfig(text: string): string {
  let r = new LocalModelRelease()
  try {
    r = parseLocalModelConfig(text)
    configError = ''
  } catch (e) {
    configError = LOCAL_MODEL_CONFIG_FILE + ': ' + (e as Error).message
  }
  LOCAL_MODEL.name = r.name
  LOCAL_MODEL.label = r.label
  LOCAL_MODEL.template = r.template
  LOCAL_MODEL.nCtx = r.nCtx
  LOCAL_MODEL.bytes = r.bytes
  LOCAL_MODEL.sha256 = r.sha256
  LOCAL_MODEL.file = r.file
  LOCAL_MODEL.url = r.url
  LOCAL_MODEL.adapters = r.adapters
  LOCAL_MODEL.requestsV2 = r.requestsV2
  LOCAL_MODEL.requestIndex = r.requestIndex
  LOCAL_MODEL.formOnly = r.formOnly
  LOCAL_MODEL.rewrites = r.rewrites
  if (configError.length > 0) { console.error('VERA-LOCAL ' + configError) }
  return configError
}

/** Reads rawfile/local-model.json; called once from EntryAbility, before anything asks which model it is. */
export function loadLocalModelConfig(context: common.Context): string {
  let text = ''
  try {
    text = util.TextDecoder.create('utf-8').decodeToString(context.resourceManager.getRawFileContentSync(LOCAL_MODEL_CONFIG_FILE))
  } catch (e) {
    configError = LOCAL_MODEL_CONFIG_FILE + ' could not be read: ' + (e as Error).message
    console.error('VERA-LOCAL ' + configError)
    return configError
  }
  return useLocalModelConfig(text)
}
