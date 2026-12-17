import { InferenceServer } from '../../inference/InferenceServer'
import { OperationCancellation } from '../../../OperationCancellation'
import { CodeRequestRouter, CodeRequestPipelines } from '../CodeRequestRouter'
import { TrainedSectionInitialPipeline } from '../../pipelines/section/initial/Trained'
import { TrainedSectionEditPipeline } from '../../pipelines/section/edit/Trained'
import { TrainedSectionRewritePipeline } from '../../pipelines/section/rewrite/Trained'
import { TrainedFunctionBodiesPipeline } from '../../pipelines/function/bodies/Trained'
import { TrainedFunctionBodiesRepairPipeline } from '../../pipelines/function/repair/Trained'
import { TrainedSurfacePipeline } from '../../pipelines/program/surface/Trained'
import { TrainedProgramRewritePipeline } from '../../pipelines/program/rewrite/Trained'
import { TrainedWidgetInitialPipeline } from '../../pipelines/widget/initial/Trained'
import { TrainedWidgetRepairPipeline } from '../../pipelines/widget/repair/Trained'
import { TrainedConversationTurnPipeline } from '../../pipelines/conversation/turn/Trained'
import { TrainedProgramInitialPipeline } from '../../pipelines/program/initial/Trained'
import { TrainedProgramEditPipeline } from '../../pipelines/program/edit/Trained'
import { TrainedProgramRepairPipeline } from '../../pipelines/program/repair/Trained'
export function trainedModelPipelines(requestsV2: boolean, adapters: string[], unwrapSource: boolean = false): CodeRequestPipelines {
  let pipelines = new CodeRequestPipelines()
  pipelines.sectionInitial = new TrainedSectionInitialPipeline(requestsV2, adapters, unwrapSource)
  pipelines.sectionEdit = new TrainedSectionEditPipeline(requestsV2, adapters, unwrapSource)
  pipelines.sectionRewrite = new TrainedSectionRewritePipeline(requestsV2, adapters, unwrapSource)
  pipelines.functionBodies = new TrainedFunctionBodiesPipeline(requestsV2, adapters, unwrapSource)
  pipelines.functionBodiesRepair = new TrainedFunctionBodiesRepairPipeline(requestsV2, adapters, unwrapSource)
  pipelines.surface = new TrainedSurfacePipeline(requestsV2, adapters, unwrapSource)
  pipelines.programRewrite = new TrainedProgramRewritePipeline(requestsV2, adapters, unwrapSource)
  pipelines.widgetInitial = new TrainedWidgetInitialPipeline(requestsV2, adapters, unwrapSource)
  pipelines.widgetRepair = new TrainedWidgetRepairPipeline(requestsV2, adapters, unwrapSource)
  pipelines.conversationTurn = new TrainedConversationTurnPipeline(requestsV2, adapters)
  pipelines.programInitial = new TrainedProgramInitialPipeline(requestsV2, adapters, unwrapSource)
  pipelines.programEdit = new TrainedProgramEditPipeline(requestsV2, adapters, unwrapSource)
  pipelines.programRepair = new TrainedProgramRepairPipeline(requestsV2, adapters, unwrapSource)
  return pipelines
}

export function createTrainedModelRouter(inference: InferenceServer, requestsV2: boolean, adapters: string[],
    cancellation?: OperationCancellation, unwrapSource: boolean = false): CodeRequestRouter {
  return new CodeRequestRouter(inference, trainedModelPipelines(requestsV2, adapters, unwrapSource), cancellation)
}
