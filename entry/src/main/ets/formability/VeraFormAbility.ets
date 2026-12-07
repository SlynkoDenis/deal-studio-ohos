import { FormExtensionAbility, formBindingData, formProvider, formInfo } from '@kit.FormKit'
import { Want } from '@kit.AbilityKit'
import { store } from '../vera/ProjectStore'
import { buildFormBinding, refreshProjectCards } from '../vera/FormUpdater'
import { formBindings, refreshLedger } from '../vera/FormBindings'
import { liveBinding, liveFormTap, liveFormRefresh, LiveRefresh, initFormSnapshotReader,
  formRenderNow, STRICT_FORM_RENDER_ENABLED, FORM_RENDER_BUDGET_MS } from '../vera/LiveFormService'
import { StateLifecycleDiag } from '../runtime/trace/StageTrace'
import { FormBindingReceiver } from '../vera/FormBindingReceiver'
import { bindForm, unbindForm, setFormDimension } from '../vera/FormBindingWriter'
import { validFormId, validFormProject, validFormDimension } from '../vera/FormBindingIo'

export default class VeraFormAbility extends FormExtensionAbility {
  private bindingReceiver: FormBindingReceiver = new FormBindingReceiver()
  private init(): void {
    store.init(this.context.filesDir)
    formBindings.initForm(this.context)
    refreshLedger.init(this.context.filesDir)
    initFormSnapshotReader(this.context)
    this.bindingReceiver.start(this.context, async (formId: string): Promise<void> => {
      let started = formRenderNow()
      let refreshed = await liveFormRefresh(formId, started)
      if (!refreshed.publish || (STRICT_FORM_RENDER_ENABLED && formRenderNow() - started >= FORM_RENDER_BUDGET_MS)) { return }
      await formProvider.updateForm(formId, refreshed.binding)
    }).catch((): void => { console.warn('VERA-FORM binding subscriber unavailable') })
  }

  onAddForm(want: Want): formBindingData.FormBindingData {
    let started = formRenderNow()
    StateLifecycleDiag.emit('FORM', 'FORM_ADD')
    this.init()
    let params = want.parameters as Record<string, Object>
    if (params !== null && params !== undefined && params['ohos.extra.param.key.form_name'] === 'live') {
      let id: Object = params['ohos.extra.param.key.form_identity']
      if (typeof id === 'string' && validFormId(id)) { this.bindingReceiver.added(id) }
      // The size the card is added at (FormDimension: 2 is 2x2, 3 is 2x4, 4 is 4x4): the widget is fitted to it.
      let dimension: Object = params['ohos.extra.param.key.form_dimension']
      // requestPublishForm passes the project; a card placed in the system widget manager takes the one Add widget offered.
      let passed: Object = params['projectId']
      let projectId: string = typeof passed === 'string' && passed.length > 0 ? passed : formBindings.takeOffer()
      if (typeof id === 'string' && validFormId(id) && validFormProject(projectId) &&
          store.getProject(projectId) !== null) {
        bindForm(this.context, id, projectId,
          typeof dimension === 'number' && validFormDimension(dimension) ? dimension : 2)
      }
      return liveBinding(typeof id === 'string' ? formBindings.projectFor(id) : '', typeof id === 'string' ? id : '', started)
    }
    return buildFormBinding()
  }

  async onUpdateForm(formId: string): Promise<void> {
    let started = formRenderNow()
    StateLifecycleDiag.emit('FORM', 'FORM_UPDATE')
    this.init()
    // Which card this is; when the system cannot say, a card bound to a project is a live one and any other the list.
    let live = formBindings.projectFor(formId).length > 0
    try {
      live = (await formProvider.getPublishedRunningFormInfoById(formId)).formName === 'live'
    } catch (e) { console.warn('VERA-FORM info: ' + (e as Error).message) }
    try {
      if (!live) {
        await formProvider.updateForm(formId, buildFormBinding())
        return
      }
      let refreshed: LiveRefresh = await liveFormRefresh(formId, started)
      if (!refreshed.publish || (STRICT_FORM_RENDER_ENABLED && formRenderNow() - started >= FORM_RENDER_BUDGET_MS)) { return }
      await formProvider.updateForm(formId, refreshed.binding)
      if (refreshed.ran) { await refreshProjectCards(formBindings.projectFor(formId), formId) }
    } catch (e) { console.warn('VERA-FORM update: ' + (e as Error).message) }
  }

  onCastToNormalForm(formId: string): void { this.onUpdateForm(formId) }

  onRemoveForm(formId: string): void {
    StateLifecycleDiag.emit('FORM', 'FORM_REMOVE')
    this.bindingReceiver.removed(formId)
    this.init()
    unbindForm(this.context, formId)
  }

  onStop(): void { this.bindingReceiver.stop() }

  onSizeChanged(formId: string, dimension: formInfo.FormDimension, _rect: formInfo.Rect): void {
    this.bindingReceiver.resized(formId)
    this.init()
    if (!validFormDimension(dimension)) {
      console.warn('VERA_FORM unsupported form dimension: ' + dimension)
      return
    }
    if (formBindings.projectFor(formId).length > 0) { setFormDimension(this.context, formId, dimension) }
  }

  async onFormEvent(formId: string, message: string): Promise<void> {
    StateLifecycleDiag.emit('FORM', 'FORM_EVENT')
    this.init()
    let projectId = formBindings.projectFor(formId)
    if (projectId.length === 0) { return }
    try {
      await formProvider.updateForm(formId, await liveFormTap(formId, message))
      await refreshProjectCards(projectId, formId)
    } catch (e) { console.error('VERA-FORM event: ' + (e as Error).message) }
  }
}
