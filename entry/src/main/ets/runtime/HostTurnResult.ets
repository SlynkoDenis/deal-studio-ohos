export function chain<T, U>(value: T | Promise<T>, next: (value: T) => U | Promise<U>): U | Promise<U> {
  return value instanceof Promise ? value.then(next) : next(value)
}

export function attempt<T>(run: () => T | Promise<T>, failed: (error: Error) => T | Promise<T>): T | Promise<T> {
  try {
    let value = run()
    return value instanceof Promise ? value.catch(failed) : value
  } catch (e) { return failed(e as Error) }
}

export function safe(callback: () => void): void {
  try { callback() } catch (_) {}
}
