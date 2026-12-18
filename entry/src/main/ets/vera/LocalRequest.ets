/**
 * A request's messages as the model on the phone is sent them: the language cut out of the system prompt (LocalPrompt.ets),
 * and, for a release trained on data/v2's requests (LocalModelRelease.requestsV2), the signatures it may need
 * (LocalSignatures.ets). LocalModel.ets and the host harness ask through it, so the host asks what the phone asks. Pure.
 */

import { localMessages, describeRequest } from './LocalPrompt'
import { withSignatures } from './LocalSignatures'
import { LOCAL_MODEL } from './LocalModelConfig'

export function localRequest(messages: Record<string, Object>[], requestsV2: boolean): Record<string, Object>[] {
  let cut = localMessages(messages)
  return requestsV2 ? withSignatures(cut) : cut
}

/** A single-turn app request after the on-device model's prompt adaptation. */
export class PreparedLocalRequest {
  system: string = ''
  user: string = ''
  adapter: string = ''
}

/** Select the trained LoRA adapter by the app request kind. */
export function selectLocalAdapter(system: string, user: string): string {
  let turn = describeRequest(system, user).turn
  for (let a of LOCAL_MODEL.adapters) {
    if (a.name === turn) { return a.name }
  }
  return ''
}

/** Prepare a system/user request before it is handed to Dealer (managed app business logic). */
export function prepareLocalRequest(system: string, user: string, requestsV2: boolean = LOCAL_MODEL.requestsV2): PreparedLocalRequest {
  let messages: Record<string, Object>[] = []
  if (system.length > 0) {
    let sys: Record<string, Object> = {}
    sys['role'] = 'system'
    sys['content'] = system
    messages.push(sys)
  }
  let usr: Record<string, Object> = {}
  usr['role'] = 'user'
  usr['content'] = user
  messages.push(usr)
  let prepared = localRequest(messages, requestsV2)
  let out = new PreparedLocalRequest()
  let contentOf = (m: Record<string, Object>): string => {
    let v = m['content']
    return typeof v === 'string' ? v as string : ''
  }
  out.system = prepared.length > 1 && prepared[0]['role'] === 'system' ? contentOf(prepared[0]) : system
  out.user = contentOf(prepared[prepared.length - 1])
  out.adapter = selectLocalAdapter(system, user)
  return out
}
