import { SCENE_GUIDE } from '../../../../agent/AgentScene'
import { repairPrompt } from '../../../../VeraRepair'
import { surfaceLanguage, worldLanguage, WORLD_COMPONENTS, SCENE_IN_PROGRAM, usesOnly } from '../ProgramLanguage'
import { copyInferenceMetrics } from '../../../CodeResponseMetadata'
import { ProgramRepairStage, ProgramRepairRequest, ProgramRepairResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
import { localMessages } from '../../../../LocalPrompt'
import { withSignatures } from '../../../../LocalSignatures'
import { extractVeraSource } from '../../SourceText'
import { collapseState, fillState } from '../../../../LocalPassthrough'
import { applyRepair } from '../../../../VeraRepair'

export class TrainedProgramRepairStage implements ProgramRepairStage {
  private requestsV2: boolean
  private adapters: string[]
  private unwrapSource: boolean
  constructor(requestsV2: boolean, adapters: string[], unwrapSource: boolean = false) {
    this.requestsV2 = requestsV2
    this.adapters = adapters
    this.unwrapSource = unwrapSource
  }
  async handle(request: ProgramRepairRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ProgramRepairResponse> {
    throwIfCancelled(cancellation)
    let useCollapse = this.requestsV2 && request.editContext !== null && request.editContext.plain
    let input = new ProgramRepairRequest(request.maxOutputTokens, request.thinking)
    input.scenario = request.scenario
    input.attempt = request.attempt
    input.language = request.language
    input.languageStyle = request.languageStyle
    input.editContext = request.editContext
    input.guide = request.guide
    input.source = request.source
    input.prompt = request.prompt
    input.problem = request.problem
    input.sampling = request.sampling
    if (useCollapse) { input.source = collapseState(request.source) }
    let editContext = input.editContext
    let system = input.languageStyle === 'edit' && editContext !== null ? (editContext.plain ? editContext.language :
      (editContext.world ? (usesOnly(editContext.source, WORLD_COMPONENTS) ? worldLanguage(editContext.language, editContext.worldGuide) : editContext.language + '\n\n' + editContext.worldGuide) :
      (editContext.game ? surfaceLanguage(editContext.language, editContext.guide) : editContext.language + SCENE_GUIDE + SCENE_IN_PROGRAM))) :
      (input.languageStyle === 'surface' ? surfaceLanguage(input.language, input.guide) :
      (input.languageStyle === 'scene' ? input.language + SCENE_GUIDE + SCENE_IN_PROGRAM : input.language))
    let user = 'The program:\n' + input.source + '\n\n' + repairPrompt('Request: ' + input.prompt, input.problem, true, input.source)

    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.temperature = request.sampling.temperature
    options.grammar = request.sampling.grammar
    options.topP = request.sampling.topP
    options.seed = request.sampling.seed
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let language = request.editContext !== null ? request.editContext.language : request.language
    prefix.messages = localMessages(prefix.messages, language.length > 0 ? [language] : [])
    if (this.requestsV2) { prefix.messages = withSignatures(prefix.messages) }
    options.thinking = false
    options.modelAdapter = this.adapters.indexOf('repair') >= 0 ? 'repair' : ''
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramRepairResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'local-trained-production-program-repair-v1'
    result.metadata.outputContract = 'program-edits-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    if (useCollapse && result.text !== null && result.text.trim().length > 0 && !result.text.trim().startsWith('<cannot>')) {
      let applied = applyRepair(input.source, result.text)
      // Preserve an unapplicable edit as a failure, never apply it to the canonical source.
      result.text = applied.source.length > 0 ? fillState(applied.source) : ''
      result.applicationError = applied.error
      result.editsApplied = applied.edits
      result.format = 'program'
      result.metadata.outputContract = 'whole-program-v1'
    }
    return result
  }
}
