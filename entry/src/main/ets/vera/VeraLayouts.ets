/**
 * Screen layouts: a layout names slots, and each slot says which fragment kinds it accepts, how many
 * it holds and whether it must be filled. A composition's blocks are placed into the slots by what
 * each slot accepts, so no per-block "which slot" question is needed -- accepts lists are disjoint
 * on purpose.
 *
 * A placement that breaks a rule (a required slot empty, a slot over its max, a kind no slot takes)
 * is not repaired: arrangeInLayout returns null and the caller keeps the plain top-to-bottom order.
 */

export class LayoutSlot {
  name: string
  /** Fragment kinds this slot takes; ['*'] takes any kind no earlier slot of the layout accepts by name. */
  accepts: string[]
  max: number
  required: boolean
  constructor(name: string, accepts: string[], max: number, required: boolean) {
    this.name = name
    this.accepts = accepts
    this.max = max
    this.required = required
  }
}

export class LayoutSpec {
  id: string
  /** What the layout is for, in words. */
  criteria: string
  slots: LayoutSlot[]
  constructor(id: string, criteria: string, slots: LayoutSlot[]) {
    this.id = id
    this.criteria = criteria
    this.slots = slots
  }
}

export const LAYOUT_STACK: string = 'stack'

export function layouts(): LayoutSpec[] {
  return [
    new LayoutSpec(LAYOUT_STACK, 'Independent parts one under another; nothing on the screen depends on another part',
      [new LayoutSlot('main', ['*'], 4, true)]),
    new LayoutSpec('master_detail', 'A list of items where choosing one shows its details in another part of the screen',
      [
        new LayoutSlot('filter', ['filter_box'], 1, false),
        new LayoutSlot('list', ['master_list'], 1, true),
        new LayoutSlot('detail', ['detail_view'], 1, true),
        new LayoutSlot('extra', ['*'], 2, false)
      ]),
    new LayoutSpec('log_report', 'Records the person enters one at a time, each for one of several named people or categories, with figures worked out from them: totals, averages, who is above or below, who should pay whom',
      [
        new LayoutSlot('log', ['record_log'], 1, true),
        new LayoutSlot('figures', ['number_strip'], 1, false),
        new LayoutSlot('breakdown', ['breakdown_table', 'series_chart'], 2, false),
        new LayoutSlot('result', ['settle_up'], 1, false),
        new LayoutSlot('extra', ['*'], 2, false)
      ]),
    new LayoutSpec('itinerary_day', 'An ordered list of places or steps with times, each marked reached one by one, optionally opened in the maps app or added to the phone calendar: a day plan, a tour, a route of stops',
      [
        new LayoutSlot('route', ['itinerary'], 1, true),
        new LayoutSlot('progress', ['progress_line', 'list_summary'], 1, false),
        new LayoutSlot('extra', ['*'], 2, false)
      ]),
    new LayoutSpec('progress_list', 'A checklist with summary numbers about how many of its items are done',
      [
        new LayoutSlot('summary', ['list_summary'], 1, false),
        new LayoutSlot('list', ['checklist'], 1, true),
        new LayoutSlot('extra', ['*'], 2, false)
      ])
  ]
}

export function findLayout(id: string): LayoutSpec | null {
  for (let spec of layouts()) { if (spec.id === id) { return spec } }
  return null
}

/**
 * Places `kinds` (one per section, 'none' for an empty one) into the layout's slots and returns them
 * in slot order, empty sections dropped, or null when the placement breaks a slot rule. The order
 * inside a slot is the order of `kinds`. Kinds are returned as indices into `kinds`, so the caller
 * can reorder whatever it keeps per section (slot values, picks) the same way.
 */
export function arrangeInLayout(layoutId: string, kinds: string[]): number[] | null {
  let layout = findLayout(layoutId)
  if (layout === null) { return null }
  let taken: boolean[] = []
  for (let i = 0; i < kinds.length; i++) { taken.push(kinds[i] === 'none') }
  let order: number[] = []
  // Named slots first, so a wildcard slot only gets what no named slot wants.
  let pass: number[] = []
  for (let s = 0; s < layout.slots.length; s++) { if (layout.slots[s].accepts.indexOf('*') < 0) { pass.push(s) } }
  for (let s = 0; s < layout.slots.length; s++) { if (layout.slots[s].accepts.indexOf('*') >= 0) { pass.push(s) } }
  let bySlot: number[][] = []
  for (let s = 0; s < layout.slots.length; s++) { bySlot.push([]) }
  for (let s of pass) {
    let slot = layout.slots[s]
    let wildcard = slot.accepts.indexOf('*') >= 0
    for (let i = 0; i < kinds.length; i++) {
      if (taken[i]) { continue }
      if (wildcard || slot.accepts.indexOf(kinds[i]) >= 0) {
        if (bySlot[s].length >= slot.max) { return null }
        bySlot[s].push(i)
        taken[i] = true
      }
    }
  }
  for (let i = 0; i < kinds.length; i++) { if (!taken[i]) { return null } }
  for (let s = 0; s < layout.slots.length; s++) {
    if (layout.slots[s].required && bySlot[s].length === 0) { return null }
    for (let i of bySlot[s]) { order.push(i) }
  }
  return order
}
