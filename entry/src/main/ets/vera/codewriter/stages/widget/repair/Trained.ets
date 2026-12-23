import { CARD_KINDS, widgetRefinementPrompt, widgetRepairNote } from '../../../../VeraWidgetRefine'
import { languageWith } from '../../CatalogueLanguage'
import { copyInferenceMetrics } from '../../../CodeResponseMetadata'
import { WidgetRepairStage, WidgetRepairRequest, WidgetRepairResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
import { localMessages } from '../../../../LocalPrompt'
import { withSignatures } from '../../../../LocalSignatures'
import { extractVeraSource } from '../../SourceText'

export class TrainedWidgetRepairStage implements WidgetRepairStage {
  private requestsV2: boolean
  private adapters: string[]
  private unwrapSource: boolean
  private formOnly: boolean
  constructor(requestsV2: boolean, adapters: string[], unwrapSource: boolean = false, formOnly: boolean = false) {
    this.requestsV2 = requestsV2
    this.adapters = adapters
    this.unwrapSource = unwrapSource
    this.formOnly = formOnly
  }
  async handle(request: WidgetRepairRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<WidgetRepairResponse> {
    throwIfCancelled(cancellation)
    let system = languageWith(request.language, CARD_KINDS, widgetRefinementPrompt(false))
    let user = 'The program:\n' + request.source + '\n\nIt was made for: ' + request.prompt + '\n\nThe home-screen widget should show: ' + request.change
    user += '\n\nYour previous answer:\n' + request.previous + '\n\nIt does not work: ' + widgetRepairNote(request.problem) + '\nWrite the widget again.'

    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let language = request.language
    prefix.messages = localMessages(prefix.messages, language.length > 0 ? [language] : [], this.formOnly)
    if (this.requestsV2) { prefix.messages = withSignatures(prefix.messages) }
    options.thinking = false
    options.modelAdapter = this.adapters.indexOf('repair') >= 0 ? 'repair' : ''
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new WidgetRepairResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'local-trained-production-widget-v1'
    result.metadata.outputContract = 'widget-declarations-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
