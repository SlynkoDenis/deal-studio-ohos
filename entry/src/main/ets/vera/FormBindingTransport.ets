import { common } from '@kit.AbilityKit'
import { commonEventManager } from '@kit.BasicServicesKit'
import { formProvider } from '@kit.FormKit'
import { refreshFormBindings } from './FormBindings'
import {
  FormBindingRequest, FormBindingAck, FORM_BINDING_REQUEST, FORM_BINDING_ACK,
  ownedBindingRequest, validBindingAck, publishBindingEvent, closeBindingSubscriber
} from './FormBindingContract'

export class FormBindingRefreshError extends Error {
  constructor() {
    super('Form binding applied, but current card status could not be refreshed')
  }
}

async function refreshBindingView(context: common.UIAbilityContext, request: FormBindingRequest): Promise<void> {
  let timeout: number = -1
  try {
    await Promise.race([
      refreshFormBindings(context, request.operation),
      new Promise<void>((_resolve, reject): void => {
        timeout = setTimeout((): void => { reject(new Error('Form binding registry refresh timed out')) }, 6000)
      })
    ])
  } finally {
    if (timeout >= 0) { clearTimeout(timeout) }
  }
}

export async function requestFormBinding(context: common.UIAbilityContext, value: FormBindingRequest): Promise<void> {
  let request: FormBindingRequest = ownedBindingRequest(value)
  let bundleName: string = context.applicationInfo.name
  let subscriber: commonEventManager.CommonEventSubscriber | null = null
  let retry: number = -1
  let timeout: number = -1
  let active: boolean = true
  let sending: boolean = false
  try {
    let receipt: Promise<void> = new Promise<void>((resolve, reject): void => {
      let fail = (error: Error): void => {
        if (!active) { return }
        active = false
        reject(error)
      }
      timeout = setTimeout((): void => { fail(new Error('Form binding acknowledgement timed out')) }, 6000)
      let receive = (event: commonEventManager.CommonEventData): void => {
        if (!active || event.event !== FORM_BINDING_ACK ||
            typeof event.data !== 'string' || event.data.length > 1024) { return }
        try {
          let ack: FormBindingAck = JSON.parse(event.data) as FormBindingAck
          if (!validBindingAck(ack) || ack.requestId !== request.requestId) { return }
          if (ack.status === 'APPLIED') {
            active = false
            resolve()
          } else { fail(new Error('Form binding rejected')) }
        } catch (_error) {}
      }
      let send = async (): Promise<void> => {
        if (!active || sending) { return }
        sending = true
        try { await publishBindingEvent(FORM_BINDING_REQUEST, bundleName, request) }
        catch (error) { fail(error as Error) }
        finally { sending = false }
      }
      let start = async (): Promise<void> => {
        let subscription: commonEventManager.CommonEventSubscribeInfo = {
          events: [FORM_BINDING_ACK], publisherBundleName: bundleName
        }
        let created: commonEventManager.CommonEventSubscriber = await commonEventManager.createSubscriber(subscription)
        if (!active) { closeBindingSubscriber(created); return }
        subscriber = created
        await commonEventManager.subscribeToEvent(created, receive)
        if (!active) { closeBindingSubscriber(created); return }
        await formProvider.reloadForms(context, 'entry', 'VeraFormAbility', 'live')
        if (!active) { return }
        retry = setInterval((): void => { send() }, 250)
        await send()
      }
      start().catch((error: Error): void => { fail(error) })
    })
    try {
      await receipt
    } finally {
      active = false
      if (retry >= 0) { clearInterval(retry) }
      if (timeout >= 0) { clearTimeout(timeout) }
      if (subscriber !== null) { closeBindingSubscriber(subscriber) }
    }
  } catch (error) {
    try { await refreshBindingView(context, request) }
    catch (_error) { console.warn('VERA-FORM binding current view refresh failed') }
    throw error as Error
  }
  try { await refreshBindingView(context, request) }
  catch (_error) { throw new FormBindingRefreshError() }
}
