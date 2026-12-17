/** Historical application extraction: trim and unwrap the first Markdown fence, without repairing generated code. */
export function extractVeraSource(text: string): string {
  let trimmed = text.trim()
  let fence = trimmed.indexOf('```')
  if (fence < 0) { return trimmed }
  let afterOpen = trimmed.indexOf('\n', fence)
  if (afterOpen < 0) { return trimmed }
  let rest = trimmed.substring(afterOpen + 1)
  let close = rest.indexOf('```')
  if (close < 0) { return rest.trim() }
  return rest.substring(0, close).trim()
}
