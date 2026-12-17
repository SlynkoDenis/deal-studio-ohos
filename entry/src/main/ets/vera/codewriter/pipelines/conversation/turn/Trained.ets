import { copyInferenceMetrics, ConversationTurnPipeline, ConversationTurnRequest, ConversationTurnResponse, ConversationToolCall } from '../../../routing/CodeRequestRouter'
import { InferenceServer, InferenceOptions, InferencePrompt } from '../../../inference/InferenceServer'
import { OperationCancellation, throwIfCancelled } from '../../../../OperationCancellation'
import { localMessages, describeRequest } from '../../../../LocalPrompt'
import { withSignatures } from '../../../../LocalSignatures'
import { toolSchemas } from '../../../tools/AppToolDeclarations'

export class TrainedConversationTurnPipeline implements ConversationTurnPipeline {
  private requestsV2: boolean
  private adapters: string[]
  constructor(requestsV2: boolean, adapters: string[]) {
    this.requestsV2 = requestsV2
    this.adapters = adapters
  }
  async handle(request: ConversationTurnRequest, inference: InferenceServer,
      cancellation?: OperationCancellation): Promise<ConversationTurnResponse> {
    throwIfCancelled(cancellation)
    if (request.conversation === null) { throw new Error('Conversation writing requires conversation input') }
    let prefix = new InferencePrompt()
    let options = new InferenceOptions(request.maxOutputTokens, request.thinking)
    let input = request.conversation
    prefix.messages = JSON.parse(JSON.stringify(input.messages)) as Record<string, Object>[]
    options.temperature = input.temperature
    options.tools = input.tools === 'off' ? [] : toolSchemas(input.uiTool, input.searchTool)
    options.toolChoice = input.tools === 'none' ? 'none' : 'auto'
    options.observation.index = input.round
    options.observation.label = 'gen'
    let language = request.conversation.language
    prefix.messages = localMessages(prefix.messages, language.length > 0 ? [language] : [])
    if (this.requestsV2) { prefix.messages = withSignatures(prefix.messages) }
    options.thinking = false
    let system = '', user = ''
    for (let m of prefix.messages) {
      if (m['role'] === 'system' && typeof m['content'] === 'string') { system = m['content'] as string }
      if (m['role'] === 'user' && typeof m['content'] === 'string') { user = m['content'] as string }
    }
    let adapter = describeRequest(system, user).turn
    options.modelAdapter = this.adapters.indexOf(adapter) >= 0 ? adapter : ''
    let suffix = await inference.complete(prefix, options, cancellation)
    throwIfCancelled(cancellation)
    let result = new ConversationTurnResponse()
    result.text = suffix.text
    result.finishReason = suffix.finishReason
    copyInferenceMetrics(result.metadata, suffix)
    result.metadata.template = 'local-trained-production-conversation-v1'
    result.metadata.outputContract = 'code-or-tool-calls-v1'
    result.reasoning = suffix.reasoning
    result.toolCalls = suffix.toolCalls.map((call): ConversationToolCall => {
      let out = new ConversationToolCall()
      out.id = call.id
      out.name = call.name
      out.arguments = call.arguments
      return out
    })
    return result
  }
}
