import { CloudChatCompletions, CloudThinkingDialect } from '../CloudChatCompletions'
import { localChat } from '../LocalModel'
import { OperationController } from '../OperationCancellation'
import { cloudCompletionSettings, settings } from '../SettingsStore'
import { InferenceOptions, InferencePrompt, InferenceSuffix } from '../codewriter/inference/InferenceServer'

// TODO(dslynko): rework
/** One-shot buffered request to LLM setup via application global settings. */
export async function completeLlmRequest(prompt: InferencePrompt, options: InferenceOptions,
    localDeadlineMs: number, cloudReadTimeoutMs: number, cloudThinking: CloudThinkingDialect): Promise<string | null> {
  try {
    if (settings.useLocalModel()) {
      let answer = await completeLocalWithin(prompt, options, localDeadlineMs)
      return answer.text
    }
    let client = new CloudChatCompletions(cloudCompletionSettings(5000, cloudReadTimeoutMs, cloudThinking))
    let answer = await client.completeBuffered(prompt, options)
    return answer.text
  } catch (_e) {
    return null
  }
}

/** A local deadline includes time in the queue, not just model execution. */
async function completeLocalWithin(prompt: InferencePrompt, options: InferenceOptions, ms: number): Promise<InferenceSuffix> {
  let controller = new OperationController()
  let timer = -1
  let late = new Promise<InferenceSuffix>((_resolve, reject) => {
    timer = setTimeout((): void => {
      reject(new Error('The on-device model did not answer in ' + Math.round(ms / 1000).toString() + ' s'))
      controller.cancel()
    }, ms)
  })
  let payload: Record<string, Object> = {
    'messages': prompt.messages, 'temperature': options.temperature, 'max_tokens': options.maxOutputTokens
  }
  try {
    return await Promise.race([localChat(payload, (_piece: string): void => {}, controller), late])
  } finally {
    clearTimeout(timer)
  }
}
