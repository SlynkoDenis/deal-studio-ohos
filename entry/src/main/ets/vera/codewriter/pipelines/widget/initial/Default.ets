import { extractVeraSource } from '../../SourceText'
import { copyInferenceMetrics, WidgetRepairRequest, WidgetInitialRequest, WidgetInitialResponse, WidgetInitialPipeline } from '../../../routing/CodeRequestRouter'
import { languageWith } from '../../CatalogueLanguage'
import { CARD_KINDS, widgetRefinementPrompt } from '../../../../VeraWidgetRefine'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'

/** Existing prompt implementation of WidgetInitialPipeline. Other implementations may use different stages. */
export class PromptWidgetInitialPipeline implements WidgetInitialPipeline {
  private unwrapSource: boolean
  constructor(unwrapSource: boolean = false) { this.unwrapSource = unwrapSource }
  async handle(request: WidgetInitialRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<WidgetInitialResponse> {
    throwIfCancelled(cancellation)
    let system = languageWith(request.language, CARD_KINDS, widgetRefinementPrompt(false))
    let user = 'The program:\n' + request.source + '\n\nIt was made for: ' + request.prompt + '\n\nThe home-screen widget should show: ' + request.change

    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new WidgetInitialResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'production-widget-v1'
    result.metadata.outputContract = 'widget-declarations-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
