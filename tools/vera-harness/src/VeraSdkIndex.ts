/** Node stand-in for the SDK catalogue check used by VeraCompiler.ets. */
export function isValidSdkTarget(target: string): boolean {
  // Tests can supply the catalogue's answer without loading the native index.
  const hook = (globalThis as any).__sdkTargetHook
  if (typeof hook === 'function') { return hook(target) }
  return typeof target === 'string' && target.length > 0
}
