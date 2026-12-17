import { Project, ProjectSummary, store } from '../vera/ProjectStore'
import { projectOperations, ProjectOperationStatus } from '../vera/ProjectOperations'
import { refreshProjectListForms } from '../vera/FormUpdater'
import { formBindings, refreshFormBindings } from '../vera/FormBindings'
import { AbilityContext } from '../vera/VeraPermissions'
import { common } from '@kit.AbilityKit'
import { app } from './AppStyle'

export class ProjectNavParams {
  projectId: string = ''
}

/** A project and what its row shows of it. */
export class ProjectRow {
  project: Project = new Project()
  summary: ProjectSummary = new ProjectSummary()
  /** Cards on the home screen that show it. */
  cards: number | null = null
}

/** Newest work first: by when a project's latest version was saved, or when it was made if it has none. */
export function loadProjectRows(): ProjectRow[] {
  let rows: ProjectRow[] = []
  for (let project of store.listProjects()) {
    let row = new ProjectRow()
    row.project = project
    row.summary = store.summaryOf(project)
    rows.push(row)
  }
  rows.sort((a: ProjectRow, b: ProjectRow): number => b.summary.updatedAt - a.summary.updatedAt)
  return rows
}

export async function loadProjectCardRows(rows: ProjectRow[]): Promise<ProjectRow[]> {
  let context: common.UIAbilityContext | null = AbilityContext.value
  if (context === null) { throw new Error('Main ability context is unavailable') }
  await refreshFormBindings(context)
  let cards: Record<string, number> = formBindings.countsByProject()
  return rows.map((row: ProjectRow): ProjectRow => {
    let updated = new ProjectRow()
    updated.project = row.project
    updated.summary = row.summary
    updated.cards = cards[row.project.id] || 0
    return updated
  })
}

export async function reloadProjectRows(isCurrent: () => boolean,
  publish: (rows: ProjectRow[] | null, rowsUnavailable: boolean, cardsUnavailable: boolean) => void): Promise<void> {
  if (!isCurrent()) { return }
  let rows: ProjectRow[]
  try {
    rows = loadProjectRows()
  } catch (e) {
    if (isCurrent()) { publish(null, true, false) }
    console.error('Read project rows failed: ' + (e as Error).message)
    return
  }
  if (!isCurrent()) { return }
  publish(rows, false, false)
  try {
    let updated: ProjectRow[] = await loadProjectCardRows(rows)
    if (isCurrent()) { publish(updated, false, false) }
  } catch (e) {
    if (isCurrent()) { publish(null, false, true) }
    console.error('Read card status failed: ' + (e as Error).message)
  }
}

/** The rows, handed to a LazyForEach so only the ones on screen build their picture. */
export class RowSource implements IDataSource {
  rows: ProjectRow[] = []
  private listeners: DataChangeListener[] = []

  totalCount(): number { return this.rows.length }
  getData(index: number): ProjectRow { return this.rows[index] }
  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) { this.listeners.push(listener) }
  }
  unregisterDataChangeListener(listener: DataChangeListener): void {
    const at = this.listeners.indexOf(listener)
    if (at >= 0) { this.listeners.splice(at, 1) }
  }
  replace(rows: ProjectRow[]): void {
    this.rows = rows
    for (const l of this.listeners) { l.onDataReloaded() }
  }
}

/** A delete under way: a second confirmation made before it ends does nothing. */
let deleteInFlight: boolean = false

/** Asks, then deletes the project with its shortcut and forms; `done` runs after either way, with whether the project is gone. */
export function confirmDeleteProject(ui: UIContext, id: string, done: (deleted: boolean) => void): void {
  let project = store.getProject(id)
  if (project === null) { return }
  ui.showAlertDialog({
    title: 'Delete mini-app?',
    message: 'Delete "' + project.name + '" and all its saved versions and data? This cannot be undone.',
    primaryButton: {
      value: 'Cancel',
      action: () => {}
    },
    secondaryButton: {
      value: 'Delete',
      fontColor: app.danger,
      action: () => { deleteProject(ui, id, done) }
    }
  })
}

async function deleteProject(ui: UIContext, id: string, done: (deleted: boolean) => void): Promise<void> {
  if (deleteInFlight) { return }
  deleteInFlight = true
  let context = (): common.UIAbilityContext => ui.getHostContext() as common.UIAbilityContext
  let status: ProjectOperationStatus = ProjectOperationStatus.Failed
  try {
    status = await projectOperations.deleteProject(context, id)
  } finally {
    deleteInFlight = false
  }
  done(status === ProjectOperationStatus.Success || status === ProjectOperationStatus.NotFound ||
    status === ProjectOperationStatus.ProjectDeletedShortcutRemovalFailed)
  refreshProjectListForms()
  if (status !== ProjectOperationStatus.Success) {
    const message = status === ProjectOperationStatus.ProjectDeletedShortcutRemovalFailed ?
      'Mini-application was deleted, but its shortcut cannot be removed.' : 'Error deleting mini-app.'
    try {
      ui.getPromptAction().showToast({ message: message })
    } catch (toastError) {
      console.error('Show deletion error failed: ' + (toastError as Error).message)
    }
  }
}

/** Tile colours for the home strip; a project keeps the one its id picks. */
const TILE_TINTS: string[] = ['#331F9D6B', '#33E0892B', '#335B4CF0', '#330E8FA8', '#33E5533D', '#33D6336C', '#33A0700F', '#333B4A5C']

export function tileTint(id: string): string {
  let h = 0
  for (let i = 0; i < id.length; i++) { h = (h * 31 + id.charCodeAt(i)) % 997 }
  return TILE_TINTS[h % TILE_TINTS.length]
}
