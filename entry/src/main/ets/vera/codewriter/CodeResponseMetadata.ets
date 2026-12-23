import type { InferenceSuffix } from './inference/InferenceServer'

/** Execution and provenance information, separate from operation-specific output. */
export class CodeResponseMetadata {
  inputTokens: number = 0
  outputTokens: number = 0
  cacheHitTokens: number = 0
  prefillMs: number = 0
  thinkMs: number = 0
  provider: string = ''
  template: string = ''
  outputContract: string = ''
}

/** Copy metrics from one inference; multi-call totals remain explicit in the caller. */
export function copyInferenceMetrics(metadata: CodeResponseMetadata, suffix: InferenceSuffix): void {
  metadata.inputTokens = suffix.inputTokens
  metadata.outputTokens = suffix.outputTokens
  metadata.cacheHitTokens = suffix.cacheHitTokens
  metadata.prefillMs = suffix.prefillMs
  metadata.thinkMs = suffix.thinkMs
}
