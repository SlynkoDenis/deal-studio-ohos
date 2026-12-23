import { LOCAL_MODEL } from '../../../LocalModelConfig'
import { trainedModelStages } from './TrainedModelRouter'
import { CodeWritingStages } from '../CodeRequestRouter'

export function installedTrainedModelStages(unwrapSource: boolean = false): CodeWritingStages {
  return trainedModelStages(LOCAL_MODEL.requestsV2, LOCAL_MODEL.adapters.map(a => a.name), unwrapSource, LOCAL_MODEL.formOnly)
}
