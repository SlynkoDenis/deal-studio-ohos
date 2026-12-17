import { appUsesWidgetError } from './VeraCompiler'
import { widgetReadsClock } from './WidgetClock'

/** Whether a program declares the home-screen widget, widget(state). */
export function hasWidgetFunction(source: string): boolean {
  return /\bfunction\s+widget\s*\(/.test(source)
}

export const WIDGET_NEEDS_RUN: string = 'needsRun'
export const WIDGET_UNAVAILABLE: string = 'unavailable'
export const WIDGET_NONE: string = 'none'
export const WIDGET_READY: string = 'ready'
export const WIDGET_PLACED: string = 'placed'
/** Cards are on the home screen, but the latest version, which they draw, has no widget: they show "Open app". */
export const WIDGET_BROKEN: string = 'broken'
/** The widget reads the clock, which the card refuses: it shows a status until the widget is made again. */
export const WIDGET_NEEDS_UPDATE: string = 'needsUpdate'

export class WidgetStatus {
  kind: string = WIDGET_NONE
  /** Why a widget cannot be made, for unavailable. */
  reason: string = ''
  canRefine: boolean = true
  placed: number = 0
}

/**
 * What a project's widget is, from its latest version (the one a card draws, LiveFormService) and how many cards
 * show the project.
 */
export function widgetStatus(source: string, vbc2: string, placed: number): WidgetStatus {
  let status = new WidgetStatus()
  status.placed = placed
  let has = source.length > 0 && hasWidgetFunction(source)
  // A card over a version that does not compile shows "Open project": as good as no widget.
  if (placed > 0 && (!has || vbc2.length === 0)) { status.kind = WIDGET_BROKEN; return status }
  if (source.length === 0 || vbc2.length === 0) { status.kind = WIDGET_NEEDS_RUN; return status }
  status.reason = appUsesWidgetError(source)
  status.canRefine = status.reason.length === 0
  if (!has) { status.kind = status.canRefine ? WIDGET_NONE : WIDGET_UNAVAILABLE; return status }
  // A widget saved before the card refused ambient time may still read std/time: it cannot draw until it is made again.
  if (widgetReadsClock(vbc2)) {
    status.kind = WIDGET_NEEDS_UPDATE
    status.reason = 'This widget reads the clock, which a home-screen card cannot do.'
    return status
  }
  status.kind = placed > 0 ? WIDGET_PLACED : WIDGET_READY
  return status
}
