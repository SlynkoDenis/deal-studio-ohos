import { encodeDataValue, decodeDataValue } from './DataValue'

/** Prepared workflow snapshots use the shared data codec, never arbitrary class rehydration. */
export function packPrepared(value: Object | null): Object | null { return encodeDataValue(value) }
export function unpackPrepared(value: Object | null): Object | null { return decodeDataValue(value) }
export function copyPrepared<T>(value: T): T {
  return unpackPrepared(JSON.parse(JSON.stringify(packPrepared(value as Object)))) as T
}
