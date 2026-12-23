import { CodeWritingStages } from '../CodeRequestRouter'
import { PromptSectionInitialStage } from '../../stages/section/initial/Default'
import { PromptSectionEditStage } from '../../stages/section/edit/Default'
import { PromptSectionRewriteStage } from '../../stages/section/rewrite/Default'
import { PromptFunctionBodiesStage } from '../../stages/function/bodies/Default'
import { PromptFunctionBodiesRepairStage } from '../../stages/function/repair/Default'
import { PromptProgramRepairStage } from '../../stages/program/repair/Default'
import { PromptSurfaceStage } from '../../stages/program/surface/Default'
import { PromptProgramEditStage } from '../../stages/program/edit/Default'
import { PromptProgramRewriteStage } from '../../stages/program/rewrite/Default'
import { PromptWidgetInitialStage } from '../../stages/widget/initial/Default'
import { PromptWidgetRepairStage } from '../../stages/widget/repair/Default'

/** Existing prompt implementations. This is wiring, not a second routing strategy. */
export function promptCodeWritingStages(unwrapSource: boolean = false): CodeWritingStages {
  let stages = new CodeWritingStages()
  stages.sectionInitial = new PromptSectionInitialStage(unwrapSource)
  stages.sectionEdit = new PromptSectionEditStage(unwrapSource)
  stages.sectionRewrite = new PromptSectionRewriteStage(unwrapSource)
  stages.functionBodies = new PromptFunctionBodiesStage(unwrapSource)
  stages.functionBodiesRepair = new PromptFunctionBodiesRepairStage(unwrapSource)
  stages.programRepair = new PromptProgramRepairStage(unwrapSource)
  stages.surface = new PromptSurfaceStage(unwrapSource)
  stages.programEdit = new PromptProgramEditStage(unwrapSource)
  stages.programRewrite = new PromptProgramRewriteStage(unwrapSource)
  stages.widgetInitial = new PromptWidgetInitialStage(unwrapSource)
  stages.widgetRepair = new PromptWidgetRepairStage(unwrapSource)
  return stages
}
