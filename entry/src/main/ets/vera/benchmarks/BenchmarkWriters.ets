import { CodeRequestPipelines } from '../codewriter/routing/CodeRequestRouter'
import { promptCodeRequestPipelines } from '../codewriter/routing/implementations/DefaultCodeRequestRouter'
import { replacementProgramPipelines } from '../codewriter/routing/implementations/ReplacementProgramRouter'
import { installedTrainedModelPipelines } from '../codewriter/routing/implementations/InstalledTrainedModelRouter'

import { compactSectionPipelines } from '../codewriter/routing/implementations/CompactSectionRouter'

export function writerPipelines(composition: string): CodeRequestPipelines {
  switch (composition) {
    case 'compact-section': return compactSectionPipelines()
    case 'default': return promptCodeRequestPipelines(true)
    case 'replacement-program': return replacementProgramPipelines()
    case 'trained-model': return installedTrainedModelPipelines(true)
    default: throw new Error('Unsupported pipeline composition: ' + composition)
  }
}
