import { formBindingData } from '@kit.FormKit'
import { common, contextConstant } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { WidgetSnapshotReader } from '../runtime/WidgetSnapshotStore'
import { buildWidgetFrame, prepareWidgetFrame, createWidgetFrameBudget, placeholderFrame,
  WidgetFrameProgram, WidgetFrameError, LIVE_MAX_JSON } from '../runtime/WidgetFrameBuilder'
import { cardJsonBytes } from '../widget/CardModel'
import { compactWidgetDelivery } from '../widget/WidgetAction'
import { store, STATE_MAX_BYTES } from './ProjectStore'
import { formBindings } from './FormBindings'
import { FormProjectStateReader, ProjectCommittedReadOnlyPort } from './ProjectStateMigration'
import { StateIo, LoadResult } from '../runtime/StateIo'
import { statePayloadBytes } from '../runtime/StateFileFormat'
import { LiveFrame, WidgetSession, compactFrame } from './VeraLiveWidget'
import { veraStateStamp } from './VeraStateStamp'
import { StateLifecycleDiag } from '../runtime/trace/StageTrace'

class FormCommittedStateIo implements ProjectCommittedReadOnlyPort {
  private io: StateIo

  constructor(root: string) {
    this.io = new StateIo(root, { directoryFsync: 'REQUIRED' })
  }

  readCommittedReadOnly(appId: string, expectedStamp: string): LoadResult {
    const operation = StateLifecycleDiag.operation()
    const started = StateLifecycleDiag.now()
    StateLifecycleDiag.emit('FORM', 'READ_BEGIN', operation)
    try {
      const result = this.io.readCommittedReadOnly(appId, expectedStamp)
      StateLifecycleDiag.emit('FORM', 'READ_END', operation, result.kind, StateLifecycleDiag.elapsed(started),
        undefined, result.matchingStamp)
      return result
    } catch (error) {
      StateLifecycleDiag.emit('FORM', 'READ_END', operation, 'REJECTED', StateLifecycleDiag.elapsed(started))
      throw error as Error
    }
  }
}

export function liveFrame(projectId: string, dimension: number = 2): LiveFrame {
  let fallback = new LiveFrame()
  fallback.projectId = projectId
  fallback.dimension = dimension
  if (projectId.length === 0) { fallback.status = 'Tap to choose an app'; return fallback }
  let project = store.getProject(projectId)
  if (project === null) {
    fallback.title = 'App removed'
    fallback.projectId = ''
    return fallback
  }
  fallback.title = project.name
  fallback.icon = project.icon
  let version = store.getLatestVersion(projectId)
  if (version === null || version.vbc2.length === 0) { fallback.status = 'Open project'; return fallback }
  try {
    let reader = new FormProjectStateReader(new FormCommittedStateIo(store.stateRoot()))
    let stamp = veraStateStamp(version.vbc2)
    let result = reader.loadStateResult(projectId, version.id, stamp)
    if (result.kind !== 'READY' || result.stamp !== stamp || !result.encodedState) {
      fallback.status = result.kind === 'UNAVAILABLE' || result.kind === 'LOST' ?
        result.code || 'Committed state unavailable; open app' : 'Open app to initialize state'
      return fallback
    }
    if (statePayloadBytes(result.encodedState).byteLength > STATE_MAX_BYTES) { throw new Error('PROJECT_READ_LIMIT') }
    let session = new WidgetSession(version.vbc2, version.id, result.encodedState, store.runtimeFlags())
    return session.frame(projectId, project.name, project.icon, dimension)
  } catch (e) {
    fallback.status = (e as Error).message
    console.error('VERA-FORM render: ' + fallback.status)
    return fallback
  }
}

export const STRICT_FORM_RENDER_ENABLED: boolean = true
export const FORM_RENDER_BUDGET_MS: number = 2000
let snapshotReader: WidgetSnapshotReader | null = null
let snapshotContext: common.Context | null = null

export function formRenderNow(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)
}

export function withinFormRenderBudget(started: number, now: number = formRenderNow()): boolean {
  return Number.isFinite(started) && Number.isFinite(now) && now >= started && now - started < FORM_RENDER_BUDGET_MS
}

export function initFormSnapshotReader(context: common.Context): void {
  if (!STRICT_FORM_RENDER_ENABLED || snapshotReader !== null) { return }
  let stage = 'context'
  try {
    let dedicated = context.createModuleContext('entry')
    if (dedicated === context) { throw new Error('EL1 cache requires a dedicated context') }
    dedicated.area = contextConstant.AreaMode.EL1
    snapshotContext = dedicated
    stage = 'reader'
    snapshotReader = new WidgetSnapshotReader(snapshotContext.cacheDir)
  } catch (_error) {
    snapshotReader = null
    try {
      hilog.warn(0, 'VERA-FORM', '%{public}s', JSON.stringify({
        event: 'CACHE_READER_INIT_FAILED', stage: stage,
        code: stage === 'context' ? 'EL1_CONTEXT_UNAVAILABLE' : 'SNAPSHOT_READER_UNAVAILABLE'
      }))
    } catch (_diagnosticError) {}
  }
}

function strictFormBinding(projectId: string, formId: string, update: boolean,
    started: number): formBindingData.FormBindingData | null {
  let dimension = formId.length > 0 ? formBindings.dimensionFor(formId) : 2
  let fallback = placeholderFrame(dimension, '')
  fallback.projectId = projectId
  let appId = ''
  let cached: LiveFrame | null = null
  let cacheRead = false
  let last = started
  let remaining = (): number => {
    let now = formRenderNow()
    if (!Number.isFinite(now) || now < last || !Number.isFinite(started)) { throw new WidgetFrameError('OVERRUN') }
    last = now
    let left = FORM_RENDER_BUDGET_MS - (now - started)
    if (left <= 0) { throw new WidgetFrameError('OVERRUN') }
    return left
  }
  let readCache = (): LiveFrame | null => {
    if (!cacheRead) {
      cacheRead = true
      if (snapshotReader !== null && appId.length > 0) {
        cached = snapshotReader.read(appId, dimension)?.frame || null
      }
    }
    return cached
  }
  let binding = (frame: LiveFrame): formBindingData.FormBindingData => {
    let compact = compactWidgetDelivery(frame, formId, util.generateRandomUUID(),
      frame.sourceVersion !== undefined ? util.generateRandomUUID() : '')
    if (cardJsonBytes(JSON.stringify(compact)) > LIVE_MAX_JSON) { throw new WidgetFrameError('CARD_LIMIT') }
    return formBindingData.createFormBindingData(compact)
  }
  try {
    let frame = fallback
    if (projectId.length === 0) { fallback.status = 'Tap to choose an app' }
    else {
      let project = store.getProject(projectId)
      if (project === null) { fallback.title = 'App removed'; fallback.projectId = '' }
      else {
        fallback.title = project.name
        let version = store.getLatestVersion(projectId)
        if (version !== null && version.vbc2.length > 0) {
          appId = projectId + '/' + version.id
          fallback.versionId = version.id
          remaining()
          let stamp = veraStateStamp(version.vbc2)
          let reader = new FormProjectStateReader(new FormCommittedStateIo(store.stateRoot()))
          let result = reader.loadStateResult(projectId, version.id, stamp)
          remaining()
          if (result.kind === 'UNAVAILABLE') { frame = readCache() || fallback }
          else if (result.kind === 'READY' && result.stamp === stamp && result.encodedState) {
            let hit = result.format === 'FORMAT2' && result.header !== undefined ? readCache() : null
            remaining()
            if (hit !== null && hit.sourceVersion !== undefined &&
                hit.sourceVersion.revision === result.header!.revision &&
                hit.sourceVersion.stamp === stamp && hit.sourceVersion.versionId === version.id) {
              frame = hit
            } else {
              if (statePayloadBytes(result.encodedState).byteLength > STATE_MAX_BYTES) { throw new WidgetFrameError('INVALID_STATE') }
              let program: WidgetFrameProgram = { appId: appId, projectId: projectId, versionId: version.id,
                title: project.name, icon: project.icon, vbc2: version.vbc2 }
              let budget = createWidgetFrameBudget({ deadlineMs: Math.min(100, remaining()), now: formRenderNow })
              let prepared = prepareWidgetFrame(program, result.encodedState, {
                vmGeneration: result.format === 'FORMAT2' ? result.header!.vmGeneration : 0,
                revision: result.format === 'FORMAT2' ? result.header!.revision : 0,
                stamp: stamp, stateDigest: result.format === 'FORMAT2' ? undefined : ''
              }, { budget: budget })
              frame = buildWidgetFrame(prepared, dimension, { budget: budget })
            }
          }
        }
      }
    }
    remaining()
    let data = binding(frame)
    remaining()
    return data
  } catch (error) {
    let overrun = error instanceof WidgetFrameError && error.result === 'OVERRUN'
    try { remaining() } catch (_error) { overrun = true }
    if (update && (overrun || error instanceof WidgetFrameError && error.result === 'CARD_LIMIT')) { return null }
    if (overrun) {
      try {
        let frame = readCache()
        if (frame !== null) { return binding(frame) }
      } catch (_error) {}
    }
    fallback = placeholderFrame(dimension, fallback.versionId)
    fallback.projectId = projectId
    return binding(fallback)
  }
}

export function liveBinding(projectId: string, formId: string = '',
    started: number = formRenderNow()): formBindingData.FormBindingData {
  if (STRICT_FORM_RENDER_ENABLED) { return strictFormBinding(projectId, formId, false, started)! }
  let frame = liveFrame(projectId, formId.length > 0 ? formBindings.dimensionFor(formId) : 2)
  frame.formId = formId
  return formBindingData.createFormBindingData(compactFrame(frame))
}

const TAP_REFUSAL_STATUS: string = 'Open app to interact; widget actions unavailable'

interface TapRefusalBinding {
  status: string
}

export async function liveFormTap(formId: string, message: string,
    started: number = formRenderNow()): Promise<LiveRefresh> {
  if (STRICT_FORM_RENDER_ENABLED) {
    if (!withinFormRenderBudget(started)) { return suppressedRefresh() }
    let refusal: TapRefusalBinding = { status: TAP_REFUSAL_STATUS }
    if (cardJsonBytes(JSON.stringify(refusal)) > LIVE_MAX_JSON) { return suppressedRefresh() }
    let binding = formBindingData.createFormBindingData(refusal)
    if (!withinFormRenderBudget(started)) { return suppressedRefresh() }
    return new LiveRefresh(binding)
  }
  let frame = liveFrame(formBindings.projectFor(formId), formBindings.dimensionFor(formId))
  frame.formId = formId
  try {
    let params = JSON.parse(message) as Record<string, Object>
    if (params !== null && typeof params['seq'] === 'string') { frame.seq = params['seq'] as string }
  } catch (_error) {}
  frame.status = TAP_REFUSAL_STATUS
  return new LiveRefresh(formBindingData.createFormBindingData(compactFrame(frame)))
}

export class LiveRefresh {
  binding: formBindingData.FormBindingData
  publish: boolean = true
  constructor(binding: formBindingData.FormBindingData) { this.binding = binding }
}

function suppressedRefresh(): LiveRefresh {
  let result = new LiveRefresh(formBindingData.createFormBindingData('{}'))
  result.publish = false
  return result
}

export async function liveFormRefresh(formId: string, started: number = formRenderNow()): Promise<LiveRefresh> {
  let projectId = formBindings.projectFor(formId)
  if (STRICT_FORM_RENDER_ENABLED) {
    let binding = strictFormBinding(projectId, formId, true, started)
    return binding === null ? suppressedRefresh() : new LiveRefresh(binding)
  }
  return new LiveRefresh(liveBinding(projectId, formId))
}
