import { AgentHost, checkAgent } from '../agent/AgentHost'
import { checkPlainProgram, CHANGE_TOKENS, SurfaceEdit } from '../agent/AgentSurfaceEdit'
import { sourceIn } from '../agent/AgentSurface'
import { ProgramRewriteRequest } from '../codewriter/routing/CodeRequestRouter'
import { compileVeraSource } from '../VeraCompiler'
import { ProgramRepairInput, programRepairWorkflow } from './ProgramRepairWorkflow'
import { Workflow } from './Workflow'

export class ProgramRewriteInput {
  source: string
  change: string
  prompt: string

  constructor(source: string, change: string, prompt: string) {
    this.source = source
    this.change = change
    this.prompt = prompt
  }
}

/** Write a whole-program replacement, then validate and repair it if needed. */
class ProgramRewriteWorkflow implements Workflow<ProgramRewriteInput, SurfaceEdit> {
  async run(input: ProgramRewriteInput, host: AgentHost): Promise<SurfaceEdit> {
    let source = input.source
    let change = input.change
    let prompt = input.prompt
    checkAgent(host)
    let out = new SurfaceEdit()
    out.plain = true
    let started = Date.now()
    if (host.handleCodeRequest === null || host.language.length === 0) {
      out.failed = 'no model to write the program again with'
      return out
    }
    let found = await host.lookup(change, true)
    checkAgent(host)
    for (let attempt = 0; attempt < 2 && out.source.length === 0; attempt++) {
      checkAgent(host)
      out.attempts = attempt + 1
      host.status('Writing the program again with the change...')
      let request = new ProgramRewriteRequest(CHANGE_TOKENS, attempt > 0)
      request.language = host.language
      request.source = source
      request.prompt = prompt
      request.change = change
      request.phone = found
      request.attempt = attempt
      let reply = (await host.handleCodeRequest!(request)).text
      checkAgent(host)
      if (reply === null || reply.trim().length === 0) { out.failed = 'no answer for the change'; continue }
      let current = sourceIn(reply)
      let problem = checkPlainProgram(current)
      if (problem.length > 0 && !host.cancelled()) {
        host.status('Fixing what broke...')
        let repair = new ProgramRepairInput(current, prompt + '\n\nThe change: ' + change)
        repair.initialError = problem
        repair.check = checkPlainProgram
        let repaired = await programRepairWorkflow.run(repair, host)
        checkAgent(host)
        out.rounds += repaired.repair?.rounds ?? 0
        if (repaired.accepted) {
          current = repaired.source
          problem = ''
        } else {
          problem = repaired.errors
        }
      }
      if (problem.length > 0) { out.failed = problem.split('\n')[0]; continue }
      out.source = current
      out.vbc2 = compileVeraSource(current).vbc2
      out.failed = ''
    }
    out.ms = Date.now() - started
    return out
  }
}

export const programRewriteWorkflow: Workflow<ProgramRewriteInput, SurfaceEdit> = new ProgramRewriteWorkflow()
