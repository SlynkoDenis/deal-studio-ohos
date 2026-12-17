import type { AppActorTurnCall } from './AppActor'
import type { StateSnapshot } from './shared/StatePort'
import { LiveFrame, WidgetSourceVersion, TOUCH_ACTION } from '../widget/CardModel'
import { WidgetAction, WidgetActionParams } from '../widget/WidgetAction'
import { VeraNumberValue, VeraBooleanValue, RuntimeValue } from '../vera/VeraInterpreter'
import { pointerValue } from '../vera/VeraGfx'

export class WidgetActionValidationError extends Error {
  readonly reason: string
  readonly stale: boolean

  constructor(reason: string, stale: boolean = false) {
    super(reason)
    this.reason = reason
    this.stale = stale
  }
}

function exactParams(params: WidgetActionParams, keys: string[]): boolean {
  return params !== null && typeof params === 'object' && !Array.isArray(params) &&
    Object.keys(params).length === keys.length && keys.every((key: string): boolean =>
      Object.keys(params).indexOf(key) >= 0)
}

function sourceMatches(source: WidgetSourceVersion, snapshot: StateSnapshot, versionId: string): boolean {
  return source.versionId === versionId && source.revision === snapshot.version.revision &&
    source.stamp === snapshot.identity.stamp && (source.stateDigest.length === 0 ||
      snapshot.digest.length === 0 || source.stateDigest === snapshot.digest)
}

export function validateWidgetSource(action: WidgetAction, snapshot: StateSnapshot | null): void {
  if (snapshot === null) { throw new WidgetActionValidationError('ACTOR_UNAVAILABLE') }
  let parts = snapshot.identity.appId.split('/')
  if (action.appId !== snapshot.identity.appId || parts.length !== 2 || action.versionId !== parts[1] ||
      !sourceMatches(action.sourceVersion, snapshot, parts[1])) {
    throw new WidgetActionValidationError('SOURCE_MISMATCH', true)
  }
}

export function validateWidgetDescriptor(action: WidgetAction, frame: LiveFrame,
    snapshot: StateSnapshot): AppActorTurnCall[] {
  validateWidgetSource(action, snapshot)
  if (!frame.live || frame.projectId !== action.appId.split('/')[0] || frame.versionId !== action.versionId ||
      frame.dimension !== action.subtype || frame.sourceVersion === undefined ||
      !sourceMatches(frame.sourceVersion, snapshot, action.versionId)) {
    throw new WidgetActionValidationError('FRAME_MISMATCH', true)
  }
  let call = (value: RuntimeValue): AppActorTurnCall => {
    return { entry: action.actionId, args: [value], useState: true }
  }
  let params = action.params
  for (let descriptor of frame.actions) {
    if (descriptor.kind === 'TOUCH_ACTION') {
      if (action.actionId === TOUCH_ACTION && exactParams(params, ['value']) && params.value === 0) { return [] }
    } else if (descriptor.handler === action.actionId && action.actionId !== TOUCH_ACTION) {
      if (descriptor.kind === 'fixed' && exactParams(params, ['value']) &&
          Number.isFinite(descriptor.value) && typeof params.value === 'number' && params.value === descriptor.value) {
        return [call(new VeraNumberValue(params.value))]
      }
      if (descriptor.kind === 'switch' && exactParams(params, ['on']) && typeof params.on === 'boolean') {
        return [call(new VeraBooleanValue(params.on))]
      }
      if (descriptor.kind === 'surface' && exactParams(params, ['x', 'y']) &&
          Number.isFinite(descriptor.width) && descriptor.width > 0 &&
          Number.isFinite(descriptor.height) && descriptor.height > 0 &&
          typeof params.x === 'number' && Number.isFinite(params.x) && params.x >= 0 && params.x <= descriptor.width &&
          typeof params.y === 'number' && Number.isFinite(params.y) && params.y >= 0 && params.y <= descriptor.height) {
        return [call(pointerValue('down', 0, params.x, params.y)), call(pointerValue('up', 0, params.x, params.y))]
      }
    }
  }
  throw new WidgetActionValidationError('DESCRIPTOR_MISMATCH')
}
