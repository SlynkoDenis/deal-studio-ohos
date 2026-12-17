import { formBindingData } from '@kit.FormKit'
import { common, contextConstant } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { systemDateTime } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { WidgetSnapshotReader } from '../runtime/WidgetSnapshotStore'
import { buildWidgetFrame, prepareWidgetFrame, createWidgetFrameBudget, placeholderFrame, removedAppFrame,
  clockWidgetFrame, isClockWidgetError, WidgetFrameProgram, WidgetFrameError, LIVE_MAX_JSON } from '../runtime/WidgetFrameBuilder'
import { stateDigestOf } from '../runtime/WidgetFrameDigest'
import { cardJsonBytes } from '../widget/CardModel'
import { compactWidgetDelivery } from '../widget/WidgetAction'
import { store, STATE_MAX_BYTES } from './ProjectStore'
import { formBindings } from './FormBindings'
import { FormProjectStateReader, ProjectCommittedReadOnlyPort } from './ProjectStateMigration'
import { StateIo, LoadResult } from '../runtime/StateIo'
import { statePayloadBytes } from '../runtime/StateFileFormat'
import type { LiveFrame } from './VeraLiveWidget'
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
  if (snapshotReader !== null) { return }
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
    snapshotContext = null
    try {
      hilog.warn(0, 'VERA-FORM', '%{public}s', JSON.stringify({
        event: 'CACHE_READER_INIT_FAILED', stage: stage,
        code: stage === 'context' ? 'EL1_CONTEXT_UNAVAILABLE' : 'SNAPSHOT_READER_UNAVAILABLE'
      }))
    } catch (_diagnosticError) {}
  }
}

function bindingForFrame(frame: LiveFrame, formId: string): formBindingData.FormBindingData {
  let compact = compactWidgetDelivery(frame, formId, util.generateRandomUUID(),
    frame.sourceVersion !== undefined ? util.generateRandomUUID() : '')
  if (cardJsonBytes(JSON.stringify(compact)) > LIVE_MAX_JSON) { throw new WidgetFrameError('CARD_LIMIT') }
  return formBindingData.createFormBindingData(compact)
}

export function unboundLiveBinding(formId: string, dimension: number = 2): formBindingData.FormBindingData {
  let frame = placeholderFrame(dimension, '')
  frame.status = 'Tap to choose an app'
  return bindingForFrame(frame, formId)
}

class FormRefreshSource {
  projectId: string
  projectExists: boolean = false
  versionId: string = ''

  constructor(projectId: string) { this.projectId = projectId }

  current(): boolean {
    if (this.projectId.length === 0) { return true }
    let exists = store.getProject(this.projectId) !== null
    if (exists !== this.projectExists) { return false }
    if (!exists) { return true }
    let latest = store.getLatestVersion(this.projectId)
    return (latest === null ? '' : latest.id) === this.versionId
  }
}

function strictFormBinding(projectId: string, formId: string, update: boolean,
    started: number, source: FormRefreshSource | null = null): formBindingData.FormBindingData | null {
  let dimension: number
  try { dimension = formId.length > 0 ? formBindings.dimensionFor(formId) : 2 }
  catch (_error) {
    console.warn('VERA-FORM dimension unavailable')
    return update ? null : unboundLiveBinding(formId)
  }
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
  try {
    let frame = fallback
    if (projectId.length === 0) { fallback.status = 'Tap to choose an app' }
    else {
      let project = store.getProject(projectId)
      if (source !== null) { source.projectExists = project !== null }
      if (project === null) { frame = removedAppFrame(dimension) }
      else {
        fallback.title = project.name
        fallback.icon = project.icon
        let version = store.getLatestVersion(projectId)
        if (source !== null) { source.versionId = version === null ? '' : version.id }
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
              }, stateDigestOf, { budget: budget })
              frame = buildWidgetFrame(prepared, dimension, { budget: budget })
            }
          }
        }
      }
    }
    remaining()
    let data = bindingForFrame(frame, formId)
    remaining()
    return data
  } catch (error) {
    if (isClockWidgetError(error as Error)) {
      return bindingForFrame(clockWidgetFrame(dimension, fallback.versionId, projectId, fallback.title, fallback.icon), formId)
    }
    let overrun = error instanceof WidgetFrameError && error.result === 'OVERRUN'
    try { remaining() } catch (_error) { overrun = true }
    if (update && (overrun || error instanceof WidgetFrameError && error.result === 'CARD_LIMIT')) { return null }
    if (overrun) {
      try {
        let frame = readCache()
        if (frame !== null) { return bindingForFrame(frame, formId) }
      } catch (_error) {}
    }
    fallback = placeholderFrame(dimension, fallback.versionId)
    fallback.projectId = projectId
    return bindingForFrame(fallback, formId)
  }
}

export function liveBinding(projectId: string, formId: string = '',
    started: number = formRenderNow()): formBindingData.FormBindingData {
  return strictFormBinding(projectId, formId, false, started)!
}

export class LiveRefresh {
  binding: formBindingData.FormBindingData
  publish: boolean = true
  private source: FormRefreshSource | null

  constructor(binding: formBindingData.FormBindingData, source: FormRefreshSource | null = null) {
    this.binding = binding
    this.source = source
  }

  current(projectId: string): boolean {
    let source = this.source
    return source !== null && source.projectId === projectId && source.current()
  }
}

function suppressedRefresh(): LiveRefresh {
  let result = new LiveRefresh(formBindingData.createFormBindingData('{}'))
  result.publish = false
  return result
}

export async function strictFormRefresh(formId: string, started: number = formRenderNow()): Promise<LiveRefresh> {
  let projectId: string
  try { projectId = formBindings.projectFor(formId) }
  catch (_error) {
    console.warn('VERA-FORM binding unavailable')
    return suppressedRefresh()
  }
  let source = new FormRefreshSource(projectId)
  let binding = strictFormBinding(projectId, formId, true, started, source)
  if (binding === null || !withinFormRenderBudget(started) || !source.current()) { return suppressedRefresh() }
  return new LiveRefresh(binding, source)
}
