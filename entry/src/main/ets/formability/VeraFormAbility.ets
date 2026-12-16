import { FormExtensionAbility, formBindingData, formProvider, formInfo } from '@kit.FormKit'
import { Want } from '@kit.AbilityKit'
import { store } from '../vera/ProjectStore'
import { buildFormBinding } from '../vera/FormUpdater'
import { formBindings } from '../vera/FormBindings'
import { liveBinding, unboundLiveBinding, strictFormRefresh, initFormSnapshotReader,
  formRenderNow, withinFormRenderBudget } from '../vera/LiveFormService'
import { StateLifecycleDiag } from '../runtime/trace/StageTrace'
import { FormBindingReceiver } from '../vera/FormBindingReceiver'
import { bindForm, unbindForm, setFormDimension } from '../vera/FormBindingWriter'
import { validFormId, validFormProject, validFormDimension } from '../vera/FormBindingIo'

export default class VeraFormAbility extends FormExtensionAbility {
  private bindingReceiver: FormBindingReceiver = new FormBindingReceiver()
  private publishing: Map<string, Promise<void>> = new Map<string, Promise<void>>()

  private init(): void {
    store.init(this.context.filesDir)
    formBindings.initForm(this.context)
    initFormSnapshotReader(this.context)
    this.bindingReceiver.start(this.context, (formId: string): Promise<void> => {
      return this.redrawLiveForm(formId, formRenderNow(), this.bindingReceiver.renderGuard(formId))
    }).catch((): void => { console.warn('VERA-FORM binding subscriber unavailable') })
  }

  private async redrawLiveForm(formId: string, started: number, current: () => boolean): Promise<void> {
    if (!current() || !withinFormRenderBudget(started)) { return }
    let projectId = formBindings.projectFor(formId)
    let dimension = formBindings.dimensionFor(formId)
    let refreshed = await strictFormRefresh(formId, started)
    if (!refreshed.publish) { return }
    await this.publishBinding(formId, refreshed.binding, (): boolean => current() && withinFormRenderBudget(started) &&
      formBindings.projectFor(formId) === projectId && formBindings.dimensionFor(formId) === dimension &&
      refreshed.current(projectId) && withinFormRenderBudget(started))
  }

  private async publishBinding(formId: string, binding: formBindingData.FormBindingData,
      current: () => boolean): Promise<void> {
    while (current()) {
      let previous = this.publishing.get(formId)
      if (previous !== undefined) {
        await previous.catch((): void => {})
        continue
      }
      let pending = formProvider.updateForm(formId, binding)
      this.publishing.set(formId, pending)
      try { await pending }
      finally { this.publishing.delete(formId) }
      return
    }
  }

  onAddForm(want: Want): formBindingData.FormBindingData {
    let started = formRenderNow()
    StateLifecycleDiag.emit('FORM', 'FORM_ADD')
    let params = want.parameters as Record<string, Object>
    if (params !== null && params !== undefined && params['ohos.extra.param.key.form_name'] === 'live') {
      let id: Object = params['ohos.extra.param.key.form_identity']
      let formId = typeof id === 'string' && validFormId(id) ? id : ''
      if (formId.length > 0) { this.bindingReceiver.added(formId) }
      // The size the card is added at (FormDimension: 2 is 2x2, 3 is 2x4, 4 is 4x4): the widget is fitted to it.
      let size: Object = params['ohos.extra.param.key.form_dimension']
      let dimension = typeof size === 'number' && validFormDimension(size) ? size : 2
      try {
        this.init()
        // requestPublishForm passes the project; a card placed in the system widget manager takes the one Add widget offered.
        let passed: Object = params['projectId']
        let projectId: string = typeof passed === 'string' && passed.length > 0 ? passed : formBindings.takeOffer()
        if (formId.length > 0 && validFormProject(projectId) && store.getProject(projectId) !== null) {
          bindForm(this.context, formId, projectId, dimension)
        }
        return liveBinding(formId.length > 0 ? formBindings.projectFor(formId) : '', formId, started)
      } catch (_error) {
        console.warn('VERA-FORM add: live binding unavailable')
        return unboundLiveBinding(formId, dimension)
      }
    }
    this.init()
    return buildFormBinding()
  }

  async onUpdateForm(formId: string): Promise<void> {
    let started = formRenderNow()
    StateLifecycleDiag.emit('FORM', 'FORM_UPDATE')
    try {
      this.init()
      let current = this.bindingReceiver.renderGuard(formId)
      // Which card this is; when the system cannot say, a card bound to a project is a live one and any other the list.
      let live = formBindings.projectFor(formId).length > 0
      try {
        live = (await formProvider.getPublishedRunningFormInfoById(formId)).formName === 'live'
      } catch (e) { console.warn('VERA-FORM info: ' + (e as Error).message) }
      if (!current()) { return }
      if (live) { await this.redrawLiveForm(formId, started, current) }
      else { await this.publishBinding(formId, buildFormBinding(), current) }
    } catch (_error) { console.warn('VERA-FORM update failed') }
  }

  onCastToNormalForm(formId: string): void { this.onUpdateForm(formId) }

  onRemoveForm(formId: string): void {
    StateLifecycleDiag.emit('FORM', 'FORM_REMOVE')
    this.bindingReceiver.removed(formId)
    try {
      this.init()
      unbindForm(this.context, formId)
    } catch (_error) { console.warn('VERA-FORM remove: registry cleanup not confirmed') }
  }

  onStop(): void { this.bindingReceiver.stop() }

  onSizeChanged(formId: string, dimension: formInfo.FormDimension, _rect: formInfo.Rect): void {
    this.bindingReceiver.resized(formId)
    try {
      let started = formRenderNow()
      this.init()
      if (!validFormDimension(dimension)) {
        console.warn('VERA_FORM unsupported form dimension: ' + dimension)
        return
      }
      let current = this.bindingReceiver.renderGuard(formId)
      if (!current() || formBindings.projectFor(formId).length === 0) { return }
      setFormDimension(this.context, formId, dimension)
      this.redrawLiveForm(formId, started, current).catch((): void => {
        console.warn('VERA-FORM resize redraw failed')
      })
    } catch (_error) { console.warn('VERA-FORM resize persistence not confirmed') }
  }
}
