/** Application boundary policies, separate from routing behavior and pipeline selection. */
import { CodeRequest, CodeResponse, CodeRequestHandler, CodeRequestPipelines, CodeRequestRouter } from './routing/CodeRequestRouter'
import { InferenceServer, InferenceExecutionError } from './inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../OperationCancellation'
import { promptCodeRequestPipelines } from './routing/implementations/DefaultCodeRequestRouter'
import { emptyCodeResponse } from './EmptyCodeResponse'

export function createApplicationCodeRequestHandler(server: InferenceServer, cancellation?: OperationCancellation, id: string = 'cloud-code-v1',
    pipelines: CodeRequestPipelines = promptCodeRequestPipelines(true)): CodeRequestHandler {
  let handler = createCodeRequestHandler(id, server, cancellation, true, pipelines)
  return async <R extends CodeResponse>(request: CodeRequest<R>): Promise<R> => {
    try { return await handler(request) } catch (e) {
      throwIfCancelled(cancellation)
      if (!(e instanceof InferenceExecutionError)) { throw (e as Error) }
      console.warn('VERA-TEMPLATE-CONTENT failed: ' + (e as Error).message)
      return emptyCodeResponse(request)
    }
  }
}

/** Existing caller policy: validation and provenance. The router returns pipeline output unchanged. */
export function createCodeRequestHandler(id: string, server: InferenceServer, cancellation?: OperationCancellation,
    unwrapSource: boolean = false, pipelines: CodeRequestPipelines = promptCodeRequestPipelines(unwrapSource)): CodeRequestHandler {
  let router = new CodeRequestRouter(server, pipelines, cancellation)
  return async <R extends CodeResponse>(request: CodeRequest<R>): Promise<R> => {
    let answer = await router.handleCodeRequest(request)
    answer.metadata.provider = id
    return answer
  }
}
