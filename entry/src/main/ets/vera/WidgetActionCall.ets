import { Callee, common } from '@kit.AbilityKit'
import { rpc } from '@kit.IPCKit'
import { WidgetActionCaller, WidgetActionPort } from '../runtime/WidgetActionPort'
import { WIDGET_ACTION_DELIVERY_ENABLED, WIDGET_ACTION_METHOD } from '../widget/WidgetAction'
import { boundProject } from './FormBindings'

export const WIDGET_ACTION_CALL_METHOD: string = WIDGET_ACTION_METHOD

class WidgetActionReply implements rpc.Parcelable {
  marshalling(parcel: rpc.MessageSequence): boolean {
    try {
      parcel.writeInt(-1)
      return true
    } catch { return false }
  }

  unmarshalling(_parcel: rpc.MessageSequence): boolean { return false }
}

export function registerWidgetActionCall(callee: Callee, context: common.Context): (() => void) | null {
  if (!WIDGET_ACTION_DELIVERY_ENABLED) { return null }
  let disposed: boolean = false
  let port: WidgetActionPort
  try {
    port = new WidgetActionPort({
      authorize: (_caller: WidgetActionCaller): boolean => false,
      boundProject: async (formId: string): Promise<string> => {
        if (disposed) { return '' }
        let projectId: string = await boundProject(context, formId)
        return disposed ? '' : projectId
      }
    })
  } catch { return null }
  let cleanup = (): void => {
    if (disposed) { return }
    disposed = true
    try { port.dispose() } catch {}
    try { callee.off(WIDGET_ACTION_CALL_METHOD) } catch {}
  }
  try {
    callee.on(WIDGET_ACTION_CALL_METHOD, (data: rpc.MessageSequence): rpc.Parcelable => {
      let reply = new WidgetActionReply()
      if (disposed) { return reply }
      try {
        let caller: WidgetActionCaller = {
          uid: rpc.IPCSkeleton.getCallingUid(),
          pid: rpc.IPCSkeleton.getCallingPid(),
          tokenId: rpc.IPCSkeleton.getCallingTokenId()
        }
        let text: string = data.readString()
        if (disposed) { return reply }
        port.receive(text, caller).catch((): void => {})
      } catch {}
      return reply
    })
  } catch {
    cleanup()
    return null
  }
  return cleanup
}
