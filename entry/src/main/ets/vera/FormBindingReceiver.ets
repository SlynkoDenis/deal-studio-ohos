import { common } from '@kit.AbilityKit'
import { commonEventManager, systemDateTime } from '@kit.BasicServicesKit'
import { formInfo, formProvider } from '@kit.FormKit'
import { store } from './ProjectStore'
import { bindForm, unbindForm, setFormDimension } from './FormBindingWriter'
import {
  FormBindingRequest, FormBindingAck, FORM_BINDING_REQUEST, FORM_BINDING_ACK,
  ownedBindingRequest, ownLiveForm, publishBindingEvent, closeBindingSubscriber
} from './FormBindingContract'

interface CompletedBindingRequest {
  payload: string
  ack: FormBindingAck
  formGeneration: number
}

interface ActiveBindingRequest {
  payload: string
  deadline: number
  generation: number
  formGeneration: number
  resizeGeneration: number
}

export class FormBindingReceiver {
  private subscriber: commonEventManager.CommonEventSubscriber | null = null
  private ready: Promise<void> | null = null
  private tail: Promise<void> = Promise.resolve()
  private completed: Map<string, CompletedBindingRequest> = new Map<string, CompletedBindingRequest>()
  private active: Map<string, ActiveBindingRequest> = new Map<string, ActiveBindingRequest>()
  private stopped: boolean = false
  private generation: number = 0
  private formGenerations: Map<string, number> = new Map<string, number>()
  private resizeGenerations: Map<string, number> = new Map<string, number>()
  private bindingGenerations: Map<string, number> = new Map<string, number>()
  private removedForms: Set<string> = new Set<string>()

  added(formId: string): void {
    this.formGenerations.set(formId, (this.formGenerations.get(formId) ?? 0) + 1)
    this.removedForms.delete(formId)
    this.bindingGenerations.delete(formId)
  }

  removed(formId: string): void {
    this.formGenerations.set(formId, (this.formGenerations.get(formId) ?? 0) + 1)
    this.removedForms.add(formId)
    this.bindingGenerations.delete(formId)
  }

  resized(formId: string): void {
    this.resizeGenerations.set(formId, (this.resizeGenerations.get(formId) ?? 0) + 1)
  }

  renderGuard(formId: string): () => boolean {
    let generation = this.generation
    let formGeneration = this.formGenerations.get(formId) ?? 0
    let resizeGeneration = this.resizeGenerations.get(formId) ?? 0
    let bindingGeneration = this.bindingGenerations.get(formId) ?? 0
    return (): boolean => !this.stopped && generation === this.generation &&
      this.currentForm(formId, formGeneration) && (this.resizeGenerations.get(formId) ?? 0) === resizeGeneration &&
      (this.bindingGenerations.get(formId) ?? 0) === bindingGeneration
  }

  private currentForm(formId: string, generation: number): boolean {
    return !this.removedForms.has(formId) && (this.formGenerations.get(formId) ?? 0) === generation
  }

  start(context: common.Context, redraw: (formId: string) => Promise<void>): Promise<void> {
    if (this.ready !== null) { return this.ready }
    this.stopped = false
    let pending: Promise<void> = this.subscribe(context, redraw, ++this.generation)
    this.ready = pending
    pending.catch((): void => {
      if (this.ready === pending) { this.ready = null }
    })
    return pending
  }

  private async subscribe(context: common.Context, redraw: (formId: string) => Promise<void>,
    generation: number): Promise<void> {
    let bundleName: string = context.applicationInfo.name
    let subscription: commonEventManager.CommonEventSubscribeInfo = {
      events: [FORM_BINDING_REQUEST], publisherBundleName: bundleName
    }
    let subscriber: commonEventManager.CommonEventSubscriber = await commonEventManager.createSubscriber(subscription)
    if (this.stopped || generation !== this.generation) { closeBindingSubscriber(subscriber); return }
    this.subscriber = subscriber
    try {
      await commonEventManager.subscribeToEvent(subscriber, (event: commonEventManager.CommonEventData): void => {
        if (this.stopped || generation !== this.generation || event.event !== FORM_BINDING_REQUEST ||
            typeof event.data !== 'string' || event.data.length > 2048) { return }
        let request: FormBindingRequest
        try {
          request = ownedBindingRequest(JSON.parse(event.data) as FormBindingRequest)
        } catch (_error) { return }
        let payload: string = JSON.stringify(request)
        let existing: ActiveBindingRequest | undefined = this.active.get(request.requestId)
        if (existing !== undefined) {
          if (existing.payload !== payload) {
            let rejected: FormBindingAck = { requestId: request.requestId, status: 'REJECTED' }
            publishBindingEvent(FORM_BINDING_ACK, bundleName, rejected).catch((): void => {
              console.warn('VERA-FORM binding acknowledgement failed')
            })
          }
          return
        }
        let active: ActiveBindingRequest = {
          payload: payload, deadline: systemDateTime.getUptime(systemDateTime.TimeType.STARTUP) + 4000,
          generation: generation, formGeneration: this.formGenerations.get(request.formId) ?? 0,
          resizeGeneration: this.resizeGenerations.get(request.formId) ?? 0
        }
        this.active.set(request.requestId, active)
        let pending: Promise<void> = this.tail.then((): Promise<void> => this.apply(context, request, redraw, active))
        this.tail = pending.catch((): void => {
          console.warn('VERA-FORM binding acknowledgement failed')
        }).finally((): void => {
          if (this.active.get(request.requestId) === active) { this.active.delete(request.requestId) }
        })
      })
      if (this.stopped || generation !== this.generation) { closeBindingSubscriber(subscriber) }
    } catch (error) {
      closeBindingSubscriber(subscriber)
      if (this.subscriber === subscriber) { this.subscriber = null }
      throw error as Error
    }
  }

  private remaining(active: ActiveBindingRequest): number {
    return active.deadline - systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)
  }

  private checkActive(request: FormBindingRequest, active: ActiveBindingRequest): void {
    if (this.stopped || active.generation !== this.generation || this.remaining(active) <= 0 ||
        !this.currentForm(request.formId, active.formGeneration) || (request.operation !== 'UNBIND' &&
        (this.resizeGenerations.get(request.formId) ?? 0) !== active.resizeGeneration)) {
      throw new Error('Binding request is no longer current')
    }
  }

  private async lookup(request: FormBindingRequest, active: ActiveBindingRequest): Promise<formInfo.RunningFormInfo> {
    while (true) {
      this.checkActive(request, active)
      let timeout: number = -1
      try {
        let expired: Promise<formInfo.RunningFormInfo> = new Promise<formInfo.RunningFormInfo>((_resolve, reject): void => {
          timeout = setTimeout((): void => { reject(new Error('Binding lookup timed out')) }, this.remaining(active))
        })
        try {
          let info: formInfo.RunningFormInfo = await Promise.race([
            formProvider.getPublishedRunningFormInfoById(request.formId), expired
          ])
          this.checkActive(request, active)
          return info
        } finally {
          if (timeout >= 0) { clearTimeout(timeout) }
        }
      } catch (_error) {
        this.checkActive(request, active)
        await new Promise<void>((resolve): void => { setTimeout(resolve, Math.min(250, this.remaining(active))) })
        this.checkActive(request, active)
      }
    }
  }

  private async apply(context: common.Context, request: FormBindingRequest,
    redraw: (formId: string) => Promise<void>, active: ActiveBindingRequest): Promise<void> {
    let generation: number = active.generation
    let formGeneration: number = active.formGeneration
    if (this.stopped || generation !== this.generation) { return }
    let bundleName: string = context.applicationInfo.name
    let payload: string = active.payload
    let previous: CompletedBindingRequest | undefined = this.completed.get(request.requestId)
    let ack: FormBindingAck = { requestId: request.requestId, status: 'REJECTED' }
    let changed: boolean = false
    if (previous !== undefined) {
      if (previous.payload === payload && previous.formGeneration === formGeneration &&
          this.currentForm(request.formId, formGeneration)) { ack = previous.ack }
    } else {
      try {
        this.checkActive(request, active)
        if (request.operation === 'BIND' && store.getProject(request.projectId) === null) {
          throw new Error('Invalid binding project')
        }
        let info: formInfo.RunningFormInfo = await this.lookup(request, active)
        this.checkActive(request, active)
        if (!ownLiveForm(info, bundleName, request.formId)) { throw new Error('Invalid binding card') }
        if (request.operation === 'BIND') {
          if (store.getProject(request.projectId) === null) { throw new Error('Invalid binding project') }
          this.checkActive(request, active)
          bindForm(context, request.formId, request.projectId, info.dimension)
        } else if (request.operation === 'UNBIND') {
          this.checkActive(request, active)
          unbindForm(context, request.formId)
        } else {
          this.checkActive(request, active)
          setFormDimension(context, request.formId, request.dimension)
        }
        this.bindingGenerations.set(request.formId, (this.bindingGenerations.get(request.formId) ?? 0) + 1)
        ack = { requestId: request.requestId, status: 'APPLIED' }
        changed = true
      } catch (_error) { console.warn('VERA-FORM binding mutation not confirmed') }
      if (this.stopped || generation !== this.generation) { return }
      let completed: CompletedBindingRequest = { payload: payload, ack: ack, formGeneration: formGeneration }
      this.completed.set(request.requestId, completed)
      if (this.completed.size > 256) { this.completed.delete(Array.from(this.completed.keys())[0]) }
    }
    this.acknowledge(bundleName, request, ack, redraw, active, changed).catch((): void => {
      console.warn('VERA-FORM binding acknowledgement failed')
    })
  }

  private async acknowledge(bundleName: string, request: FormBindingRequest, ack: FormBindingAck,
    redraw: (formId: string) => Promise<void>, active: ActiveBindingRequest, changed: boolean): Promise<void> {
    try { await publishBindingEvent(FORM_BINDING_ACK, bundleName, ack) }
    finally {
      if (changed && !this.stopped && active.generation === this.generation &&
          this.currentForm(request.formId, active.formGeneration)) {
        try { await redraw(request.formId) }
        catch (_error) { console.warn('VERA-FORM binding redraw failed') }
      }
    }
  }

  stop(): void {
    this.stopped = true
    this.generation++
    this.active.clear()
    if (this.subscriber !== null) { closeBindingSubscriber(this.subscriber) }
    this.subscriber = null
    this.ready = null
  }
}
