import { LOCAL_MODEL } from '../../../LocalModelConfig'
import { trainedModelPipelines } from './TrainedModelRouter'
import { CodeRequestPipelines } from '../CodeRequestRouter'

export function installedTrainedModelPipelines(unwrapSource: boolean = false): CodeRequestPipelines {
  return trainedModelPipelines(LOCAL_MODEL.requestsV2, LOCAL_MODEL.adapters.map(a => a.name), unwrapSource, LOCAL_MODEL.formOnly)
}
