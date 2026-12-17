import { extractVeraSource } from '../../SourceText'
import { surfaceLanguage, worldLanguage } from '../ProgramLanguage'
import { copyInferenceMetrics, SurfacePipeline, SurfaceRequest, SurfaceResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'

/** Existing prompt implementation of SurfacePipeline. Other implementations may use different stages. */
export class PromptSurfacePipeline implements SurfacePipeline {
  private unwrapSource: boolean
  constructor(unwrapSource: boolean = false) { this.unwrapSource = unwrapSource }
  async handle(request: SurfaceRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<SurfaceResponse> {
    throwIfCancelled(cancellation)
    let system = request.world ? worldLanguage(request.language, request.worldGuide) : surfaceLanguage(request.language, request.guide)
    let design = request.design.length > 0 ? request.design : 'None given: design the scene yourself from the request.'
    let moves = !request.world || request.travel === 'none' ? '' : request.travel === 'self' ? '\nSomething in it travels by itself (scene.path or scene.wander).' :
      request.travel === 'steered' ? '\nThe person steers something in it (scene.player).' :
      '\nSomething in it travels by itself (scene.path or scene.wander), and the person steers something (scene.player).'
    let user = 'Request: ' + request.prompt + '\n\nDesign (' + request.title + '):\n' + design + moves +
      '\n\nWrite the complete program for it on one ' + (request.world ? 'ui.World' : 'ui.Surface') + '. Output the source only.'

    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new SurfaceResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'production-surface-v1'
    result.metadata.outputContract = 'whole-program-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
