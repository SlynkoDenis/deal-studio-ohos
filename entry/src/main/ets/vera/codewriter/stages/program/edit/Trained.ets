import { SCENE_GUIDE } from '../../../../agent/AgentScene'
import { surfaceLanguage, worldLanguage, WORLD_COMPONENTS, SCENE_IN_PROGRAM, usesOnly } from '../ProgramLanguage'
import { copyInferenceMetrics } from '../../../CodeResponseMetadata'
import { ProgramEditStage, ProgramEditRequest, ProgramEditResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
import { localMessages } from '../../../../LocalPrompt'
import { withSignatures } from '../../../../LocalSignatures'
import { extractVeraSource } from '../../SourceText'
import { collapseState, fillState, PASSTHROUGH_RULE } from '../../../../LocalPassthrough'
import { applyRepair } from '../../../../VeraRepair'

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

export class TrainedProgramEditStage implements ProgramEditStage {
  private requestsV2: boolean
  private adapters: string[]
  private unwrapSource: boolean
  constructor(requestsV2: boolean, adapters: string[], unwrapSource: boolean = false) {
    this.requestsV2 = requestsV2
    this.adapters = adapters
    this.unwrapSource = unwrapSource
  }
  async handle(request: ProgramEditRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ProgramEditResponse> {
    throwIfCancelled(cancellation)
    let useCollapse = this.requestsV2 && request.plain
    let input = new ProgramEditRequest(request.maxOutputTokens, request.thinking)
    input.scenario = request.scenario
    input.attempt = request.attempt
    input.language = request.language
    input.guide = request.guide
    input.worldGuide = request.worldGuide
    input.source = request.source
    input.prompt = request.prompt
    input.change = request.change
    input.game = request.game
    input.world = request.world
    input.plain = request.plain
    input.sampling = request.sampling
    if (useCollapse) { input.source = collapseState(request.source) }
    let system = input.plain ? input.language :
      (input.world ? (usesOnly(input.source, WORLD_COMPONENTS) ? worldLanguage(input.language, input.worldGuide) : input.language + '\n\n' + input.worldGuide) :
      (input.game ? surfaceLanguage(input.language, input.guide) : input.language + SCENE_GUIDE + SCENE_IN_PROGRAM))
    let user = 'The program:\n' + input.source + '\n\nIt was made for: ' + input.prompt + '\n\nThe change asked for now: ' + input.change +
      '\n\n' + CHANGE_RULES

    if (useCollapse) {
      user = user.replace('A new field of AppState is added to the class, to init() and to every object literal that builds an AppState.', PASSTHROUGH_RULE)
    }
    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.temperature = request.sampling.temperature
    options.grammar = request.sampling.grammar
    options.topP = request.sampling.topP
    options.seed = request.sampling.seed
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let language = request.language
    prefix.messages = localMessages(prefix.messages, language.length > 0 ? [language] : [])
    if (this.requestsV2) { prefix.messages = withSignatures(prefix.messages) }
    options.thinking = false
    options.modelAdapter = this.adapters.indexOf('refine') >= 0 ? 'refine' : ''
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ProgramEditResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'local-trained-production-surface-edit-v1'
    result.metadata.outputContract = 'program-edits-or-program-v1'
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
