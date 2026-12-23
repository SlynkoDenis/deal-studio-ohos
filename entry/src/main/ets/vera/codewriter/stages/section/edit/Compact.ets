import { SECTION_CONTRACT, phoneRule, foundTargets, KEPT_HEADER, GONE_HEADER } from '../SectionRules'
import { ASK_RULE } from '../../../../VeraAsk'
import { isScene } from '../../../../VeraCompose'
import { SCENE_GUIDE } from '../../../../agent/AgentScene'
import { APP_CONTRACT, appContext, appPresentation } from '../../../../agent/AgentAppContract'
import { COMPACT_SECTION_RULES, compactCatalogue, compactSectionEligible } from '../CompactSectionRules'
import { SEARCH_MARK, SPLIT_MARK, REPLACE_MARK } from '../../../../VeraRepair'
import { copyInferenceMetrics } from '../../../CodeResponseMetadata'
import { SectionEditStage, SectionEditRequest, SectionEditResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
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

/** Compact section-edit pipeline: compact contract plus the same edit-by-blocks rules. */
export class CompactSectionEditStage implements SectionEditStage {
  async handle(request: SectionEditRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<SectionEditResponse> {
    throwIfCancelled(cancellation)
    let compact = compactSectionEligible(request.section)
    let section = request.section
    let phone = foundTargets(section.phone).length > 0 ? section.phone : ''
    let kept = section.kept
    let scene = section.needs.some((need: string): boolean => isScene(need))
    let system = compact ? COMPACT_SECTION_RULES + '\nUI signatures:\n' + compactCatalogue() :
      section.language + (section.appPlan === null ? SECTION_CONTRACT : APP_CONTRACT + appPresentation(section.appPlan!)) +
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
    let options = new InferenceOptions(compact ? Math.min(request.maxOutputTokens, 2000) : request.maxOutputTokens, request.thinking)
    options.observation.label = request.thinking ? 'A compact section edit, thinking' : 'A compact section edit'
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let answer = new SectionEditResponse()
    answer.text = suffix.text
    answer.finishReason = suffix.finishReason
    copyInferenceMetrics(answer.metadata, suffix)
    answer.metadata.template = compact ? 'compact-section-edit-v1' : 'production-section-prompts-v1'
    answer.metadata.outputContract = 'section-edits-or-section-v1'
    if (answer.text !== null) { answer.text = extractVeraSource(answer.text) }
    return answer
  }
}
