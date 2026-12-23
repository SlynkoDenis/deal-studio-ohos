import { compileVeraSource, CompileError } from '../VeraCompiler'
import { smokeRun } from '../VeraSmoke'
import { NeedsPlan } from '../NeedsPlan'
import { unboundAppAction } from '../agent/AgentAppContract'
import { deserializeVbc2 } from '../VeraInterpreter'

/** Returns diagnostics, or an empty string when the program compiles and runs. */
export function checkProgram(source: string, app: NeedsPlan | null = null): string {
  try {
    let compiled = compileVeraSource(source)
    let ran = app === null ? smokeRun(compiled) : smokeRun(compiled, true, app.screens.map((s): string => s.id), app.startScreen)
    return ran.length > 0 || app === null ? ran : unboundAppAction(deserializeVbc2(compiled.vbc2))
  } catch (e) {
    return e instanceof CompileError ? (e as CompileError).message : (e as Error).message
  }
}
