import { copyInferenceMetrics, ProgramRepairPipeline, ProgramRepairRequest, ProgramRepairResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
import { repairPrompt } from '../../../../VeraRepair'

/** Repair by whole replacement, preserving the historical native repair instruction. */
export class ReplacementProgramRepairPipeline implements ProgramRepairPipeline {
  async handle(request: ProgramRepairRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ProgramRepairResponse> {
    throwIfCancelled(cancellation)
    let user = repairPrompt(request.prompt, request.problem, false, request.source)
    let prefix = inferencePrompt(request.language, user)
    if (request.source.length > 0) {
      let system: Record<string, Object> = { 'role': 'system', 'content': request.language }
      let assistant: Record<string, Object> = { 'role': 'assistant', 'content': request.source }
      let userMessage: Record<string, Object> = { 'role': 'user', 'content': 'Refine the program above: ' + user }
      prefix.messages = [system, assistant, userMessage]
    }
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.temperature = request.sampling.temperature
    options.grammar = request.sampling.grammar
    options.topP = request.sampling.topP
    options.seed = request.sampling.seed
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramRepairResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'production-native-program-v1'
    result.metadata.outputContract = 'whole-program-v1'
    result.format = 'program'
    return result
  }
}
