import { InferenceServer } from '../../inference/InferenceServer'
import { CodeRequestRouter, CodeRequestPipelines } from '../CodeRequestRouter'
import { OperationCancellation } from '../../../OperationCancellation'
import { PromptProgramInitialPipeline } from '../../pipelines/program/initial/Default'
import { ReplacementProgramEditPipeline } from '../../pipelines/program/edit/Replacement'
import { ReplacementProgramRepairPipeline } from '../../pipelines/program/repair/Replacement'

/** Composition only: exact supplied server, no fallback and no unsupported-slot substitution. */
export function replacementProgramPipelines(): CodeRequestPipelines {
  let pipelines = new CodeRequestPipelines()
  pipelines.programInitial = new PromptProgramInitialPipeline()
  pipelines.programEdit = new ReplacementProgramEditPipeline()
  pipelines.programRepair = new ReplacementProgramRepairPipeline()
  return pipelines
}

export function createReplacementProgramRouter(inference: InferenceServer,
    cancellation?: OperationCancellation): CodeRequestRouter {
  return new CodeRequestRouter(inference, replacementProgramPipelines(), cancellation)
}
