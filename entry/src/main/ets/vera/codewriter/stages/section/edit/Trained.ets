import { SEARCH_MARK, SPLIT_MARK, REPLACE_MARK } from '../../../../VeraRepair'
import { SECTION_CONTRACT, phoneRule, foundTargets, KEPT_HEADER, GONE_HEADER } from '../SectionRules'
import { ASK_RULE } from '../../../../VeraAsk'
import { isScene } from '../../../../VeraCompose'
import { SCENE_GUIDE } from '../../../../agent/AgentScene'
import { APP_CONTRACT, appContext, appPresentation } from '../../../../agent/AgentAppContract'
import { copyInferenceMetrics } from '../../../CodeResponseMetadata'
import { SectionEditStage, SectionEditRequest, SectionEditResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
import { localMessages } from '../../../../LocalPrompt'
import { withSignatures } from '../../../../LocalSignatures'
import { extractVeraSource } from '../../SourceText'

const SECTION_EDIT_RULES: string = 'Mend your section by edits, not by writing it again. Write one block per change:\n' +
  SEARCH_MARK + '\n' +
  'lines copied exactly from your section above\n' +
  SPLIT_MARK + '\n' +
  'the lines that replace them\n' +
  REPLACE_MARK + '\n' +
  'Each SEARCH part must match exactly one place in your section -- not in the program so far -- so copy whole lines, with ' +
  'enough of them to be unique; to add a function or a field, replace a nearby line with itself and the new lines. Fix what ' +
  'failed and anything else that would fail the same way. Write nothing outside the blocks, except <cannot need="...">...' +
  '</cannot> for a need this phone cannot do.'

export class TrainedSectionEditStage implements SectionEditStage {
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
  async handle(request: SectionEditRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<SectionEditResponse> {
    throwIfCancelled(cancellation)
    let section = request.section
    let phone = foundTargets(section.phone).length > 0 ? section.phone : ''
    let kept = section.kept
    let scene = section.needs.some((need: string): boolean => isScene(need))
    let system = section.language + (section.appPlan === null ? SECTION_CONTRACT : APP_CONTRACT + appPresentation(section.appPlan!)) +
      phoneRule(phone, kept.length > 0) + ASK_RULE + (scene ? SCENE_GUIDE : '')
    let user = 'Request: ' + section.prompt + '\n\nThe section must do:\n- ' + section.needs.join('\n- ') +
      (section.inputs.length > 0 ? '\n\nThe person sets these on the screen and nothing else uses them yet; the section uses them:\n- ' +
        section.inputs.join('\n- ') : '') +
      (section.parts.length > 0 ? '\n\nThe program already has these: use them, do not make your own:\n- ' + section.parts.join('\n- ') +
        '\n\nNothing they show is shown again: no second list, total, chart, Remove last or Start over button. While what the section ' +
        'works from is still empty, it shows one plain line saying what will appear and when, never a ui.EmptyState: the list above ' +
        'already has one (two empty states one under the other read as a broken screen).' : '') +
      (section.facts.length > 0 ? '\n\nFixed numbers the app uses:\n- ' + section.facts.join('\n- ') : '') +
      (phone.length > 0 ? '\n\nPhone functions found (' + (kept.length > 0 ? 'with those below, ' : '') +
        'the only targets the section may call):\n' + phone : '') +
      (kept.length > 0 ? '\n\n' + KEPT_HEADER + ' (it may go on calling them, with the parameters it passes now):\n- ' +
        kept.join('\n- ') : '') +
      (section.gone.length > 0 ? '\n\n' + GONE_HEADER + ' (take these calls out, and what only they did):\n- ' +
        section.gone.join('\n- ') : '') +
      (section.appPlan !== null ? appContext(section.appPlan!) :
        (section.whole ? '\n\nThe program has nothing yet but its header: your section is the whole screen, everything the request ' +
          'asks for. It may push several ui.Section(...) in its view.' : '')) +
      (section.previous.length > 0 ? '\n\nThe section as it is now. Change it as the section must do above, and keep everything ' +
        'else it does, its look and the names and types of its fields; write the whole section again, changed, in the same form:\n' +
        section.previous : '') +
      '\n\nThe program so far, which the section joins (do not repeat it):\n' + section.program
    user += '\n\nYour section:\n' + request.previous + '\n\nIt failed:\n' + request.problem + '\n\n' + SECTION_EDIT_RULES
    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.observation.label = request.thinking ? 'A section of its own, thinking' : 'A section of its own'
    let language = request.section.language
    prefix.messages = localMessages(prefix.messages, language.length > 0 ? [language] : [], this.formOnly)
    if (this.requestsV2) { prefix.messages = withSignatures(prefix.messages) }
    options.thinking = false
    options.modelAdapter = this.adapters.indexOf('repair') >= 0 ? 'repair' : ''
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new SectionEditResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'local-trained-production-section-prompts-v1'
    result.metadata.outputContract = 'section-edits-or-section-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    return result
  }
}
