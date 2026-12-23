import { AgentHost, checkAgent } from '../agent/AgentHost'
import { isModelUnreachable } from '../ModelUnreachable'
import { AgentResult, runAgent, PreparedAgent, prepareAgent, resumeAgent, restoreScreenPlan } from '../agent/VeraAgent'
import { PreparedHole, prepareHole, resumeHole } from '../agent/AgentHole'
import { copyPrepared } from '../PreparedData'
import { assemblePlan, ScreenPlan } from '../ScreenPlan'
import { wholeScreenPlan, sketchConstants } from '../VeraCompose'
import { ProgramRepairInput, programRepairWorkflow } from './ProgramRepairWorkflow'
import { compositionFromPlan, rebuilds } from '../VeraComposition'
import { addStage, WHO_MODEL, WHO_PHONE } from '../RunStages'
import { toolCount, toolSpanSince } from '../ToolLog'
import { SurfaceBrief, briefSurface, writeSurfaceApp, SURFACE_WHOLE, SURFACE_PART, SURFACE_NONE } from '../agent/AgentSurface'

import { RouteRequest, RouteOutcome, OUTCOME_AGENT, OUTCOME_CANCELLED, OUTCOME_NOT_BUILT } from './InitialProgramTypes'
import { wholeScreenEnabled } from '../VeraWholeScreenFlag'

function canWriteWholeScreen(request: RouteRequest, agent: AgentResult): boolean {
  // A flat fallback would silently erase the screens of a shared module.
  return wholeScreenEnabled() && request.agent !== null &&
    agent.composed.appPlan === null && !agent.composed.appPlanFailed
}

// A fallback may be known during preparation or become necessary only after a writer fails.
async function prepareWholeScreen(request: RouteRequest, agent: AgentResult, host: AgentHost): Promise<PreparedHole> {
  let prompt = request.agent!.prompt
  let sketch = agent.composed.parsed
  let plan: ScreenPlan
  if (sketch !== null) {
    plan = wholeScreenPlan(sketch!, request.agent!.widget)
  } else {
    plan = new ScreenPlan()
    plan.widget = request.agent!.widget
    plan.globals.set('__HEADER_STYLE__', 'none')
    plan.addToWrite('screen.0', 'everything the request asks', true)
  }
  plan.prompt = prompt
  host.status('Writing the whole screen...')
  let facts: string[] = sketch !== null ? sketchConstants(sketch!) : []
  if (plan.widget) { facts.push('This is a small widget inside a chat reply: no header of its own, at most two sections, compact') }
  return prepareHole(plan, prompt, [], host, facts)
}

async function writeWholeScreen(request: RouteRequest, host: AgentHost, agent: AgentResult,
    prepared: PreparedHole | null = null): Promise<void> {
  checkAgent(host)
  let prompt = request.agent!.prompt
  let writeStart = Date.now()
  let writeTools = toolCount()
  let hole = prepared !== null ? prepared : await prepareWholeScreen(request, agent, host)
  let plan = hole.plan
  let written = await resumeHole(hole, host)
  checkAgent(host)
  let wrote = Date.now() - writeStart
  let lookups = Math.min(toolSpanSince(writeTools), wrote)
  addStage(agent.stages, 'Looking up phone functions', WHO_PHONE, lookups, 'before the model writes')
  addStage(agent.stages, 'Model writes the whole screen', WHO_MODEL, wrote - lookups,
    written !== null ? written.attempts.toString() + ' attempt(s)' : '')
  agent.whole = written
  if (written === null || written.section === null) {
    agent.note += '; whole screen: ' + (written !== null ? written.failed : 'nothing to write')
    return
  }
  let settleStart = Date.now()
  checkAgent(host)
  let settled = await programRepairWorkflow.run(new ProgramRepairInput(assemblePlan(plan), prompt), host)
  checkAgent(host)
  addStage(agent.stages, 'Compile and run once', WHO_PHONE, settled.checkMs)
  addStage(agent.stages, 'Repair by edits', WHO_MODEL, Date.now() - settleStart - settled.checkMs)
  agent.checkMs += settled.checkMs
  if (settled.repair !== null) { agent.repair = settled.repair }
  agent.note += settled.note
  if (!settled.accepted) {
    agent.note += '; whole screen: ' + settled.errors
    return
  }
  agent.vbc2 = settled.vbc2
  agent.source = settled.source
  agent.composed.source = settled.source
  agent.errors = ''
  agent.screen = plan
  // The whole screen is one written section: a record of it lets a section be added beside it, or it be taken away.
  let record = compositionFromPlan(plan, prompt, [], [])
  agent.record = settled.repair === null && rebuilds(record, settled.source) ? record : null
  agent.note += '; whole screen written in ' + written.attempts.toString() + ' attempt(s)'
}

// A partial scene belongs to the agent. Only a whole surface bypasses composition.
async function prepareSurface(state: PreparedScreen, host: AgentHost): Promise<void> {
  let agent = state.request.agent
  if (agent === null || agent.widget) { return }
  let started = Date.now()
  let brief = await briefSurface(agent.prompt, host)
  checkAgent(host)
  state.briefMs = Date.now() - started
  applySurfaceBrief(state, brief)
}

function applySurfaceBrief(state: PreparedScreen, brief: SurfaceBrief | null): void {
  let agent = state.request.agent!
  state.brief = brief
  if (brief !== null && brief.kind === SURFACE_WHOLE) { state.phase = 'surface' }
  if (brief !== null && brief.kind === SURFACE_PART) { agent.scene = brief.scene }
  if (brief !== null && brief.kind === SURFACE_NONE) { agent.sceneAllowed = false }
}

// Even a failed whole-surface build is terminal. A screen of buttons cannot replace a game.
async function finishSurface(state: PreparedScreen, host: AgentHost): Promise<RouteOutcome> {
  let prompt = state.request.agent!.prompt
  let brief = state.brief!
  let briefMs = state.briefMs
  let started = Date.now()
  let outcome = new RouteOutcome()
  let result = new AgentResult()
  outcome.agent = result
  addStage(result.stages, 'Model designs the game', WHO_MODEL, briefMs, brief.title)
  checkAgent(host)
  let written = await writeSurfaceApp(prompt, brief, host)
  checkAgent(host)
  addStage(result.stages, 'Model writes the game', WHO_MODEL, written.writeMs, written.attempts.toString() + ' attempt(s)')
  addStage(result.stages, 'Compile and play it', WHO_PHONE, written.checkMs)
  result.note = written.note
  result.ms = briefMs + Date.now() - started
  if (host.cancelled()) { outcome.kind = OUTCOME_CANCELLED; return outcome }
  if (written.source.length === 0) {
    outcome.kind = OUTCOME_NOT_BUILT
    outcome.reason = written.note
    return outcome
  }
  result.source = written.source
  result.vbc2 = written.vbc2
  result.composed.source = written.source
  result.composed.sketch = JSON.stringify(brief)
  outcome.kind = OUTCOME_AGENT
  return outcome
}

export class PreparedScreen {
  schema: string = 'vera-prepared-screen-v2'
  // The next screen operation. An agent checkpoint has its own, finer-grained phase.
  phase: string = 'done'
  request: RouteRequest = new RouteRequest()
  brief: SurfaceBrief | null = null
  briefMs: number = 0
  agent: PreparedAgent | null = null
  whole: PreparedHole | null = null
  cannot: Map<string, string> = new Map<string, string>()
  looked: Map<string, string> = new Map<string, string>()
  language: string = ''
  surfaceGuide: string = ''
  worldGuide: string = ''
}

function agentFailure(error: Error, host: AgentHost): AgentResult {
  checkAgent(host)
  if (error.name === 'OperationCancelledError' || isModelUnreachable(error)) { throw error }
  let result = new AgentResult()
  result.note = 'agent failed: ' + (error.message ?? String(error))
  return result
}

/** Returns data only after every preparation promise has settled. No coding is invoked here. */
export async function prepareScreen(request: RouteRequest, host: AgentHost): Promise<PreparedScreen> {
  checkAgent(host)
  let out = new PreparedScreen()
  out.request = copyPrepared(request)
  out.language = host.language
  out.surfaceGuide = host.surfaceGuide
  out.worldGuide = host.worldGuide
  await prepareSurface(out, host)
  if (out.phase !== 'surface' && out.request.agent !== null) {
    let agent: PreparedAgent
    try {
      agent = await prepareAgent(out.request.agent!, host)
    } catch (e) {
      agent = new PreparedAgent()
      agent.request = out.request.agent!
      agent.result = agentFailure(e as Error, host)
      agent.phase = 'done'
    }
    out.agent = agent
    if (agent.phase !== 'done') {
      out.phase = 'agent'
    } else if (agent.result.vbc2.length === 0 && canWriteWholeScreen(out.request, agent.result)) {
      out.whole = await prepareWholeScreen(out.request, agent.result, host)
      out.phase = 'whole'
    }
  }
  out.cannot = new Map(host.cannot)
  out.looked = new Map(host.looked)
  return out
}

/** Resume a private copy; callbacks, checks and assembly are reconstructed by their owning workflow. */
export async function resumeScreen(prepared: PreparedScreen, host: AgentHost): Promise<RouteOutcome> {
  if (prepared.schema !== 'vera-prepared-screen-v2') { throw new Error('Unsupported prepared screen schema') }
  let state = copyPrepared(prepared)
  host.language = state.language
  host.surfaceGuide = state.surfaceGuide
  host.worldGuide = state.worldGuide
  host.cannot = state.cannot
  host.looked = state.looked
  checkAgent(host)
  let out = new RouteOutcome()
  switch (state.phase) {
    case 'surface':
      return finishSurface(state, host)
    case 'agent':
      try { out.agent = await resumeAgent(state.agent!, host) }
      catch (e) { out.agent = agentFailure(e as Error, host) }
      // A failure discovered after writing can still trigger a fresh whole-screen attempt.
      return finishAgent(state.request, host, out)
    case 'whole':
      state.whole!.plan = restoreScreenPlan(state.whole!.plan)
      out.agent = AgentResult.fromSnapshot(state.agent!.result)
      await writeWholeScreen(state.request, host, out.agent!, state.whole!)
      checkAgent(host)
      return completedScreen(out)
    case 'done':
      if (state.agent !== null) { out.agent = AgentResult.fromSnapshot(state.agent!.result) }
      return completedScreen(out)
    default:
      throw new Error('Unsupported screen phase: ' + state.phase)
  }
}

function completedScreen(out: RouteOutcome): RouteOutcome {
  if (out.agent !== null && out.agent!.vbc2.length > 0) { out.kind = OUTCOME_AGENT }
  else { out.reason = notBuiltReason(out) }
  return out
}

async function finishAgent(request: RouteRequest, host: AgentHost, out: RouteOutcome): Promise<RouteOutcome> {
  checkAgent(host)
  if (out.agent !== null && out.agent!.vbc2.length === 0 && canWriteWholeScreen(request, out.agent!)) {
    await writeWholeScreen(request, host, out.agent!)
    checkAgent(host)
  }
  return completedScreen(out)
}

/** Compatibility hosts expose only atomic block filling. */
export async function buildScreenWithAtomicBlocks(request: RouteRequest, host: AgentHost, outcome: RouteOutcome): Promise<RouteOutcome> {
  let state = new PreparedScreen()
  state.request = request
  await prepareSurface(state, host)
  checkAgent(host)
  if (state.phase === 'surface') { return await finishSurface(state, host) }
  if (request.agent !== null) {
    let result: AgentResult
    try {
      result = await runAgent(request.agent!, host)
    } catch (e) {
      result = agentFailure(e as Error, host)
      console.error('VERA-AGENT failed: ' + ((e as Error).stack ?? String(e)))
    }
    checkAgent(host)
    outcome.agent = result
  }
  return await finishAgent(request, host, outcome)
}

/** What the agent said, for a screen it did not build. */
function notBuiltReason(outcome: RouteOutcome): string {
  if (outcome.agent === null) { return 'nothing was tried' }
  return 'agent: ' + (outcome.agent!.note.length > 0 ? outcome.agent!.note : 'no answer')
}
