// The dealer agent harness behind NAPI (napi_dealer.cpp); DealerBridge.ets is its one user.
// A function that fails throws an Error whose `code` is dealer's status (dealer_api.h) as text; a
// promise rejects with the same.

export interface DealerNativeRequest {
  url: string
  header: Record<string, string>
  body: string
}

/** Token counts; -1 where the service gave none. */
export interface DealerNativeUsage {
  input: number
  output: number
  cacheRead: number
}

export interface DealerNativeCall {
  name: string
  arguments: string
}

export interface DealerNativeResponse {
  /** Whether the turn has ended with it. */
  complete: boolean
  text: string
  reasoning: string
  finishReason: string
  usage: DealerNativeUsage
  calls: DealerNativeCall[]
}

export interface DealerNativeProvider {
  id: string
  baseUrl: string
  /** Relative to baseUrl; '' for an API the provider has not. */
  chatPath: string
  decisionPath: string
  /** A custom registered API id (local stream or local decision); '' for the built-in APIs. */
  apiId?: string
}

export interface DealerNativeLocalAdapter {
  name: string
  path: string
}

export interface DealerNativeLocalModel {
  modelPath: string
  nCtx: number
  nThreads: number
  template: string
  adapters: DealerNativeLocalAdapter[]
}

export interface DealerNativeModel {
  provider: string
  id: string
  key: string
  /** A model that decides (Jev); otherwise one that chats. */
  decision: boolean
  /** Supported DEALER_REASONING_* bits; 0 when the model has no reasoning levels. */
  reasoningLevels: number
  /** API id override for custom local APIs. */
  apiId?: string
  /** Present for the local llama provider. */
  local?: DealerNativeLocalModel
}

export interface DealerNativeTool {
  name: string
  description: string
  inputSchema: string
}

export interface DealerNativeHistoryMessage {
  role: string
  text: string
  position: number
  /** Empty for user messages, or the assistant's recorded finish reason. */
  finishReason: string
}

export interface DealerNativeChat {
  system: string
  prompt: string
  /** A DEALER_REASONING_* bit, or 0 when unset. */
  reasoning: number
  /** A JSON object, sent in the request's body as it is. */
  options: string
}

export interface DealerNativeLocalResult {
  text: string
  content: string
  finish: string
  error: string
  inputTokens: number
  cachedTokens: number
  outputTokens: number
  prefillMs: number
  decodeMs: number
  toolCalls: { name: string, arguments: string }[]
}

/** Opens the JSONL store directory. `onSend(exchange, call, request)` handles each HTTP request. */
export const dealerInit: (path: string, onSend: (exchange: number, call: number, request: DealerNativeRequest) => void) => void
/** The answer to `exchange`: its head once (status 0: streaming before the final status is known), chunks, then finish exactly once. */
export const dealerHead: (exchange: number, status: number, contentType: string) => void
export const dealerChunk: (exchange: number, chunk: ArrayBuffer) => void
/** Final HTTP status when a response came (0 on transport failure/cancel), and why it failed ('' when whole). */
export const dealerFinish: (exchange: number, status: number, failure: string) => void

export const dealerAddProvider: (provider: DealerNativeProvider) => void
export const dealerAddModel: (model: DealerNativeModel) => void
/** Registers tools, each run through `onExecute(run, session id, tool, arguments)` and answered by dealerToolFinish once. */
export const dealerAddTools: (tools: DealerNativeTool[],
  onExecute: (run: number, session: string, name: string, args: string) => void) => void
export const dealerToolFinish: (run: number, isError: boolean, text: string) => void

/** Stops call `call`; its promise rejects. */
export const dealerCancel: (call: number) => void
/** One request without tools or a session; only the final response is returned. */
export const dealerAsk: (call: number, provider: string, model: string,
  request: DealerNativeChat) => Promise<DealerNativeResponse>
/** Named System One questions in; normalized { model, answers, usage, metadata? } out. */
export const dealerDecide: (call: number, provider: string, model: string, state: string,
  questions: Record<string, Object>, options?: string) => Promise<Object>

/** Creates a persisted session. Events: 'text', 'reasoning', and 'tool_started' (tool name). */
export const dealerSessionCreate: (id: string, provider: string, model: string,
  onEvent: (kind: string, text: string) => void) => number
/** Opens a persisted session; returns 0 when Dealer reports the session is not found. */
export const dealerSessionOpen: (id: string, onEvent: (kind: string, text: string) => void) => number
/** Releases only the handle, after any in-flight step finishes. */
export const dealerSessionFree: (session: number) => void
/** Removes a closed scratch session until Dealer provides session disposal to the C API. */
export const dealerSessionDelete: (id: string) => void
/** User and assistant records in order, including tool-only replies. Positions are stable across reopen. */
export const dealerSessionHistory: (session: number) => DealerNativeHistoryMessage[]
export const dealerSessionSetModel: (session: number, provider: string, model: string) => void
/** A DEALER_REASONING_* bit, or 0 to clear the session's reasoning level. */
export const dealerSessionSetReasoning: (session: number, reasoning: number) => void
export const dealerSessionSetSystem: (session: number, text: string) => void
/** Changes the given request options; a null removes one. */
export const dealerSessionSetOptions: (session: number, options: string) => void
export const dealerSessionSetTools: (session: number, names: string[]) => void
/** Appends a user message; the model is invoked by dealerSessionStep. */
export const dealerSessionAppend: (session: number, text: string) => void
/** One model response and the tools it calls. */
export const dealerSessionStep: (call: number, session: number) => Promise<DealerNativeResponse>

/** Direct local runner used by the codewriter/local compatibility path. */
export const dealerLocalConfigure: (config: DealerNativeLocalModel) => void
export const dealerLocalRun: (requestJson: string, onPiece?: (piece: string) => void) => Promise<DealerNativeLocalResult>
export const dealerLocalStop: () => void
export const dealerLocalFree: () => Promise<void>
/** Readiness JSON for the embedded local decision model. */
export const dealerLocalJevStatus: () => string
