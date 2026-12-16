import { CodeRequestPipelines, CodeRequestRouter } from '../CodeRequestRouter'
import { InferenceServer } from '../../inference/InferenceServer'
import { OperationCancellation } from '../../../OperationCancellation'
import { promptCodeRequestPipelines } from './DefaultCodeRequestRouter'
import { CompactSectionInitialPipeline } from '../../pipelines/section/initial/Compact'
import { CompactSectionEditPipeline } from '../../pipelines/section/edit/Compact'
import { CompactSectionRewritePipeline } from '../../pipelines/section/rewrite/Compact'

/** Illustration-only benchmark writer for a small context window.
 * Not a production-quality replacement; the default router is unchanged. */
export function compactSectionPipelines(): CodeRequestPipelines {
  let pipelines = promptCodeRequestPipelines(true)
  pipelines.sectionInitial = new CompactSectionInitialPipeline()
  pipelines.sectionEdit = new CompactSectionEditPipeline()
  pipelines.sectionRewrite = new CompactSectionRewritePipeline()
  return pipelines
}

export function createCompactSectionRouter(inference: InferenceServer,
    cancellation?: OperationCancellation): CodeRequestRouter {
  return new CodeRequestRouter(inference, compactSectionPipelines(), cancellation)
}
