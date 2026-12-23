import { CodeWritingStages } from '../CodeRequestRouter'
import { TrainedSectionInitialStage } from '../../stages/section/initial/Trained'
import { TrainedSectionEditStage } from '../../stages/section/edit/Trained'
import { TrainedSectionRewriteStage } from '../../stages/section/rewrite/Trained'
import { TrainedFunctionBodiesStage } from '../../stages/function/bodies/Trained'
import { TrainedFunctionBodiesRepairStage } from '../../stages/function/repair/Trained'
import { TrainedSurfaceStage } from '../../stages/program/surface/Trained'
import { TrainedProgramRewriteStage } from '../../stages/program/rewrite/Trained'
import { TrainedWidgetInitialStage } from '../../stages/widget/initial/Trained'
import { TrainedWidgetRepairStage } from '../../stages/widget/repair/Trained'
import { TrainedProgramEditStage } from '../../stages/program/edit/Trained'
import { TrainedProgramRepairStage } from '../../stages/program/repair/Trained'

/** `formOnly`: section, app and widget writers send the answer's form alone (LocalPrompt.localForm). */
export function trainedModelStages(requestsV2: boolean, adapters: string[], unwrapSource: boolean = false,
    formOnly: boolean = false): CodeWritingStages {
  let stages = new CodeWritingStages()
  stages.sectionInitial = new TrainedSectionInitialStage(requestsV2, adapters, unwrapSource, formOnly)
  stages.sectionEdit = new TrainedSectionEditStage(requestsV2, adapters, unwrapSource, formOnly)
  stages.sectionRewrite = new TrainedSectionRewriteStage(requestsV2, adapters, unwrapSource, formOnly)
  stages.functionBodies = new TrainedFunctionBodiesStage(requestsV2, adapters, unwrapSource)
  stages.functionBodiesRepair = new TrainedFunctionBodiesRepairStage(requestsV2, adapters, unwrapSource)
  stages.surface = new TrainedSurfaceStage(requestsV2, adapters, unwrapSource)
  stages.programRewrite = new TrainedProgramRewriteStage(requestsV2, adapters, unwrapSource)
  stages.widgetInitial = new TrainedWidgetInitialStage(requestsV2, adapters, unwrapSource, formOnly)
  stages.widgetRepair = new TrainedWidgetRepairStage(requestsV2, adapters, unwrapSource, formOnly)
  stages.programEdit = new TrainedProgramEditStage(requestsV2, adapters, unwrapSource)
  stages.programRepair = new TrainedProgramRepairStage(requestsV2, adapters, unwrapSource)
  return stages
}
