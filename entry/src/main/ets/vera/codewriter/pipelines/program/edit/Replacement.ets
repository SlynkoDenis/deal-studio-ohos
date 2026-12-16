import { copyInferenceMetrics, ProgramEditPipeline, ProgramEditRequest, ProgramEditResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'

/** Whole-program refinement. The workflow retains acceptance and state-compatibility checks. */
export class ReplacementProgramEditPipeline implements ProgramEditPipeline {
  async handle(request: ProgramEditRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ProgramEditResponse> {
    throwIfCancelled(cancellation)
    let prefix = inferencePrompt(request.language, request.change)
    if (request.source.length > 0) {
      let system: Record<string, Object> = { 'role': 'system', 'content': request.language }
      let assistant: Record<string, Object> = { 'role': 'assistant', 'content': request.source }
      let userMessage: Record<string, Object> = { 'role': 'user', 'content': 'Refine the program above: ' + request.change }
      prefix.messages = [system, assistant, userMessage]
    }
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.temperature = request.sampling.temperature
    options.grammar = request.sampling.grammar
    options.topP = request.sampling.topP
    options.seed = request.sampling.seed
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramEditResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'production-native-program-v1'
    result.metadata.outputContract = 'whole-program-v1'
    result.format = 'program'
    return result
  }
}
