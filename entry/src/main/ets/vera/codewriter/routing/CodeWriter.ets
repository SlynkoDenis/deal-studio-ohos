import { OperationCancellation } from '../../OperationCancellation'
import { createApplicationCodeRequestHandler } from '../CodeRequestHandlers'
import { installedTrainedModelPipelines } from './implementations/InstalledTrainedModelRouter'
import { InferenceExecutionError, InferenceOptions, InferencePrompt, InferenceServer, InferenceSuffix } from '../../harness/model/Inference'
import { InferenceResult, ModelGateway } from '../../harness/model/ModelGateway'
import { CodeRequestHandler } from './CodeRequestRouter'

/** Adapts the application gateway result policy to the codewriter router's throwing executor contract. */
class GatewayInferenceServer implements InferenceServer {
  private readonly gateway: ModelGateway
  private readonly local: boolean

  constructor(gateway: ModelGateway, local: boolean) {
    this.gateway = gateway
    this.local = local
  }

  async complete(prompt: InferencePrompt, options: InferenceOptions,
      cancellation?: OperationCancellation): Promise<InferenceSuffix> {
    let result: InferenceResult = this.local ? await this.gateway.complete(prompt, options, cancellation) :
      await this.gateway.completeCloud(prompt, options, cancellation)
    if (result.error !== undefined) { throw new InferenceExecutionError(result.error) }
    return result.suffix
  }
}

/** Codewriter entry: local trained pipelines when the phone answers, otherwise the cloud prompt pipelines. */
export function createCodeWriter(gateway: ModelGateway, cancellation: OperationCancellation | undefined): CodeRequestHandler {
  let local = gateway.usesLocal()
  let server = new GatewayInferenceServer(gateway, local)
  if (local) {
    return createApplicationCodeRequestHandler(server, cancellation, installedTrainedModelPipelines(true))
  }
  return createApplicationCodeRequestHandler(server, cancellation)
}
