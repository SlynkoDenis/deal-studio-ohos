import { formProvider } from '@kit.FormKit'
import { Want, common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { formBindings } from './FormBindings'
import { AbilityContext } from './VeraPermissions'
import { FormBindRequest } from './FormBindingContract'
import { requestFormBinding } from './FormBindingTransport'
import { validFormId, validFormProject } from './FormBindingIo'
import { prepareInitialLiveBinding } from './FormUpdater'

/** What publishLiveWidget answers when the card is on the home screen; anything else says what to do next. */
export const WIDGET_ADDED: string = 'Widget added to home screen'

function publicationContext(): common.UIAbilityContext {
  let context: common.UIAbilityContext | null = AbilityContext.value
  if (context === null) { throw new Error('Main ability context is unavailable') }
  return context
}

export async function publishLiveWidget(projectId: string): Promise<string> {
  if (!validFormProject(projectId)) { throw new Error('Invalid form project') }
  let context: common.UIAbilityContext = publicationContext()
  let parameters: Record<string, Object> = {
    'ohos.extra.param.key.form_name': 'live',
    'ohos.extra.param.key.module_name': 'entry',
    'ohos.extra.param.key.form_dimension': 2,
    'projectId': projectId
  }
  let want: Want = { bundleName: context.applicationInfo.name, abilityName: 'VeraFormAbility', parameters: parameters }
  try {
    if (!await formProvider.isRequestPublishFormSupported()) {
      formBindings.init(context.filesDir)
      await formBindings.offer(projectId)
      formProvider.openFormManager(want)
      return 'Your launcher opened its widget list. Pick VERA live app: it will show this app.'
    }
    await formProvider.requestPublishForm(want, await prepareInitialLiveBinding(projectId))
    return WIDGET_ADDED
  } catch (error) { throw error as Error }
}

/** A live card placed with no app yet (WidgetBindPage) shows projectId from now on. Only our own live cards are taken. */
export async function bindLiveForm(formId: string, projectId: string): Promise<void> {
  let context: common.UIAbilityContext = publicationContext()
  if (!validFormId(formId) || !validFormProject(projectId)) {
    throw new Error('Not a VERA live widget or project')
  }
  let request: FormBindRequest = {
    requestId: util.generateRandomUUID(), operation: 'BIND', formId: formId, projectId: projectId
  }
  await requestFormBinding(context, request)
}
