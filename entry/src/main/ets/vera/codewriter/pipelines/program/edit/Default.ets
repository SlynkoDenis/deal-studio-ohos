import { SCENE_GUIDE } from '../../../../agent/AgentScene'
import { extractVeraSource } from '../../SourceText'
import { copyInferenceMetrics, ProgramEditRequest, ProgramEditResponse, ProgramEditPipeline } from '../../../routing/CodeRequestRouter'
import { surfaceLanguage, worldLanguage, WORLD_COMPONENTS, SCENE_IN_PROGRAM, usesOnly } from '../ProgramLanguage'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'

const CHANGE_RULES: string = 'Make the change asked for, and nothing else: keep every other behaviour, the look, and the ' +
  'names and types of the state fields that stay. Answer with edits, not the whole program. Write one block per change:\n' +
  '<<<<<<< SEARCH\n' +
  'lines copied exactly from the program\n' +
  '=======\n' +
  'the lines that replace them\n' +
  '>>>>>>> REPLACE\n' +
  'Each SEARCH part must match exactly one place in the program: copy whole lines, with enough of them to be unique. ' +
  'A new field of AppState is added to the class, to init() and to every object literal that builds an AppState. ' +
  'Write nothing outside the blocks. Only when most of the program has to change, answer with the whole program instead. ' +
  'If the change cannot be made on this phone at all -- it needs a live camera picture, the person\'s location, a sound or ' +
  'notification while the app is closed, data the phone does not give the app -- answer only <cannot>one short sentence for ' +
  'the person, in plain words about their phone and its apps: what this app cannot do, and why, and what it does instead if ' +
  'anything; never mention the language, the program or code</cannot>, and change nothing. Never fake it.'

/** Existing prompt implementation of ProgramEditPipeline. Other implementations may use different stages. */
export class PromptProgramEditPipeline implements ProgramEditPipeline {
  private unwrapSource: boolean
  constructor(unwrapSource: boolean = false) { this.unwrapSource = unwrapSource }
  async handle(request: ProgramEditRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ProgramEditResponse> {
    throwIfCancelled(cancellation)
    let system = request.plain ? request.language :
      (request.world ? (usesOnly(request.source, WORLD_COMPONENTS) ? worldLanguage(request.language, request.worldGuide) : request.language + '\n\n' + request.worldGuide) :
      (request.game ? surfaceLanguage(request.language, request.guide) : request.language + SCENE_GUIDE + SCENE_IN_PROGRAM))
    let user = 'The program:\n' + request.source + '\n\nIt was made for: ' + request.prompt + '\n\nThe change asked for now: ' + request.change +
      '\n\n' + CHANGE_RULES

    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.temperature = request.sampling.temperature
    options.grammar = request.sampling.grammar
    options.topP = request.sampling.topP
    options.seed = request.sampling.seed
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramEditResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'production-surface-edit-v1'
    result.metadata.outputContract = 'program-edits-or-program-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
