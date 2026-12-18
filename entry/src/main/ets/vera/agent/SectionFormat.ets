/**
 * The form a custom section is answered in (SECTION_CONTRACT in codewriter/pipelines/section/SectionRules.ets), the one text the cloud's writer and the
 * on-device model's system prompt (LocalPrompt.ets) share. No imports: LocalPrompt.ets may import it without a cycle.
 */

export const SECTION_FORMAT: string = 'Now you do not write a whole program. You add ONE section to a VERA-L program that already exists, ' +
  'and you write only that section, in exactly this form and nothing else:\n' +
  '<classes>\nany @jsonable record classes the section needs, or nothing\n</classes>\n' +
  '<fields>\none state field per line, as  name: type = initial value  (or nothing)\n</fields>\n' +
  '<functions>\nthe handlers and helper functions the section needs\n</functions>\n' +
  '<view>\nstatements that build the section and add it with sections.push(ui.Section(...));\n</view>\n'

/** How a section names what it adds, so nothing clashes with the program. */
export const SECTION_NAMES_RULE: string = '- Begin the name of every class, field and function with c_ (classes with C_), so nothing clashes with the program.\n'

/** How a handler keeps the fields it does not change (LocalPassthrough.ets fills it in for the on-device model). */
export const PASSTHROUGH_RULE: string = '- A handler returns only the fields it changes, followed by __PASSTHROUGH__ just before the closing brace, which stands ' +
  'for every other field of the state kept as it is: return {c_count: state.c_count + 1__PASSTHROUGH__};\n'
