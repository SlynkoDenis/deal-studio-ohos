import { AgentHost, checkAgent, agentCancellation } from '../agent/AgentHost'
import { AgentResult } from '../agent/VeraAgent'
import { isModelUnreachable } from '../ModelUnreachable'
import { Workflow } from './Workflow'
import { RouteRequest, RouteOutcome, OUTCOME_CANCELLED, OUTCOME_NOT_BUILT } from './InitialProgramTypes'
import { buildScreenWithAtomicBlocks, prepareScreen, resumeScreen } from './InitialProgramBuild'

export { RouteRequest, RouteOutcome, OUTCOME_AGENT, OUTCOME_CANCELLED, OUTCOME_NOT_BUILT } from './InitialProgramTypes'

/** Builds a new screen without falling back to direct conversational generation. */
class InitialProgramWorkflow implements Workflow<RouteRequest, RouteOutcome> {
  async run(request: RouteRequest, host: AgentHost): Promise<RouteOutcome> {
    let outcome = new RouteOutcome()
    try {
      checkAgent(host)
      if (host.prepareBlocks !== null && host.resumeBlocks !== null) {
        return await resumeScreen(await prepareScreen(request, host), host)
      }
      return await buildScreenWithAtomicBlocks(request, host, outcome)
    } catch (e) {
      if (agentCancellation(host).isCancelled() || (e as Error).name === 'OperationCancelledError') {
        let cancelled = new RouteOutcome()
        cancelled.kind = OUTCOME_CANCELLED
        return cancelled
      }
      if (isModelUnreachable(e as Error)) {
        // A fallback needs the same unreachable model. Preserve the original failure.
        if (outcome.agent === null) {
          let result = new AgentResult()
          result.note = (e as Error).message
          outcome.agent = result
        }
        outcome.kind = OUTCOME_NOT_BUILT
        outcome.reason = (e as Error).message
        return outcome
      }
      throw (e as Error)
    }
  }
}

export const initialProgramWorkflow: Workflow<RouteRequest, RouteOutcome> = new InitialProgramWorkflow()
