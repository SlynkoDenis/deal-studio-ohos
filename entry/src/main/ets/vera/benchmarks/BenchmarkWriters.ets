import { CodeWritingStages } from '../codewriter/routing/CodeRequestRouter'
import { promptCodeWritingStages } from '../codewriter/routing/implementations/DefaultCodeRequestRouter'
import { installedTrainedModelStages } from '../codewriter/routing/implementations/InstalledTrainedModelRouter'
import { compactSectionStages } from '../codewriter/routing/implementations/CompactSectionRouter'

export function writerStages(composition: string): CodeWritingStages {
  switch (composition) {
    case 'compact-section': return compactSectionStages()
    case 'default': return promptCodeWritingStages(true)
    case 'trained-model': return installedTrainedModelStages(true)
    default: throw new Error('Unsupported pipeline composition: ' + composition)
  }
}
