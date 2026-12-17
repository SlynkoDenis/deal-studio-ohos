import { extractVeraSource } from '../../SourceText'
import { surfaceLanguage, worldLanguage, WORLD_COMPONENTS, SCENE_IN_PROGRAM, usesOnly } from '../ProgramLanguage'
import { repairPrompt } from '../../../../VeraRepair'
import { SCENE_GUIDE } from '../../../../agent/AgentScene'
import { copyInferenceMetrics, ProgramRepairPipeline, ProgramRepairRequest, ProgramRepairResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'

/** Existing prompt implementation of ProgramRepairPipeline. Other implementations may use different stages. */
export class PromptProgramRepairPipeline implements ProgramRepairPipeline {
  private unwrapSource: boolean
  constructor(unwrapSource: boolean = false) { this.unwrapSource = unwrapSource }
  async handle(request: ProgramRepairRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ProgramRepairResponse> {
    throwIfCancelled(cancellation)
    let editContext = request.editContext
    let system = request.languageStyle === 'edit' && editContext !== null ? (editContext.plain ? editContext.language :
      (editContext.world ? (usesOnly(editContext.source, WORLD_COMPONENTS) ? worldLanguage(editContext.language, editContext.worldGuide) : editContext.language + '\n\n' + editContext.worldGuide) :
      (editContext.game ? surfaceLanguage(editContext.language, editContext.guide) : editContext.language + SCENE_GUIDE + SCENE_IN_PROGRAM))) :
      (request.languageStyle === 'surface' ? surfaceLanguage(request.language, request.guide) :
      (request.languageStyle === 'scene' ? request.language + SCENE_GUIDE + SCENE_IN_PROGRAM : request.language))
    let user = 'The program:\n' + request.source + '\n\n' + repairPrompt('Request: ' + request.prompt, request.problem, true, request.source)

    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.temperature = request.sampling.temperature
    options.grammar = request.sampling.grammar
    options.topP = request.sampling.topP
    options.seed = request.sampling.seed
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramRepairResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'production-program-repair-v1'
    result.metadata.outputContract = 'program-edits-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
