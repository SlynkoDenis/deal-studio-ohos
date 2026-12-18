/**
 * A change to a program that draws on a ui.Surface -- a game written whole, or a screen with a scene among its sections.
 * The general refine has the model write the whole program again from a prompt that knows neither guide, and serves it
 * after one run: "make the paddle wider and every tenth brick drops a power-up" rewrote 470 lines into 571 in 72 s and was
 * never played. Here the model is shown the guide the program was written with (the game guide, or the scene guide),
 * answers with SEARCH/REPLACE edits, and the result is played as a new one is (VeraSurfacePlay.ets: fingers on the surface,
 * and for a scene each button pressed) and repaired by edits against that. A change that cannot be made so leaves the
 * program on the screen as it was. A 3D program (a ui.World) is changed the same way with the world guide, and played on the
 * host's physics (VeraWorldPlay.ets).
 */

import { AgentHost, checkAgent, agentCancellation } from './AgentHost'
import { repairProgram } from './AgentRepair'
import { checkSurfaceProgram, checkWorldProgram } from './AgentSurface'
import { ProgramEditRequest, ProgramRewriteRequest, ProgramEditContext } from '../codewriter/routing/CodeRequestRouter'
import { sourceIn } from './AgentSurface'
import { applyRepair } from '../VeraRepair'
import { compileVeraSource, CompileError } from '../VeraCompiler'
import { smokeRun } from '../VeraSmoke'
import { playSurface } from '../VeraSurfacePlay'

/** Room for the edits of a change: more than a repair's, since a change may add a record class and a few functions. */
export const CHANGE_TOKENS: number = 8000

/** A program this path edits: it draws on a ui.Surface, or shows a ui.World. */
export function drawsSurface(source: string): boolean {
  return source.indexOf('ui.Surface(') >= 0 || isWorld(source)
}

/** A 3D program: it shows a ui.World, changed with the world guide and played on the host's physics. */
export function isWorld(source: string): boolean {
  return source.indexOf('ui.World(') >= 0
}

/** A game written whole: its surface fills the screen. Anything else with a surface is a screen with a scene. */
export function isWholeGame(source: string): boolean {
  return source.indexOf('ui.Surface("fill"') >= 0
}

const WHOLE_STATE_RULE: string = 'A new field of AppState is added to the class, to init() and to every object literal that builds an AppState.'

/** '' when a program compiles and runs once with every handler tapped (VeraSmoke.ets); else what is wrong. */
export function checkPlainProgram(source: string): string {
  try {
    return smokeRun(compileVeraSource(source))
  } catch (e) {
    return e instanceof CompileError ? (e as CompileError).message : (e as Error).message
  }
}

/** '' when a screen with a scene compiles, runs once, and plays with its buttons pressed; else what is wrong. */
export function checkSceneProgram(source: string): string {
  try {
    let compiled = compileVeraSource(source)
    let smoke = smokeRun(compiled)
    if (smoke.length > 0) { return smoke }
    return playSurface(compiled, true, true)
  } catch (e) {
    return e instanceof CompileError ? (e as CompileError).message : (e as Error).message
  }
}

/** Any program changed by edits: the general refine's way (GeneratePage.ets), as a game or a scene is changed. */
export function editProgram(source: string, change: string, prompt: string, host: AgentHost): Promise<SurfaceEdit> {
  return editSurfaceProgram(source, change, prompt, host)
}

export class SurfaceEdit {
  /** The changed program, played; '' when none passed. */
  source: string = ''
  vbc2: string = ''
  /** True for a game written whole, false for a screen with a scene. */
  game: boolean = false
  /** True for a 3D program (a ui.World). */
  world: boolean = false
  /** True for a program with no surface or world: changed with the language alone, checked by compiling and one run. */
  plain: boolean = false
  /** Changes asked for: a second is asked with thinking on when the first could not be repaired. */
  attempts: number = 0
  /** Repair rounds, over all attempts. */
  rounds: number = 0
  /** The edit blocks the change that served was made of; 0 when the model answered with the whole program. */
  edits: number = 0
  /** What still failed, '' when served. */
  failed: string = ''
  /** The model's sentence for the person when it answered that the change cannot be made; '' otherwise. */
  cannot: string = ''
  ms: number = 0
}

/**
 * The program changed as `change` asks: `source` is the program on the screen, `prompt` what it was made for. Played
 * before it is returned; `failed` says why when no change passed. A program with no surface or world (editProgram) is
 * changed the same way, with the language alone, and checked by compiling it and running it once with every handler tapped.
 */
export async function editSurfaceProgram(source: string, change: string, prompt: string, host: AgentHost): Promise<SurfaceEdit> {
  checkAgent(host)
  let out = new SurfaceEdit()
  let started = Date.now()
  out.world = isWorld(source)
  out.game = out.world || isWholeGame(source)
  out.plain = !drawsSurface(source)
  if (host.handleCodeRequest === null || host.language.length === 0 || (out.world && host.worldGuide.length === 0) ||
      (out.game && !out.world && host.surfaceGuide.length === 0)) {
    out.failed = 'no model or guide to make the change with'
    return out
  }
  let request = new ProgramEditRequest(CHANGE_TOKENS)
  request.language = host.language
  request.guide = host.surfaceGuide
  request.worldGuide = host.worldGuide
  request.source = source
  request.prompt = prompt
  request.change = change
  request.game = out.game
  request.world = out.world
  request.plain = out.plain
  let repairContext = new ProgramEditContext()
  repairContext.language = request.language
  repairContext.guide = request.guide
  repairContext.worldGuide = request.worldGuide
  repairContext.source = source
  repairContext.game = out.game
  repairContext.world = out.world
  repairContext.plain = out.plain
  let handleCodeRequest = host.handleCodeRequest!
  let check: (source: string) => string = out.plain ? checkPlainProgram :
    (out.world ? checkWorldProgram : (out.game ? checkSurfaceProgram : checkSceneProgram))
  for (let attempt = 0; attempt < 2 && out.source.length === 0; attempt++) {
    checkAgent(host)
    let think = attempt > 0
    out.attempts = attempt + 1
    host.status(think ? 'Making the change again, thinking it through...' : 'Making the change...')
    checkAgent(host)
    request.thinking = think
    request.attempt = attempt
    let answer = await handleCodeRequest(request)
    let reply = answer.text
    checkAgent(host)
    if (answer.applicationError !== undefined && answer.applicationError.length > 0) { out.failed = 'the edits did not apply: ' + answer.applicationError; continue }
    if (reply === null || reply.trim().length === 0) { out.failed = 'no answer for the change'; continue }
    // A change the phone cannot make is said, not faked: the program stays as it was.
    let refused = reply.match(new RegExp('^\\s*<cannot>([\\s\\S]*?)</cannot>\\s*$'))
    if (refused !== null) {
      out.cannot = refused[1].trim()
      out.failed = 'cannot: ' + out.cannot
      break
    }
    let applied = applyRepair(source, reply)
    if (applied.source.length === 0) { out.failed = 'the edits did not apply: ' + applied.error; continue }
    let current = applied.source
    let problem = check(current)
    if (problem.length > 0 && !host.cancelled()) {
      host.status('Playing it and fixing what broke...')
      checkAgent(host)
      let repaired = await repairProgram(current, problem, prompt + '\n\nThe change: ' + change, host.language, handleCodeRequest, check, agentCancellation(host), repairContext)
      checkAgent(host)
      out.rounds += repaired.rounds
      if (repaired.source.length > 0) {
        current = repaired.source
        problem = ''
      } else {
        problem = repaired.failed
      }
    }
    checkAgent(host)
    if (problem.length > 0) { out.failed = problem.split('\n')[0]; continue }
    out.source = current
    out.vbc2 = compileVeraSource(current).vbc2
    out.edits = answer.format === 'program' ? (answer.editsApplied ?? 0) : applied.edits
    out.failed = ''
  }
  out.ms = Date.now() - started
  return out
}

/**
 * A plain program written again whole with the change made, when neither its section nor edits of it made the change:
 * the request the on-device model was trained on for that (vera-tuning's program-rewrite, captured from
 * tools/vera-harness/agent-run.js's rewriteProgram, which this is). No tools: the phone functions for the change are
 * looked up first and put in the request. Checked as an edit is (checkPlainProgram, then a repair by edits). The cloud
 * keeps GeneratePage's own whole rewrite; this is for the model on the phone, whose context that one does not fit.
 */
export async function rewriteProgram(source: string, change: string, prompt: string, host: AgentHost): Promise<SurfaceEdit> {
  checkAgent(host)
  let out = new SurfaceEdit()
  out.plain = true
  let started = Date.now()
  if (host.handleCodeRequest === null || host.language.length === 0) {
    out.failed = 'no model to write the program again with'
    return out
  }
  // The one lookup the whole program written again gets: asked again just under the cutoff when nothing is near.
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
      let repaired = await repairProgram(current, problem, prompt + '\n\nThe change: ' + change, host.language, host.handleCodeRequest!,
        checkPlainProgram, agentCancellation(host))
      checkAgent(host)
      out.rounds += repaired.rounds
      if (repaired.source.length > 0) {
        current = repaired.source
        problem = ''
      } else {
        problem = repaired.failed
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
