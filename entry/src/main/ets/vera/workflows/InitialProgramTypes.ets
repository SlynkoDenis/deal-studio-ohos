import { AgentRequest, AgentResult } from '../agent/VeraAgent'

/** The agent's program is the result. */
export const OUTCOME_AGENT: string = 'agent'
/**
 * Nothing served: the screen is not built, and `reason` says why. The route does not generate, and nor does the caller: the chat and
 * the Generate screen both show the reason as an error.
 */
export const OUTCOME_NOT_BUILT: string = 'not-built'
export const OUTCOME_CANCELLED: string = 'cancelled'

export class RouteRequest {
  /** What the agent builds from; null when the agent is not to be tried. */
  agent: AgentRequest | null = null
}

export class RouteOutcome {
  kind: string = OUTCOME_NOT_BUILT
  /** The agent's answer when it ran, served or not. */
  agent: AgentResult | null = null
  /** Why nothing was built, for the person to see: what the agent said; '' when something was. */
  reason: string = ''
}
