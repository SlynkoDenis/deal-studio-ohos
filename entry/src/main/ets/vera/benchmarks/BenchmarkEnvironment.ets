/** Platform dependencies and journal for benchmark workflow execution. */
import { CodeRequestHandler } from '../codewriter/routing/CodeRequestRouter'

/** Stable journal encoding only. Checkpoints store frozen planning responses. */
export function journalValue(value: Object | null | undefined): Object | null {
  if (value === undefined) {
    let marker: Record<string, Object> = { '$undefined': true }
    return marker
  }
  if (value === null) { return null }
  if (value instanceof Map) {
    let rows: (Object | null)[][] = []
    ;(value as Map<string, Object | null>).forEach((v: Object | null, k: string): void => { rows.push([journalValue(k), journalValue(v)]) })
    let marker: Record<string, Object> = { '$map': rows }
    return marker
  }
  if (Array.isArray(value)) { return value.map((v: Object | null): Object | null => journalValue(v)) }
  if (typeof value !== 'object') { return value }
  let out: Record<string, Object | null> = {}
  for (let k of Object.keys(value).sort()) { out[k] = journalValue((value as Record<string, Object | null>)[k]) }
  return out
}
export type BenchmarkDependency = (role: string, input: Record<string, Object>) => Promise<string | number | null>
export class CodewriterBenchmarkEnvironment {
  language: string = ''
  surfaceGuide: string = ''
  worldGuide: string = ''
  dependency: BenchmarkDependency = async (_role: string, _input: Record<string, Object>): Promise<string | number | null> => { throw new Error('No benchmark dependency adapter') }
  handleCodeRequest: CodeRequestHandler | null = null
  cancelled: () => boolean = (): boolean => false
  observe: (event: string, value: Object | null) => void = (_event: string, _value: Object | null): void => {}
}
