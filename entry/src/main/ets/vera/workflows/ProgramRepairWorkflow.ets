/**
 * An assembled program that does not compile or run is repaired by edits, not rebuilt: the model gets the program, the
 * diagnostics with the lines they point at, and answers with SEARCH/REPLACE blocks (VeraRepair.ets, the same form
 * generation repairs with), which are applied and checked again -- at most twice.
 */

import { CodeRequestHandler, ProgramEditContext, ProgramRepairRequest } from '../codewriter/routing/CodeRequestRouter'
import { throwIfCancelled } from '../OperationCancellation'
import { AgentHost, checkAgent, agentCancellation } from '../agent/AgentHost'
import { applyRepair } from '../VeraRepair'
import { compileVeraSource } from '../VeraCompiler'
import { NeedsPlan } from '../NeedsPlan'
import { appContext } from '../agent/AgentAppContract'
import { describeComponents } from '../VeraUiCatalog'
import { checkProgram } from './ProgramValidation'
import { Workflow } from './Workflow'

const ROUNDS: number = 2
/** Room for the edits: a few blocks of a few lines each. */
const EDIT_TOKENS: number = 2000

export class Repaired {
  /** The program that compiles and runs; '' when none did. */
  source: string = ''
  vbc2: string = ''
  /** Edit rounds asked for. */
  rounds: number = 0
  /** What still fails, '' when the repair worked. */
  failed: string = ''
  ms: number = 0
}

class ProgramRepairResult {
  get accepted(): boolean { return this.errors.length === 0 && this.vbc2.length > 0 }

  /** The program as assembled, or as repaired when the repair worked. */
  source: string = ''
  // TODO: Have the surface, edit and rewrite callers reuse this for unchanged accepted source instead of recompiling it.
  /** Its bytecode; '' when it does not pass. */
  vbc2: string = ''
  /** What still fails, '' when the program passes. */
  errors: string = ''
  /** What repairing it did; null when it did not need it or there was no model to ask. */
  repair: Repaired | null = null
  /** Milliseconds the first check took. */
  checkMs: number = 0
  /** For the trace: how a repair went, '' when there was none. */
  note: string = ''
}

export class ProgramRepairInput {
  app: NeedsPlan | null = null
  /** A failed check of source, when the caller already checked it. */
  initialError?: string
  /** Returns an error, or '' when the candidate passes; defaults to checkProgram. */
  check?: (source: string) => string
  repairLanguage?: string
  editContext?: ProgramEditContext
  languageStyle?: string
  source: string
  prompt: string
  constructor(source: string, prompt: string) {
    this.source = source
    this.prompt = prompt
  }
}

class ProgramRepairWorkflow implements Workflow<ProgramRepairInput, ProgramRepairResult> {
  async run(input: ProgramRepairInput, host: AgentHost): Promise<ProgramRepairResult> {
    checkAgent(host)
    let out = new ProgramRepairResult()
    out.source = input.source
    let app = input.app
    let check = input.check ?? ((text: string): string => checkProgram(text, app))
    out.errors = input.initialError ?? ''
    let alreadyChecked = out.errors.length > 0
    if (!alreadyChecked) {
      let checkStart = Date.now()
      out.errors = check(input.source)
      out.checkMs = Date.now() - checkStart
    }
    let canRepair = out.errors.length > 0 && host.handleCodeRequest !== null &&
      (alreadyChecked || ((input.repairLanguage ?? host.language).length > 0 && !host.cancelled()))
    if (canRepair && !alreadyChecked) {
      host.status('Repairing the program...')
      checkAgent(host)
    }
    let writer = host.handleCodeRequest
    if (canRepair && writer !== null) {
      let repaired = await repairProgram(input, out.errors, alreadyChecked, check, host, writer)
      checkAgent(host)
      out.repair = repaired
      if (repaired.vbc2.length > 0) {
        out.source = repaired.source
        out.vbc2 = repaired.vbc2
        out.errors = ''
        out.note = '; repaired by edits in ' + repaired.rounds.toString() + ' round(s)'
      } else {
        if (alreadyChecked) { out.errors = repaired.failed }
        out.note = '; repair: ' + repaired.failed
      }
    }
    checkAgent(host)
    if (out.errors.length === 0 && out.vbc2.length === 0) { out.vbc2 = compileVeraSource(out.source).vbc2 }
    return out
  }
}

export const programRepairWorkflow: Workflow<ProgramRepairInput, ProgramRepairResult> = new ProgramRepairWorkflow()

async function repairProgram(input: ProgramRepairInput, initialError: string, alreadyChecked: boolean,
    check: (source: string) => string, host: AgentHost, handleCodeRequest: CodeRequestHandler): Promise<Repaired> {
  let cancellation = agentCancellation(host)
  throwIfCancelled(cancellation)
  let app = input.app
  let language = input.repairLanguage ?? (host.language + (app === null ? '' :
    appContext(app) + '\nPreserve the named views, shared state and transitions when repairing the assembled program.\n' + describeComponents(['Screen', 'BackHandler'])))
  let context = input.editContext ?? null
  if (context === null && !alreadyChecked) {
    context = new ProgramEditContext()
    context.plain = app === null
    context.language = host.language
    context.source = input.source
  }
  let out = new Repaired()
  let started = Date.now()
  let current = input.source
  let problem = initialError
  for (let round = 0; round < ROUNDS && problem.length > 0; round++) {
    throwIfCancelled(cancellation)
    out.rounds = round + 1
    let request = new ProgramRepairRequest(EDIT_TOKENS, false)
    request.language = language
    request.languageStyle = input.languageStyle ?? 'standard'
    request.editContext = context
    request.source = current
    request.prompt = input.prompt
    request.problem = problem
    request.attempt = round
    let answer = await handleCodeRequest(request)
    let reply = answer.text
    throwIfCancelled(cancellation)
    if (answer.applicationError !== undefined && answer.applicationError.length > 0) { problem = 'the edits did not apply: ' + answer.applicationError; continue }
    if (reply === null) { problem = 'no answer for the repair'; break }
    let applied = applyRepair(current, reply)
    if (applied.source.length === 0) { problem = 'the edits did not apply: ' + applied.error; continue }
    current = applied.source
    problem = check(current)
  }
  throwIfCancelled(cancellation)
  out.ms = Date.now() - started
  if (problem.length > 0) {
    out.failed = problem.split('\n')[0] || problem.trim() || 'the repaired program did not pass validation'
    return out
  }
  out.source = current
  out.vbc2 = compileVeraSource(out.source).vbc2
  return out
}
