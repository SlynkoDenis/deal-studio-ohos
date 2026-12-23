import { SectionWriterRequest } from '../../routing/CodeRequestRouter'
import { foundTargets } from './SectionRules'
import { CATALOG, stylesFor } from '../../../VeraUiCatalog'
import { isScene } from '../../../VeraCompose'

const COMPONENTS: string[] = ['Section', 'SectionHeader', 'Column', 'Row', 'Text',
  'Button', 'ActionBar', 'TextField', 'NumberField', 'Toggle', 'Checkbox', 'Select', 'Slider',
  'ListGroup', 'ListItem', 'NumberListItem', 'Cell', 'Card', 'MetricGroup', 'NumberStat',
  'Progress', 'ProgressRing', 'Ticker', 'EmptyState', 'InsetBanner', 'Badge', 'Divider', 'Spacer']

export const COMPACT_SECTION_RULES: string = `Add only ONE contribution to the given VERA-L program. Output exactly four blocks: <classes>, <fields>, <functions>, <view>, in that order. Each has its matching closing tag. Leave unused blocks empty. Write actual code, never explanatory placeholder text.
Do not repeat the program, class AppState, init or view function. Do not duplicate existing fields, figures, lists or controls.
Prefix new classes C_ and new fields/functions c_. Persisted records use @jsonable class C_Name with typed fields only. Read existing state with state.field. A handler returns changed fields followed by __PASSTHROUGH__ before the final brace: return {c_count: state.c_count + 1__PASSTHROUGH__};
Declare every local with an explicit type: let n: number = 0;. Use number, string, boolean, typed arrays and record classes. No imports, const, arrow functions, ternary, ++, +=, map/filter or spread. Use if/else, for (let e: Entry of list), while, and array.length(), push. Never mutate state or its arrays. View is pure; use helpers to calculate values. Guard division and indices. Use === and !==.
Handlers take (state: AppState, value: number|string|boolean) with the actual control's payload type and return AppState. Every action names a real handler. Use only the listed UI constructors and exact styles/signatures. Display numeric values as ui.Text("default", ui.numberToString(n)), not a NumberText control. ui.When(condition, child) evaluates both arguments. ui.numberToString(n), ui.formatNumber(n, decimals), ui.dateToString(day), ui.durationToString(seconds), strings.contains(s, part), math.floor(n), math.round(n), math.abs(n), math.min(a,b), math.max(a,b) are available.
Build the section with sections.push(ui.Section(...)); add more sections only when needed. Do not invent data, SDK targets or contact details. For unavailable needs use <cannot need="exact need">Plain explanation</cannot>; if none can be done use <cannot>Plain explanation</cannot>. Do not invent sdk.call targets. The built-in Vera.Ask.text is allowed even without discovered targets: for suggestions, recipes, tips or questions based on user-entered data, ask at runtime from a button handler with sdk.call("Vera.Ask.text", ["prompt", prompt, "maxWords", "60"], "c_onAnswer"); show pending text, then show the returned string in c_onAnswer(state: AppState, value: string): AppState. Show an error answer as a retryable failure. Never call it from view or a ticker, or for deterministic calculations.
Example for a request to toggle a flag (adapt to the actual request):
<classes>
</classes>
<fields>
c_flag: boolean = false;
</fields>
<functions>
function c_flip(state: AppState, value: number): AppState { return {c_flag: !state.c_flag__PASSTHROUGH__}; }
</functions>
<view>
{
  sections.push(ui.Section("content", "", "", [ui.Button("primary", "Toggle flag", "c_flip", 0, true), ui.Text("default", ui.booleanToString(state.c_flag))]));
}
</view>
`

export function compactCatalogue(): string {
  let lines: string[] = []
  for (let component of CATALOG) {
    if (COMPONENTS.indexOf(component.name) < 0) { continue }
    let args = component.props.map(p => p.name + ':' + p.kind + (p.optional ? '?' : ''))
    let styles = stylesFor(component.nodeKind)
    lines.push('ui.' + component.name + '(' + args.join(', ') + ')' +
      (styles.length > 0 ? ' styles: ' + styles.join(' ') : ''))
  }
  return lines.join('\n')
}

/** The example intentionally targets ordinary sections without discovered platform
 * tools or whole-app navigation. Other sections retain their production prompt. */
export function compactSectionEligible(request: SectionWriterRequest): boolean {
  return request.appPlan === null && !request.needs.some((need: string): boolean => isScene(need)) &&
    foundTargets(request.phone).length === 0
}
