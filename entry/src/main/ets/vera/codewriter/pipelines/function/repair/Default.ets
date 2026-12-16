import { extractVeraSource } from '../../SourceText'
import { SYSTEM_PROMPT, SYSTEM_PROMPT_SDK, usesSdk, describeHoles, parseFunctionHoleResponse } from '../FunctionBodyFormat'
import { copyInferenceMetrics, FunctionBodiesRepairPipeline, FunctionBodiesRepairRequest, FunctionBodiesRepairResponse } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, inferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'

/** Existing prompt implementation of FunctionBodiesRepairPipeline. Other implementations may use different stages. */
export class PromptFunctionBodiesRepairPipeline implements FunctionBodiesRepairPipeline {
  private unwrapSource: boolean
  constructor(unwrapSource: boolean = false) { this.unwrapSource = unwrapSource }
  async handle(request: FunctionBodiesRepairRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<FunctionBodiesRepairResponse> {
    throwIfCancelled(cancellation)
    let holes = request.functionHoles
    let system = usesSdk(holes.holes) ? SYSTEM_PROMPT_SDK : SYSTEM_PROMPT
    let sdk = usesSdk(holes.holes) && holes.sdkContext.length > 0 ? '\n\nSDK functions found for this request (use only these):\n' + holes.sdkContext : ''
    let user: string
    if (holes.attempt === 0) {
      user = 'Functions to write:\n' + describeHoles(holes.holes) + sdk + '\n\nRequest: ' + holes.requirement
    } else {
      let previous: string[] = []
      for (let hole of holes.holes) {
        let body = holes.previous.get(hole.key)
        if (body !== undefined) { previous.push('"' + hole.key + '": ' + JSON.stringify(body)) }
      }
      let report: string[] = []
      for (let e of holes.errors) { report.push('{"hole": "' + e.hole + '", "message": ' + JSON.stringify(e.message) + '}') }
      user = 'These functions did not compile. Write them again, only these keys.\n' +
        describeHoles(holes.holes) + sdk + '\n\nYour previous bodies: {' + previous.join(', ') + '}\nCompiler errors: [' + report.join(', ') +
        ']\n\nRequest: ' + holes.requirement
    }
    let prefix = inferencePrompt(system, user)
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    options.observation.label = 'Function bodies for the blocks'
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new FunctionBodiesRepairResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'production-hole-v1'
    result.metadata.outputContract = 'hole-bodies-json-v1'
    if (this.unwrapSource && result.text !== null) { result.text = extractVeraSource(result.text) }
    result.holeBodies = result.text === null ? null : parseFunctionHoleResponse(result.text, request.functionHoles.holes)
    return result
  }
}
