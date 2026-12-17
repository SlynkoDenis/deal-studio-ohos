import { store } from './ProjectStore'
import { formBindings, setFormRemoved } from './FormBindings'
import { veraStateStamp } from './VeraStateStamp'
import type { LiveFrame, WidgetSourceVersion } from '../widget/CardModel'
import type { CardReadIdentity } from './FormCardFrames'

export interface SourceCardHold {
  release: () => void
}

export interface CardRequest {
  number: number
  source: boolean
  allowed: Set<string> | null
  removed: Set<string>
}

export interface CardPublication {
  request: number
  source: boolean
  tail: Promise<void>
  retired: boolean
}

interface DeliveredCardVersion {
  projectId: string
  dimension: number
  createdAt: number
  title: string
  icon: string
  sourceVersion: WidgetSourceVersion
}

const sourceCardHolds: Map<string, Set<SourceCardHold>> = new Map<string, Set<SourceCardHold>>()
const activeRequests: Set<CardRequest> = new Set<CardRequest>()
const cardPublications: Map<string, CardPublication> = new Map<string, CardPublication>()
const deliveredCardVersions: Map<string, DeliveredCardVersion> = new Map<string, DeliveredCardVersion>()
let cardRefreshRequest: number = 0

export function beginCardRequest(source: boolean = false): CardRequest {
  setFormRemoved(retirePublication)
  let request: CardRequest = { number: ++cardRefreshRequest, source: source, allowed: null,
    removed: source ? new Set<string>() : new Set<string>(sourceCardHolds.keys()) }
  activeRequests.add(request)
  return request
}

export function endCardRequest(request: CardRequest): void { activeRequests.delete(request) }

function retirePublication(formId: string, ordinaryOnly: boolean = false): void {
  if (!ordinaryOnly) { deliveredCardVersions.delete(formId) }
  for (let request of activeRequests) {
    if (!ordinaryOnly || !request.source) { request.removed.add(formId) }
  }
  const publication = cardPublications.get(formId)
  if (publication === undefined || ordinaryOnly && publication.source) { return }
  publication.retired = true
  let tail = publication.tail
  tail.then((): void => {
    if (cardPublications.get(formId) === publication && publication.tail === tail && publication.retired) {
      cardPublications.delete(formId)
    }
  })
}

export function requestAllowsCard(formId: string, request: CardRequest): boolean {
  return !request.removed.has(formId) && (request.allowed === null || request.allowed.has(formId))
}

export function reservePublication(formId: string, request: CardRequest): CardPublication | null {
  if (!requestAllowsCard(formId, request)) { return null }
  let previous = cardPublications.get(formId)
  if (previous !== undefined && previous.request > request.number) { return null }
  let publication: CardPublication = { request: request.number, source: request.source,
    tail: previous === undefined ? Promise.resolve() : previous.tail, retired: false }
  cardPublications.set(formId, publication)
  return publication
}

export function publicationCurrent(formId: string, publication: CardPublication): boolean {
  return cardPublications.get(formId) === publication && !publication.retired
}

export async function publicationWork<T>(publication: CardPublication | null,
    work: (ready: Promise<void>) => Promise<T>): Promise<T> {
  if (publication === null) { return work(Promise.resolve()) }
  let ready = publication.tail
  let release: () => void = (): void => {}
  let completed = new Promise<void>((resolve): void => { release = resolve })
  publication.tail = ready.then((): Promise<void> => completed)
  try { return await work(ready) }
  finally { release() }
}

export function holdSourceCardForPublication(formId: string, onReleased: (formId: string) => void): SourceCardHold {
  retirePublication(formId, true)
  let holds = sourceCardHolds.get(formId)
  if (holds === undefined) { holds = new Set<SourceCardHold>(); sourceCardHolds.set(formId, holds) }
  let released = false
  let hold: SourceCardHold = { release: (): void => {
    if (released) { return }
    released = true
    holds!.delete(hold)
    if (holds!.size === 0 && sourceCardHolds.get(formId) === holds) {
      sourceCardHolds.delete(formId)
      onReleased(formId)
    }
  } }
  holds.add(hold)
  return hold
}

export function sourceCardAllowed(formId: string, hold?: SourceCardHold): boolean {
  let holds = sourceCardHolds.get(formId)
  return hold === undefined ? holds === undefined : holds !== undefined && holds.has(hold)
}

function deliveredTargetCurrent(formId: string, delivered: DeliveredCardVersion): boolean {
  if (formBindings.projectFor(formId) !== delivered.projectId ||
      formBindings.dimensionFor(formId) !== delivered.dimension) { return false }
  let project = store.getProject(delivered.projectId)
  let version = project !== null ? store.getLatestVersion(delivered.projectId) : null
  return project !== null && project.createdAt === delivered.createdAt && project.name === delivered.title &&
    project.icon === delivered.icon && version !== null && version.id === delivered.sourceVersion.versionId &&
    veraStateStamp(version.vbc2) === delivered.sourceVersion.stamp
}

export function alreadyDelivered(identity: CardReadIdentity, frame: LiveFrame): boolean {
  let delivered = deliveredCardVersions.get(identity.formId)
  let source = frame.sourceVersion
  if (delivered === undefined || source === undefined || !deliveredTargetCurrent(identity.formId, delivered)) { return false }
  let previous = delivered.sourceVersion
  return previous.vmGeneration === source.vmGeneration && previous.revision === source.revision &&
    previous.versionId === source.versionId && previous.stamp === source.stamp && previous.stateDigest === source.stateDigest
}

export function rememberDelivered(identity: CardReadIdentity, frame: LiveFrame): void {
  let source = frame.sourceVersion
  let project = store.getProject(identity.projectId)
  if (source === undefined || project === null) { deliveredCardVersions.delete(identity.formId); return }
  let version: WidgetSourceVersion = { vmGeneration: source.vmGeneration, revision: source.revision,
    versionId: source.versionId, stamp: source.stamp, stateDigest: source.stateDigest }
  let delivered: DeliveredCardVersion = { projectId: identity.projectId, dimension: identity.dimension,
    createdAt: project.createdAt, title: identity.program.title, icon: identity.program.icon, sourceVersion: version }
  deliveredCardVersions.set(identity.formId, delivered)
}

export function forgetDeliveredCards(matches: (appId: string) => boolean): void {
  for (let formId of deliveredCardVersions.keys()) {
    let delivered = deliveredCardVersions.get(formId)!
    if (matches(delivered.projectId + '/' + delivered.sourceVersion.versionId)) { deliveredCardVersions.delete(formId) }
  }
}

export function pruneCardPublications(running: Set<string>): void {
  for (let request of activeRequests) {
    if (request.allowed === null) { request.allowed = new Set<string>(running) }
    else {
      for (let formId of request.allowed) { if (!running.has(formId)) { request.allowed.delete(formId) } }
    }
  }
  for (let formId of cardPublications.keys()) {
    if (!running.has(formId)) { retirePublication(formId) }
  }
  for (let formId of deliveredCardVersions.keys()) {
    if (!running.has(formId) || !deliveredTargetCurrent(formId, deliveredCardVersions.get(formId)!)) {
      deliveredCardVersions.delete(formId)
    }
  }
}
