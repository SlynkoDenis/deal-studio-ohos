import { CodeWritingStages } from '../CodeRequestRouter'
import { promptCodeWritingStages } from './DefaultCodeRequestRouter'
import { CompactSectionInitialStage } from '../../stages/section/initial/Compact'
import { CompactSectionEditStage } from '../../stages/section/edit/Compact'
import { CompactSectionRewriteStage } from '../../stages/section/rewrite/Compact'

/** Illustration-only benchmark writer for a small context window.
 * Not a production-quality replacement; the default router is unchanged. */
export function compactSectionStages(): CodeWritingStages {
  let stages = promptCodeWritingStages(true)
  stages.sectionInitial = new CompactSectionInitialStage()
  stages.sectionEdit = new CompactSectionEditStage()
  stages.sectionRewrite = new CompactSectionRewriteStage()
  return stages
}
