import { describeCatalogForPrompt } from '../VeraUiCatalog'

/** When all components are described there is no need to offer catalogue lookup. */
const UI_TOOL_NOTE: string = 'The list above is what this app is likely to need. Before writing a ui.*\nconstructor that is not in it, call find_ui_component with what it must show or\ndo; never write one you were not shown.\n'

export class GenerationResources {
  readonly language: string
  private readonly skill: string

  constructor(skill: string) {
    this.skill = skill
    this.language = this.renderSystemPrompt(null)
  }

  renderSystemPrompt(selected: Set<string> | null): string {
    return this.skill
      .replace('{{UI_CATALOG}}', describeCatalogForPrompt(selected))
      .replace('{{UI_TOOL_NOTE}}\n', selected === null ? '' : UI_TOOL_NOTE)
  }
}
