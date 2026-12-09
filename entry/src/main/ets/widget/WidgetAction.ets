import { LiveFrame, WidgetSourceVersion, compactFrame } from './CardModel'

export const WIDGET_ACTION_DELIVERY_ENABLED: boolean = false
export const WIDGET_ACTION_METHOD: string = 'widgetEvent'
export const WIDGET_ACTION_ID_MODE: string = 'PER_FRAME'
export const WIDGET_ACTION_MAX_BYTES: number = 4096
export const WIDGET_ACTION_PARAMS_MAX_BYTES: number = 256

export type WidgetSourceDeliveryResult = 'delivered' | 'superseded' | 'unbound' | 'failed'

export interface WidgetActionParams {
  readonly value?: number
  readonly on?: boolean
  readonly x?: number
  readonly y?: number
}

export interface WidgetAction {
  readonly widgetActionId: string
  readonly appId: string
  readonly versionId: string
  readonly subtype: number
  readonly formId: string
  readonly actionId: string
  readonly params: WidgetActionParams
  readonly sourceVersion: WidgetSourceVersion
}

export function widgetActionParameters(projectId: string, versionId: string, dimension: number,
    formId: string, widgetActionId: string, sourceVersion: WidgetSourceVersion,
    handler: string, params: WidgetActionParams): Record<string, Object> {
  let source: WidgetSourceVersion = {
    vmGeneration: sourceVersion.vmGeneration, revision: sourceVersion.revision,
    versionId: sourceVersion.versionId, stamp: sourceVersion.stamp, stateDigest: sourceVersion.stateDigest
  }
  let out: Record<string, Object> = {}
  out['method'] = WIDGET_ACTION_METHOD
  out['widgetActionId'] = widgetActionId
  out['appId'] = projectId + '/' + versionId
  out['versionId'] = versionId
  out['subtype'] = dimension
  out['formId'] = formId
  out['handler'] = handler
  out['sourceVersion'] = source
  for (let key of Object.keys(params)) { out[key] = (params as Record<string, Object>)[key] }
  return out
}

export function compactWidgetDelivery(frame: LiveFrame, formId: string, seq: string,
    widgetActionId: string): Object {
  let copy = JSON.parse(JSON.stringify(frame)) as LiveFrame
  copy.formId = formId
  copy.seq = seq
  let out = compactFrame(copy) as Record<string, Object>
  out['widgetActionId'] = copy.sourceVersion !== undefined ? widgetActionId : ''
  return out
}
