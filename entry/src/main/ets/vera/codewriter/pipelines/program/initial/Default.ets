import { extractVeraSource } from '../../SourceText'
import { copyInferenceMetrics, ProgramInitialPipeline, ProgramInitialRequest, ProgramInitialResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'

export class PromptProgramInitialPipeline implements ProgramInitialPipeline {
  private unwrapSource: boolean
  constructor(unwrapSource: boolean = false) { this.unwrapSource = unwrapSource }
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
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramInitialResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'program-initial-v1'
    result.metadata.outputContract = 'whole-program-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
