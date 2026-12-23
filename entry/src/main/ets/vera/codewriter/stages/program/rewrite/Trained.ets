import { copyInferenceMetrics } from '../../../CodeResponseMetadata'
import { ProgramRewriteStage, ProgramRewriteRequest, ProgramRewriteResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
import { localMessages } from '../../../../LocalPrompt'
import { withSignatures } from '../../../../LocalSignatures'
import { extractVeraSource } from '../../SourceText'

export class TrainedProgramRewriteStage implements ProgramRewriteStage {
  private requestsV2: boolean
  private adapters: string[]
  private unwrapSource: boolean
  constructor(requestsV2: boolean, adapters: string[], unwrapSource: boolean = false) {
    this.requestsV2 = requestsV2
    this.adapters = adapters
    this.unwrapSource = unwrapSource
  }
  async handle(request: ProgramRewriteRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ProgramRewriteResponse> {
    throwIfCancelled(cancellation)
    let system = request.language
    let user = 'The program:\n' + request.source + '\n\nIt was made for: ' + request.prompt + '\n\nThe change asked for now: ' + request.change +
      (request.phone.length > 0 ? '\n\nPhone functions found (the only targets the program may call besides those it calls):\n' + request.phone : '') +
      '\n\nEdits of this program could not make the change. Write the whole program again with the change made, and ' +
      'nothing else changed: keep every other behaviour, the look, and the names and types of the state fields that stay. Call ' +
      'only phone targets the program already calls or that are among the phone functions found. Answer with the whole program ' +
      'and nothing before or after it.'

    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let language = request.language
    prefix.messages = localMessages(prefix.messages, language.length > 0 ? [language] : [])
    if (this.requestsV2) { prefix.messages = withSignatures(prefix.messages) }
    options.thinking = false
    options.modelAdapter = this.adapters.indexOf('refine') >= 0 ? 'refine' : ''
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramRewriteResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'local-trained-production-program-rewrite-v1'
    result.metadata.outputContract = 'whole-program-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
