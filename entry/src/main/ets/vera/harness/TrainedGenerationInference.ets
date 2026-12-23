import { InferenceServer, InferencePrompt, InferenceOptions, InferenceSuffix, copyInferenceOptions } from '../codewriter/inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../OperationCancellation'
import { LocalModelRelease } from '../LocalModelConfig'
import { localRequest } from '../LocalRequest'
import { describeRequest } from '../LocalPrompt'

/** Prepares conversational calls for the VERA-trained release, independent of where it runs. */
export class TrainedGenerationInference implements InferenceServer {
  private readonly executor: InferenceServer
  private readonly languages: string[]
  private readonly requestsV2: boolean
  private readonly adapters: string[]
  private readonly searchNote: string

  constructor(executor: InferenceServer, language: string, release: LocalModelRelease, searchNote: string = '') {
    this.executor = executor
    this.languages = language.length > 0 ? [language] : []
    this.requestsV2 = release.requestsV2
    this.adapters = release.adapters.map(a => a.name)
    this.searchNote = searchNote
  }

  complete(prompt: InferencePrompt, options: InferenceOptions, cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    throwIfCancelled(cancellation)
    let prepared = new InferencePrompt()
    prepared.messages = localRequest(prompt.messages, this.requestsV2, false, this.languages)
    prepared.assistantPrefill = prompt.assistantPrefill
    let execution = copyInferenceOptions(options)
    execution.thinking = false
    let system = '', user = ''
    for (let message of prepared.messages) {
      let content = message['content']
      if (typeof content !== 'string') { continue }
      if (message['role'] === 'system') { system = content as string }
      if (message['role'] === 'user') { user = content as string }
    }
    let adapter = describeRequest(system, user).turn
    execution.modelAdapter = this.adapters.indexOf(adapter) >= 0 ? adapter : ''
    // Add search guidance after trimming and signature selection, without changing the saved prompt.
    if (this.searchNote.length > 0 && prepared.messages.length > 0) {
      let first = prepared.messages[0]
      let content = first['content']
      if (first['role'] === 'system' && typeof content === 'string') {
        let withSearch: Record<string, Object> = {}
        for (let key of Object.keys(first)) { withSearch[key] = first[key] }
        withSearch['content'] = this.searchNote + (content as string)
        prepared.messages = prepared.messages.slice()
        prepared.messages[0] = withSearch
      }
    }
    return this.executor.complete(prepared, execution, cancellation)
  }
}
