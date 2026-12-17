/** JSON-safe data encoding shared by serialization boundaries. No callbacks or promises. */
export function encodeDataValue(value: Object | null): Object | null {
  if (typeof value === 'number' && !Number.isFinite(value as number)) {
    let number: Record<string, Object> = { '$preparedNumber': String(value) }
    return number
  }
  if (value === null || typeof value !== 'object') { return value }
  if (value instanceof Map) {
    let rows: Object[] = []
    value.forEach((v: Object, k: string): void => { rows.push([k, encodeDataValue(v)]) })
    let map: Record<string, Object> = { '$preparedMap': rows }
    return map
  }
  if (Array.isArray(value)) { return value.map((v: Object): Object | null => encodeDataValue(v)) }
  let out: Record<string, Object> = {}
  for (let k of Object.keys(value)) {
    let v = (value as Record<string, Object>)[k]
    if (typeof v === 'function' || v === undefined || v instanceof Promise) { throw new Error('Non-data prepared field: ' + k) }
    out[k] = encodeDataValue(v) as Object
  }
  return out
}
export function decodeDataValue(value: Object | null): Object | null {
  if (value === null || typeof value !== 'object') { return value }
  if (Array.isArray(value)) { return value.map((v: Object): Object | null => decodeDataValue(v)) }
  let object = value as Record<string, Object>
  if (Object.keys(object).length === 1 && typeof object['$preparedNumber'] === 'string') { return Number(object['$preparedNumber']) as Object }
  if (Object.keys(object).length === 1 && Array.isArray(object['$preparedMap'])) {
    let out: Map<string, Object> = new Map<string, Object>()
    for (let row of object['$preparedMap'] as Object[][]) { out.set(row[0] as string, decodeDataValue(row[1]) as Object) }
    return out
  }
  let out: Record<string, Object> = {}
  for (let k of Object.keys(object)) { out[k] = decodeDataValue(object[k]) as Object }
  return out
}
