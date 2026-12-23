import type { AgentHost } from '../agent/AgentHost'

/** Runs one application scenario with the supplied host dependencies. */
export interface Workflow<I, O> {
  run(input: I, host: AgentHost): Promise<O>
}
