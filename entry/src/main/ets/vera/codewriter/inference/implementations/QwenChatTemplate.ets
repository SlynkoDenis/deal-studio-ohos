import { InferencePrompt, InferenceOptions, InferenceUnsupportedError, validateInferencePrompt } from '../InferenceServer'

/** Model serialization only. The pipeline's messages, wording and continuation are never rewritten. */
export function qwenChatTemplate(prompt: InferencePrompt, _options: InferenceOptions): string {
  validateInferencePrompt(prompt)
  let text = ''
  for (let message of prompt.messages) {
    let role = message['role']
    if ((role !== 'system' && role !== 'user' && role !== 'assistant') ||
        typeof message['content'] !== 'string' || Object.keys(message).some((key: string): boolean => key !== 'role' && key !== 'content')) {
      throw new InferenceUnsupportedError('Configured Qwen template supports text system/user/assistant messages only')
    }
    text += '<|im_start|>' + role + '\n' + message['content'] + '\n<|im_end|>\n'
  }
  return text + '<|im_start|>assistant\n' + (prompt.assistantPrefill ?? '')
}
