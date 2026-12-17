export class AppRouteParams {
  projectId: string = ''
  versionId: string = ''
  vbc2: string = ''
  shortcutMode: string = ''
  launchError: string = ''
  baseVersionId: string = ''
  chatId: string = ''
  prompt: string = ''
  run: string = ''
  fromList: string = ''
  /** generate: '1' opens Make widget on the version baseVersionId names. */
  makeWidget: string = ''
  /** generate with makeWidget: '1' writes a new widget from nothing in place of the one the app has (Redo). */
  widgetFresh: string = ''
  /** widgetBind: the home-screen card to choose an app for. */
  formId: string = ''
}

export class AppNavigationSession {
  pathStack: NavPathStack | null = null
  onReady: () => void = (): void => {}
  onProjectRefresh: (projectId: string, current: () => boolean) => void = (): void => {}
  private active: boolean = true
  private foreground: boolean = false
  private visibleProject: AppRouteParams | null = null
  private refreshGeneration: number = 0

  attach(pathStack: NavPathStack): void {
    if (!this.active) { return }
    if (this.pathStack !== pathStack) { this.clearVisibleProject() }
    this.pathStack = pathStack
    this.onReady()
  }

  detach(pathStack: NavPathStack): void {
    if (this.pathStack !== pathStack) { return }
    this.pathStack = null
    this.clearVisibleProject()
  }

  invalidate(): void {
    this.active = false
    this.pathStack = null
    this.clearVisibleProject()
    this.onReady = (): void => {}
    this.onProjectRefresh = (): void => {}
  }

  projectShown(params: AppRouteParams): void {
    if (params.projectId.length === 0 || !this.isTopDestination(params) || this.visibleProject === params) { return }
    this.visibleProject = params
    this.refreshGeneration++
    this.refreshVisibleProject()
  }

  projectHidden(params: AppRouteParams): void {
    if (this.visibleProject === params) { this.clearVisibleProject() }
  }

  setForeground(foreground: boolean): void {
    if (!this.active || this.foreground === foreground) { return }
    this.refreshGeneration++
    this.foreground = foreground
    if (foreground) { this.refreshVisibleProject() }
  }

  private clearVisibleProject(): void {
    this.visibleProject = null
    this.refreshGeneration++
  }

  private isTopDestination(params: AppRouteParams): boolean {
    let stack = this.pathStack
    if (stack === null || stack.size() === 0) { return false }
    return stack.getParamByIndex(stack.size() - 1) === params
  }

  private refreshVisibleProject(): void {
    const params = this.visibleProject
    if (params === null) { return }
    const projectId = params.projectId
    const generation = this.refreshGeneration
    const current = (): boolean => this.active && this.foreground && this.refreshGeneration === generation &&
      params.projectId === projectId && this.isTopDestination(params)
    if (current()) { this.onProjectRefresh(projectId, current) }
  }
}

export function returnToLibrary(pathStack: NavPathStack): void {
  // Return to the root without duplicating navigation entries.
  const index = pathStack.getAllPathName().indexOf('library');
  if (index >= 0) {
    pathStack.popToName('library')
  } else if (pathStack.size() > 0) {
    // Reset to the library only when the stack is not empty.
    pathStack.clear(false)
    pathStack.pushPath({ name: 'library', param: new AppRouteParams() }, false)
  }
}
