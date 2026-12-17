import { copyInferenceMetrics, ProgramInitialPipeline, ProgramInitialRequest, ProgramInitialResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
import { localMessages } from '../../../../LocalPrompt'
import { withSignatures } from '../../../../LocalSignatures'
import { extractVeraSource } from '../../SourceText'

export class TrainedProgramInitialPipeline implements ProgramInitialPipeline {
  private requestsV2: boolean
  private adapters: string[]
  private unwrapSource: boolean
  constructor(requestsV2: boolean, adapters: string[], unwrapSource: boolean = false) {
    this.requestsV2 = requestsV2
    this.adapters = adapters
    this.unwrapSource = unwrapSource
  }
  async handle(request: ProgramInitialRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ProgramInitialResponse> {
    throwIfCancelled(cancellation)
    let system = request.language
    let user = request.prompt
    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.temperature = request.sampling.temperature
    options.grammar = request.sampling.grammar
    options.topP = request.sampling.topP
    options.seed = request.sampling.seed
    prefix.messages = localMessages(prefix.messages, [])
    if (this.requestsV2) { prefix.messages = withSignatures(prefix.messages) }
    options.thinking = false
    options.modelAdapter = this.adapters.indexOf('first') >= 0 ? 'first' : ''
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramInitialResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'local-trained-program-initial-v1'
    result.metadata.outputContract = 'whole-program-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
