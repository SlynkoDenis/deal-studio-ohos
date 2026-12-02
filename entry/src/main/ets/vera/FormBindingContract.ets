import { commonEventManager, BusinessError } from '@kit.BasicServicesKit'
import { formInfo } from '@kit.FormKit'
import { registryRecord, validFormId, validFormProject, validFormDimension } from './FormBindingIo'

export type FormBindingRequest = FormBindRequest | FormUnbindRequest | FormDimensionRequest

export interface FormBindRequest {
  requestId: string
  operation: 'BIND'
  formId: string
  projectId: string
}

export interface FormUnbindRequest {
  requestId: string
  operation: 'UNBIND'
  formId: string
}

export interface FormDimensionRequest {
  requestId: string
  operation: 'SET_DIMENSION'
  formId: string
  dimension: number
}

export interface FormBindingAck {
  requestId: string
  status: 'APPLIED' | 'REJECTED'
}

export const FORM_BINDING_REQUEST: string = 'com.vera.probe.dyn.FORM_BINDING_REQUEST'
export const FORM_BINDING_ACK: string = 'com.vera.probe.dyn.FORM_BINDING_ACK'

function exactKeys(value: Object, keys: string[]): boolean {
  return registryRecord(value) && Object.keys(value).length === keys.length &&
    Object.keys(value).every((key: string): boolean => keys.indexOf(key) >= 0)
}

export function validBindingRequest(value: FormBindingRequest): boolean {
  if (!registryRecord(value) || typeof value.requestId !== 'string' ||
      !/^[A-Za-z0-9_-]{1,128}$/.test(value.requestId) || !validFormId(value.formId)) { return false }
  if (value.operation === 'BIND') {
    return exactKeys(value, ['requestId', 'operation', 'formId', 'projectId']) && validFormProject(value.projectId)
  }
  if (value.operation === 'UNBIND') { return exactKeys(value, ['requestId', 'operation', 'formId']) }
  return value.operation === 'SET_DIMENSION' &&
    exactKeys(value, ['requestId', 'operation', 'formId', 'dimension']) && validFormDimension(value.dimension)
}

export function ownedBindingRequest(value: FormBindingRequest): FormBindingRequest {
  if (!validBindingRequest(value)) { throw new Error('Invalid form binding request') }
  if (value.operation === 'BIND') {
    let bind: FormBindRequest = {
      requestId: value.requestId, operation: 'BIND', formId: value.formId, projectId: value.projectId
    }
    return bind
  }
  if (value.operation === 'UNBIND') {
    let unbind: FormUnbindRequest = { requestId: value.requestId, operation: 'UNBIND', formId: value.formId }
    return unbind
  }
  let size: FormDimensionRequest = {
    requestId: value.requestId, operation: 'SET_DIMENSION', formId: value.formId, dimension: value.dimension
  }
  return size
}

export function validBindingAck(value: FormBindingAck): boolean {
  return exactKeys(value, ['requestId', 'status']) && typeof value.requestId === 'string' &&
    /^[A-Za-z0-9_-]{1,128}$/.test(value.requestId) && (value.status === 'APPLIED' || value.status === 'REJECTED')
}

export function ownLiveForm(info: formInfo.RunningFormInfo, bundleName: string, formId: string): boolean {
  return info.formId === formId && info.bundleName === bundleName && info.moduleName === 'entry' &&
    info.abilityName === 'VeraFormAbility' && info.formName === 'live' && validFormDimension(info.dimension)
}

export function closeBindingSubscriber(subscriber: commonEventManager.CommonEventSubscriber): void {
  try {
    commonEventManager.unsubscribe(subscriber, (error: BusinessError): void => {
      if (error) { console.warn('VERA-FORM binding subscriber cleanup failed') }
    })
  } catch (_error) { console.warn('VERA-FORM binding subscriber cleanup failed') }
}

export function publishBindingEvent(event: string, bundleName: string, payload: Object): Promise<void> {
  let options: commonEventManager.CommonEventPublishData = { bundleName: bundleName, data: JSON.stringify(payload) }
  return new Promise<void>((resolve, reject): void => {
    commonEventManager.publish(event, options, (error: BusinessError): void => {
      if (error) { reject(error); return }
      resolve()
    })
  })
}
