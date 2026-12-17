import { WidgetSourceVersion, cardJsonBytes } from '../widget/CardModel'
import { WidgetAction, WidgetActionParams, WIDGET_ACTION_METHOD,
  WIDGET_ACTION_MAX_BYTES, WIDGET_ACTION_PARAMS_MAX_BYTES } from '../widget/WidgetAction'

export interface WidgetActionCaller {
  readonly uid: number
  readonly pid: number
  readonly tokenId: number
}

export interface WidgetActionAdmission {
  outcome: 'rejected' | 'enqueued'
  reason: string
}

export interface WidgetActionEvent {
  readonly appId: string
  readonly source: 'widget'
  readonly action: WidgetAction
}

export interface WidgetActionPortDependencies {
  authorize: (caller: WidgetActionCaller) => boolean
  boundProject: (formId: string) => Promise<string>
  enqueue: (event: WidgetActionEvent) => Promise<WidgetActionAdmission>
}

function record(value: Object): boolean {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
}

function keys(value: Object, expected: string[]): boolean {
  return record(value) && Object.keys(value).length === expected.length &&
    expected.every((key: string): boolean => Object.keys(value).indexOf(key) >= 0)
}

function text(value: Object, max: number): boolean {
  return typeof value === 'string' && value.length > 0 && value.length <= max && !/[\u0000-\u001f\u007f]/.test(value)
}

function segment(value: string): boolean {
  return text(value, 256) && value !== '.' && value !== '..' && !/[\\/]/.test(value)
}

function counter(value: number): boolean { return Number.isSafeInteger(value) && value >= 0 }

export function parseWidgetAction(textValue: string): WidgetAction {
  if (typeof textValue !== 'string' || textValue.length > WIDGET_ACTION_MAX_BYTES ||
      cardJsonBytes(textValue) > WIDGET_ACTION_MAX_BYTES) { throw new Error('MALFORMED') }
  let raw = JSON.parse(textValue) as Record<string, Object>
  if (!record(raw)) { throw new Error('MALFORMED') }
  let argumentKeys: string[] = Object.keys(raw).indexOf('value') >= 0 ? ['value'] :
    Object.keys(raw).indexOf('on') >= 0 ? ['on'] : ['x', 'y']
  if (!keys(raw, ['method', 'widgetActionId', 'appId', 'versionId', 'subtype', 'formId',
      'handler', 'sourceVersion'].concat(argumentKeys)) || raw['method'] !== WIDGET_ACTION_METHOD ||
      !text(raw['widgetActionId'], 128) || !/^[A-Za-z0-9_-]+$/.test(raw['widgetActionId'] as string) ||
      !text(raw['formId'], 20) || !/^[1-9][0-9]{0,19}$/.test(raw['formId'] as string) ||
      !text(raw['appId'], 512) || !text(raw['versionId'], 256) ||
      !text(raw['handler'], 128) || !/^(?:[A-Za-z_][A-Za-z0-9_]*|#touch)$/.test(raw['handler'] as string) ||
      [2, 3, 4].indexOf(raw['subtype'] as number) < 0) { throw new Error('MALFORMED') }
  let appId = raw['appId'] as string
  let parts = appId.split('/')
  let versionId = raw['versionId'] as string
  if (parts.length !== 2 || !parts.every(segment) || parts[1] !== versionId) { throw new Error('MALFORMED') }
  let source = raw['sourceVersion'] as WidgetSourceVersion
  if (!keys(source, ['vmGeneration', 'revision', 'versionId', 'stamp', 'stateDigest']) ||
      !counter(source.vmGeneration) || !counter(source.revision) || source.versionId !== versionId ||
      !text(source.stamp, 1024) || typeof source.stateDigest !== 'string' ||
      !((source.stateDigest === '' && source.revision === 0) || /^sha256:[0-9a-f]{64}$/.test(source.stateDigest))) {
    throw new Error('MALFORMED')
  }
  let params: Record<string, Object> = {}
  for (let key of argumentKeys) { params[key] = raw[key] }
  if (argumentKeys[0] === 'on' ? typeof params['on'] !== 'boolean' :
      argumentKeys.some((key: string): boolean => typeof params[key] !== 'number' || !Number.isFinite(params[key] as number))) {
    throw new Error('MALFORMED')
  }
  if (cardJsonBytes(JSON.stringify(params)) > WIDGET_ACTION_PARAMS_MAX_BYTES) { throw new Error('MALFORMED') }
  let sourceCopy: WidgetSourceVersion = { vmGeneration: source.vmGeneration, revision: source.revision,
    versionId: source.versionId, stamp: source.stamp, stateDigest: source.stateDigest }
  return { widgetActionId: raw['widgetActionId'] as string, appId: appId, versionId: versionId,
    subtype: raw['subtype'] as number, formId: raw['formId'] as string, actionId: raw['handler'] as string,
    params: params as WidgetActionParams, sourceVersion: sourceCopy }
}

function rejected(reason: string): WidgetActionAdmission { return { outcome: 'rejected', reason: reason } }

export class WidgetActionPort {
  private dependencies: WidgetActionPortDependencies
  private disposed: boolean = false

  constructor(dependencies: WidgetActionPortDependencies) { this.dependencies = dependencies }

  dispose(): void { this.disposed = true }

  async receive(textValue: string, caller: WidgetActionCaller): Promise<WidgetActionAdmission> {
    if (this.disposed) { return rejected('INACTIVE') }
    try {
      if (!record(caller) || !counter(caller.uid) || !counter(caller.pid) || !counter(caller.tokenId)) {
        return rejected('UNAUTHORIZED')
      }
      let identity: WidgetActionCaller = { uid: caller.uid, pid: caller.pid, tokenId: caller.tokenId }
      if (this.dependencies.authorize(identity) !== true) {
        return rejected('UNAUTHORIZED')
      }
    } catch { return rejected('UNAUTHORIZED') }
    let action: WidgetAction
    try { action = parseWidgetAction(textValue) }
    catch { return rejected('MALFORMED') }
    let projectId: string
    try { projectId = await this.dependencies.boundProject(action.formId) }
    catch { return rejected(this.disposed ? 'INACTIVE' : 'BINDING_UNAVAILABLE') }
    if (this.disposed) { return rejected('INACTIVE') }
    if (projectId !== action.appId.split('/')[0]) { return rejected('BINDING_MISMATCH') }
    if (this.dependencies.enqueue === undefined) { return rejected('INACTIVE') }
    try {
      let event: WidgetActionEvent = { appId: action.appId, source: 'widget', action: action }
      return await this.dependencies.enqueue(event)
    } catch { return rejected('ENQUEUE_FAILED') }
  }
}
