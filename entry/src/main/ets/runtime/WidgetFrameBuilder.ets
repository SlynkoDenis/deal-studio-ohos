import { VirtualMachine, deserializeVbc2, decodeRuntimeValue, RuntimeValue,
  VeraNumberValue, RuntimeTrap, BytecodeModule } from '../vera/VeraInterpreter'
import { UiHostEnvironment, VeraUiNode, decodeVeraUi, formatVeraNumber } from '../vera/VeraUi'
import { CATALOG } from '../vera/VeraUiCatalog'
import { resolveTheme, pathFill, toneInk, toneEdge, toneFill, buttonFill, buttonInk, textWeight, textInk } from '../vera/VeraTheme'
import { iconPath } from '../vera/VeraIcons'
import { MOTION_PRESETS } from '../vera/VeraMotion'
import { veraStateStamp, stateDigest } from '../vera/VeraStateStamp'
import { decodeGfx, encodeGfxOps, GfxOp } from '../vera/VeraGfx'
import { driftSlices } from '../vera/GfxPaint'
import { CardNode, LiveFrame, CardSize, cardSize, CARD_MAX_MOTIONS, CARD_MAX_PICTURES, CARD_MAX_SHAPES,
  CARD_MAX_TIMERS, pictureCovers, splitCover, OPEN_STRIP, CARD_PADDING, WidgetActionDescriptor, cardFrameBytes, CARD_DELIVERY_RESERVE_BYTES } from '../widget/CardModel'
import { cardTextSize, cardTextFamily, cardLetterSpacing, cardGap, CARD_PANEL_PAD, cardPanelFill } from '../vera/CardStyle'

export type WidgetStateDigest = (payload: string) => string

export interface WidgetFrameProgram {
  appId: string
  projectId: string
  versionId: string
  title: string
  icon: string
  vbc2: string
}

export interface WidgetStatePreparationMetadata {
  vmGeneration: number
  revision: number
  stamp: string
  stateDigest?: string
}

export interface WidgetFrameMetadata extends WidgetStatePreparationMetadata {
  stateDigest: string
}

export interface PreparedWidgetFrame {
  readonly encodedState: string
  readonly stateDigest: string
}

interface PreparedWidgetFrameData {
  encodedState: string
  raw: Object
  program: WidgetFrameProgram
  module: BytecodeModule
  hasSize: boolean
  tokenDigest: string
  metadata: WidgetFrameMetadata
}

const preparedWidgetFrames: WeakMap<PreparedWidgetFrame, PreparedWidgetFrameData> = new WeakMap<PreparedWidgetFrame, PreparedWidgetFrameData>()

class PreparedWidgetFrameHandle implements PreparedWidgetFrame {
  get encodedState(): string { return preparedWidgetFrames.get(this)!.encodedState }
  get stateDigest(): string { return preparedWidgetFrames.get(this)!.metadata.stateDigest }
}

export interface WidgetFrameBudget {
  readonly deadlineMs: number
}

interface WidgetFrameBudgetData {
  deadlineMs: number
  clock: () => number
}

const widgetFrameBudgets: WeakMap<WidgetFrameBudget, WidgetFrameBudgetData> = new WeakMap<WidgetFrameBudget, WidgetFrameBudgetData>()

class WidgetFrameBudgetHandle implements WidgetFrameBudget {
  get deadlineMs(): number { return widgetFrameBudgets.get(this)!.deadlineMs }
}

export interface WidgetFrameBudgetOptions {
  deadlineMs: number
  now?: () => number
}

export interface WidgetFrameLimits {
  maxSteps?: number
  deadlineMs?: number
  now?: () => number
  budget?: WidgetFrameBudget
}

export type WidgetFrameResult = 'CARD_LIMIT' | 'OVERRUN' | 'INVALID_STATE' | 'RENDER_ERROR'

export class WidgetFrameError extends Error {
  readonly result: WidgetFrameResult

  constructor(result: WidgetFrameResult, message: string = result) {
    super(message)
    this.name = 'WidgetFrameError'
    this.result = result
  }
}

export const AMBIENT_TIME_ERROR: string = 'widget cannot read ambient time'

class WidgetFrameHost extends UiHostEnvironment {
  invoke(module: string, name: string, args: RuntimeValue[], awaited: boolean): RuntimeValue {
    if (module === 'std/time') { throw new WidgetFrameError('RENDER_ERROR', AMBIENT_TIME_ERROR) }
    return super.invoke(module, name, args, awaited)
  }
}

export interface WidgetFrameAdapter {
  hasWidget: boolean
  hasSize: boolean
  state: RuntimeValue
  execute: (entry: string, args: RuntimeValue[]) => RuntimeValue
  encodedState: () => string
}

export interface WidgetFrameProjectionOptions {
  maxNodes?: number
  strict?: boolean
  checkBudget?: () => void
  checkSize?: (frame: LiveFrame) => void
  stateStamp?: string
  tokenDigest?: string
  digestOf?: WidgetStateDigest
}

export const LIVE_MAX_DEPTH: number = 4
export const LIVE_MAX_TEXT: number = 256
// A shape's path data (a drum with its jingles is about 300); the whole frame is still held to LIVE_MAX_JSON.
export const LIVE_MAX_COMMANDS: number = 600
/** The Motion presets a card plays: every one, as stages (VeraMotion.motionStages). */
export const CARD_MOTIONS: string[] = MOTION_PRESETS
export const LIVE_MAX_MOTIONS: number = CARD_MAX_MOTIONS
/** Pictures on a card (ui.Surface or ui.Sparkline, drawn once for the frame), of a few dozen shapes each; the frame's own size budget counts the rest. */
export const LIVE_MAX_SURFACES: number = CARD_MAX_PICTURES
/** Moving parts (gfx.moving) in one card picture: each is a layer of its own, and a card has five pictures in all. */
export const LIVE_MAX_PARTS: number = 3
/** Drifts (gfx.drift) on a card: each is a Swiper of up to eight slices of its own (CardView). */
export const LIVE_MAX_DRIFTS: number = 2
export const LIVE_MAX_SHAPES: number = CARD_MAX_SHAPES
/**
 * What one card picture paints, every copy of a gfx.repeat counted: its 60 shapes are what the frame carries, and a repeat is carried once, so
 * this keeps what the render service paints for a redraw within reach (a 12 x 12 sheet of bubble wrap of two shapes a bubble is 289).
 */
export const LIVE_MAX_DRAWN: number = 400
/** Timers a card runs (ui.Timer, the platform's own TextTimer). */
export const LIVE_MAX_TIMERS: number = CARD_MAX_TIMERS
export const LIVE_ROW_GAP: number = 6
export const PICTURE_SIDE_MIN: number = 40
export const LIVE_MAX_STEPS: number = 100000
export const LIVE_MAX_JSON: number = 8000

/** The gap a column or row puts between its children (the card's own, 6 or 8, unless the node set one). */
function gapOf(node: CardNode, fallback: number): number { return node.gap !== undefined ? node.gap : fallback }
function padOf(node: CardNode): number { return node.pad !== undefined ? node.pad : 0 }

/** The inner width of a 2x2 card, in vp: what a text wraps in when nothing says the card is wider. */
const LIVE_INNER_WIDTH: number = cardSize(2).width
const LIVE_ROW_SPACE: number = 8

/**
 * About how tall a node draws, in vp, in `width` vp of room: a text of a few words is a line, a longer one wraps (at most two lines, as the card
 * draws it; about 0.55 em a character), a row shares its width among its children. What is left of the card for a picture is what these leave.
 */
function nodeHeight(node: CardNode, pictureSide: number, width: number = LIVE_INNER_WIDTH): number {
  // A cover picture is the card's background (CardModel.splitCover): it takes no room from the rest.
  if (coverPicture(node)) { return 0 }
  if (node.kind === 'motion' && node.children.length === 1 && coverPicture(node.children[0])) { return 0 }
  if (node.kind === 'surface' || node.kind === 'drift') { return Math.min(pictureSide * 1.1, pictureSide * node.h / node.w) }
  if (node.kind === 'path' || node.kind === 'icon') { return node.size }
  if (node.kind === 'iconbutton') { return node.size }
  if (node.kind === 'badge') { return 22 }
  if (node.kind === 'toggle' || node.kind === 'checkbox') { return 24 }
  if (node.kind === 'progress') { return 30 }
  if (node.kind === 'ring') { return node.size + (node.text.length > 0 ? 16 : 0) }
  if (node.kind === 'button') { return 40 }
  if (node.kind === 'divider') { return 1 }
  if (node.kind === 'spacer') { return 4 }
  if (node.kind === 'row') {
    let tallest = 0
    let share = (width - 2 * padOf(node) - LIVE_ROW_SPACE * Math.max(0, node.children.length - 1)) / Math.max(1, node.children.length)
    for (let child of node.children) { tallest = Math.max(tallest, nodeHeight(child, pictureSide, share)) }
    return tallest + 2 * padOf(node)
  }
  if (node.kind === 'layers') {
    let tallest = 0
    for (let child of node.children) { tallest = Math.max(tallest, nodeHeight(child, pictureSide, width)) }
    return tallest
  }
  if (node.kind === 'column' || node.kind === 'motion') {
    return stackHeight(node.children, pictureSide, gapOf(node, LIVE_ROW_GAP), width - 2 * padOf(node)) + 2 * padOf(node)
  }
  // A figure is one line (it shrinks to fit); a text wraps to at most two.
  let lines = node.kind === 'numbertext' ? 1 : Math.max(1, Math.min(2, Math.ceil(node.text.length * 0.55 * node.size / Math.max(20, width))))
  return lines * node.size * 1.25
}

function stackHeight(nodes: CardNode[], pictureSide: number, gap: number = LIVE_ROW_GAP, width: number = LIVE_INNER_WIDTH): number {
  let total = 0
  for (let node of nodes) { total += nodeHeight(node, pictureSide, width) }
  return total + Math.max(0, nodes.length - 1) * gap
}

/**
 * '' when the widget's cover pictures (ui.Surface style "cover") can be drawn as the card's background: at most one, and only where
 * CardModel.splitCover takes it out of the tree -- in the widget's columns, or alone in a ui.Motion there -- not in a row, a ui.Layers or a
 * ui.Motion with more in it, where it would have to share the card. Else why not, said for the model.
 */
export function coverError(nodes: CardNode[]): string {
  let covers = 0
  let misplaced = false
  let walk = (list: CardNode[], placed: boolean): void => {
    for (let node of list) {
      if (coverPicture(node)) {
        covers++
        if (!placed) { misplaced = true }
        // The layers of one cover picture split at its moving parts are that one picture.
        if (node.kind === 'layers') { continue }
      }
      // A ui.Motion goes with the cover only when the cover is all it holds (CardModel.coverHolder): one around a column that holds the
      // cover is not taken out, and the cover would be drawn in the column instead of under the card.
      walk(node.children, placed && (node.kind === 'column' ||
        (node.kind === 'motion' && node.children.length === 1 && coverPicture(node.children[0]))))
    }
  }
  walk(nodes, true)
  if (covers > 1) { return 'a widget has at most one ui.Surface of style "cover": it is the whole card\'s background' }
  if (misplaced) {
    return 'a ui.Surface of style "cover" is the whole card\'s background: put it in the widget\'s column (or alone in a ui.Motion), not in a row or a ui.Layers'
  }
  return ''
}

/**
 * Why a widget nests too deep, said so the model can fix it: a bare "exceeds depth 4" came back three times in nine failed answers
 * of a run of toy widgets, and the next answer nested as deep. The levels are counted from the widget's root below its ui.AppTheme.
 */
function depthMessage(kind: string): string {
  return 'widget exceeds depth ' + LIVE_MAX_DEPTH.toString() + ' (' + kind + ' nested more than ' + LIVE_MAX_DEPTH.toString() +
    ' levels below the widget\'s root, its ui.AppTheme not counted): the root column is level 1, a row or column in it level 2, ' +
    'what is in that row level 3. Flatten it: put texts, figures and buttons straight in the root column or in one row, drop columns ' +
    'that only wrap one thing, and do not put a ui.Motion around a row'
}

/** About how tall the widget draws on the card, in vp (its picture, if it has one, at the side it was given). */
export function widgetHeight(frame: LiveFrame): number {
  let side = 0
  let pictures = allPictures(frame.nodes, [])
  if (pictures.length > 0) { side = pictures[0].size }
  return stackHeight(frame.nodes, side, LIVE_ROW_GAP, cardSize(frame.dimension).width) + openStripRoom(frame.nodes)
}

/**
 * Over a cover picture, the share of the card's height, from its bottom, that the rest of the widget and the strip that opens the app
 * take (LiveCard lays them out at the bottom): the veil under them (CardModel.coverScrim). 0 without a cover picture or with nothing over it.
 */
function veilShare(frame: LiveFrame): number {
  let split = splitCover(frame.nodes)
  if (split.cover === null || split.rest.length === 0) { return 0 }
  let card = cardSize(frame.dimension)
  let pictures = allPictures(split.rest, [])
  let rest = stackHeight(split.rest, pictures.length > 0 ? pictures[0].size : 0, LIVE_ROW_GAP, card.width)
  let share = (rest + LIVE_ROW_GAP + OPEN_STRIP) / (card.height + 2 * CARD_PADDING)
  return Math.round(100 * Math.min(1, share)) / 100
}

/** Over a cover picture the strip that opens the app takes the card's bottom padding and a little more (CardModel.OPEN_STRIP). */
function openStripRoom(nodes: CardNode[]): number {
  return splitCover(nodes).cover !== null ? OPEN_STRIP - CARD_PADDING : 0
}

/** A cover picture, or the layers it was split into at its moving parts: the card's background. */
function coverPicture(node: CardNode): boolean {
  return (node.kind === 'surface' || (node.kind === 'layers' && node.parts === true)) && pictureCovers(node.style)
}

/** The pictures that share the card's room with the rest: a cover picture lies under it all instead. */
function allPictures(nodes: CardNode[], out: CardNode[]): CardNode[] {
  for (let node of nodes) {
    if ((node.kind === 'surface' && !pictureCovers(node.style)) || (node.kind === 'drift' && node.cover !== true)) { out.push(node) }
    allPictures(node.children, out)
  }
  return out
}

/**
 * How many pictures a node puts side by side: a row adds its children's, a Layers (one over another) or a column, Motion, Stat or
 * Sparkline (one under another) takes the most of any child.
 */
function picturesAcross(node: CardNode): number {
  if (node.kind === 'surface') { return pictureCovers(node.style) ? 0 : 1 }
  if (node.kind === 'drift') { return node.cover === true ? 0 : 1 }
  let most = 0
  let sum = 0
  for (let child of node.children) {
    let across = picturesAcross(child)
    most = Math.max(most, across)
    sum += across
  }
  return node.kind === 'row' ? sum : most
}

/** The widest a picture may be so the pictures of a row, at any depth under it, share the card's width: its inner width less the gaps. */
function widthLimit(nodes: CardNode[], size: CardSize): number {
  let limit = size.pictureMax
  for (let node of nodes) {
    if (node.kind === 'row') {
      let count = picturesAcross(node)
      if (count > 1) { limit = Math.min(limit, Math.floor((size.width - LIVE_ROW_SPACE * (count - 1)) / count)) }
    }
    limit = Math.min(limit, widthLimit(node.children, size))
  }
  return limit
}

/**
 * The side the pictures are drawn at, in vp: the largest, up to the size's pictureMax and what their rows' width allows, with which everything
 * else still fits the card's height. Below PICTURE_SIDE_MIN there is no room: the widget has too much else on it. 0 when it has no picture.
 */
export function pictureRoom(frame: LiveFrame): number {
  if (allPictures(frame.nodes, []).length === 0) { return 0 }
  let size = cardSize(frame.dimension)
  for (let side = widthLimit(frame.nodes, size); side > 0; side--) {
    if (stackHeight(frame.nodes, side, LIVE_ROW_GAP, size.width) + openStripRoom(frame.nodes) <= size.height) { return side }
  }
  return 1
}

/** The shapes of a ui.Sparkline on a card: 100 by 36 units, a line through the series (or a bar for each value), a second series in a quieter colour. */
function sparkOps(series: number[], series2: number[], maximum: number, bars: boolean): GfxOp[] {
  const width = 100
  const height = 36
  const pad = 3
  let top = maximum > 0 ? maximum : 0
  if (top <= 0) {
    for (let v of series) { top = Math.max(top, v) }
    for (let v of series2) { top = Math.max(top, v) }
  }
  if (!(top > 0)) { top = 1 }
  let ops: GfxOp[] = []
  let line = (values: number[], colour: string, widthPx: number): void => {
    if (values.length === 0) { return }
    let points: number[] = []
    for (let i = 0; i < values.length; i++) {
      points.push(values.length > 1 ? pad + i * (width - 2 * pad) / (values.length - 1) : width / 2)
      points.push(height - pad - Math.max(0, Math.min(1, values[i] / top)) * (height - 2 * pad))
    }
    let o = new GfxOp()
    o.kind = 'polyline'; o.points = points; o.lineWidth = widthPx; o.color = colour
    ops.push(o)
  }
  if (bars) {
    let slot = width / Math.max(1, series.length)
    for (let i = 0; i < series.length; i++) {
      let h = Math.max(1, Math.max(0, Math.min(1, series[i] / top)) * (height - 2 * pad))
      let o = new GfxOp()
      o.kind = 'rect'; o.x = i * slot + slot * 0.19; o.y = height - pad - h; o.w = slot * 0.62; o.h = h; o.color = 'accent'
      ops.push(o)
    }
    return ops
  }
  line(series2, 'muted', 2)
  line(series, 'accent', 2.6)
  if (series.length > 0) {
    let end = new GfxOp()
    end.kind = 'circle'
    end.x = series.length > 1 ? width - pad : width / 2
    end.y = height - pad - Math.max(0, Math.min(1, series[series.length - 1] / top)) * (height - 2 * pad)
    end.r = 3; end.color = 'accent'
    ops.push(end)
  }
  return ops
}

function cardLimit(message: string): never { throw new WidgetFrameError('CARD_LIMIT', message) }

function checkText(text: string): void {
  if (text.length > LIVE_MAX_TEXT) { cardLimit('widget text exceeds 256 characters') }
}

export function projectWidgetFrame(program: WidgetFrameProgram, dimension: number, adapter: WidgetFrameAdapter,
    options: WidgetFrameProjectionOptions = {}): LiveFrame {
  let check = (): void => { options.checkBudget?.() }
  check()
  let size = cardSize(dimension)
  let maxNodes = options.maxNodes === undefined ? size.maxNodes : options.maxNodes
  let frame = new LiveFrame()
  frame.projectId = program.projectId
  frame.title = program.title
  frame.icon = program.icon
  frame.versionId = program.versionId
  frame.dimension = size.dimension
  if (!adapter.hasWidget) { frame.status = 'Open app'; return frame }
  let roots = decodeVeraUi(adapter.execute('widget', adapter.hasSize ? [adapter.state, new VeraNumberValue(size.dimension)] : [adapter.state]))
  check()
  if (roots.length !== 1) { cardLimit('widget must return one root') }
  let root = roots[0]
  if (options.strict) {
    let validate = (node: VeraUiNode, isRoot: boolean): void => {
      check()
      let spec = CATALOG.find((entry): boolean => entry.nodeKind === node.kind)
      if (spec === undefined || !spec.card) { cardLimit('Not card-safe: ' + node.kind) }
      if (node.kind === 'apptheme' && !isRoot) { cardLimit('AppTheme must be the widget root') }
      if ((node.kind === 'numbertext' || node.kind === 'numberstat') && node.minimumDigits > LIVE_MAX_TEXT) {
        cardLimit('widget text exceeds 256 characters')
      }
      for (let child of node.children) { validate(child, false) }
    }
    validate(root, true)
    checkText(frame.title)
    checkText(frame.icon)
  }
  let theme = resolveTheme(root.kind === 'apptheme' ? root.style : 'clean',
    root.kind === 'apptheme' ? root.value : '', false)
  frame.background = theme.background
  frame.preset = root.kind === 'apptheme' ? root.style : 'clean'
  frame.primary = root.kind === 'apptheme' ? root.value : ''
  let count = 0
  let motions = 0
  let surfaces = 0
  let drifts = 0
  let timers = 0
  // The nodes a component is expanded into (a Stat, a Sparkline) are made, counted and depth-checked like the ones the program wrote.
  let make = (kind: string, key: string, depth: number, slot: number): CardNode => {
    check()
    count += 1
    if (count > maxNodes) { cardLimit('widget exceeds ' + maxNodes.toString() + ' nodes') }
    if (depth > LIVE_MAX_DEPTH) { cardLimit(depthMessage(kind)) }
    let made = new CardNode()
    made.kind = kind
    made.key = key
    made.slot = slot
    return made
  }
  let iconOf = (name: string): string => {
    let commands = iconPath(name)
    if (commands.length === 0) { cardLimit('unknown icon "' + name + '"') }
    return commands
  }
  let statOf = (item: CardNode, node: VeraUiNode, depth: number, key: string, slot: number, figure: string): void => {
    item.kind = 'column'
    item.gap = 2
    let kids: CardNode[] = []
    // With an icon the caption sits beside it in a row (one level deeper); without, it is a text of the column's own. A Stat
    // in a row of the widget's column has no level left for that row: there it is drawn without its icon rather than refused,
    // since the model cannot see the levels a Stat takes (a fish tank's two NumberStats in a row failed every answer on it).
    if (node.icon.length > 0 && depth + 2 <= LIVE_MAX_DEPTH) {
      let head = make('row', key + '.h', depth + 1, slot)
      head.gap = 4
      head.align = 'joined'
      let glyph = make('icon', key + '.hi', depth + 2, slot)
      glyph.commands = iconOf(node.icon)
      glyph.size = 12
      glyph.color = toneInk(theme, node.style, theme.inkMuted)
      head.children.push(glyph)
      if (node.label.length > 0) {
        let label = make('text', key + '.hl', depth + 2, slot)
        label.text = node.label
        label.size = cardTextSize('caption')
        label.color = theme.inkMuted
        head.children.push(label)
      }
      kids.push(head)
    } else if (node.label.length > 0) {
      let label = make('text', key + '.hl', depth + 1, slot)
      label.text = node.label
      label.size = cardTextSize('caption')
      label.color = theme.inkMuted
      kids.push(label)
    }
    let big = make('numbertext', key + '.f', depth + 1, slot)
    big.text = figure
    // A Stat's figure is smaller than a lone metric (24, not 30): two of them side by side have to leave room between them.
    big.size = 24
    big.color = toneInk(theme, node.style, theme.ink)
    let weight = textWeight(theme, 'metric')
    if (weight !== 400) { big.weight = weight }
    let family = cardTextFamily(theme, 'metric')
    if (family.length > 0) { big.family = family }
    kids.push(big)
    if (node.value.length > 0) {
      let line = make('text', key + '.s', depth + 1, slot)
      line.text = node.value
      line.size = cardTextSize('caption')
      line.color = theme.inkSoft
      kids.push(line)
    }
    item.children = kids
  }
  // A touch on any part of a scene plays all its movements: the slots of its Motions, on it and on everything in it (CardView).
  let linkScene = (item: CardNode): void => {
    let slots: number[] = []
    let gather = (nodes: CardNode[]): void => {
      for (let child of nodes) {
        if (child.kind === 'motion' && child.slot >= 0) { slots.push(child.slot) }
        gather(child.children)
      }
    }
    gather(item.children)
    let link = (nodes: CardNode[]): void => {
      for (let child of nodes) {
        child.links = slots
        link(child.children)
      }
    }
    if (slots.length > 0) { item.links = slots; link(item.children) }
  }
  /**
   * A picture with moving parts (gfx.moving) as a scene: the card cannot move a part of one canvas, so the picture is split where its
   * parts are into layers of the same box, one over another -- what is still under them, each part in a Motion of its own that turns
   * about the part's pivot, and what is still over them -- and the card plays each layer by itself. The layers are pictures, counted
   * against the card's five; the picture's pointer goes on the bottom one, and a touch anywhere plays every part.
   */
  let splitParts = (item: CardNode, ops: GfxOp[], depth: number, key: string): void => {
    let parts = ops.filter((o: GfxOp): boolean => o.kind === 'moving')
    let strips = ops.filter((o: GfxOp): boolean => o.kind === 'drift')
    if (drifts + strips.length > LIVE_MAX_DRIFTS) {
      cardLimit('a widget has at most ' + LIVE_MAX_DRIFTS.toString() + ' gfx.drift')
    }
    if (parts.length > LIVE_MAX_PARTS) {
      cardLimit('a card picture has at most ' + LIVE_MAX_PARTS.toString() + ' gfx.moving parts; this one has ' + parts.length.toString())
    }
    if (parts.length > 0 && item.slot >= 0) {
      cardLimit('a picture with gfx.moving parts moves them itself: do not put it in a ui.Motion (its parts would move twice)')
    }
    // Its layers are a level below the picture, and a part's picture one more below its Motion; a drift's strip is a layer itself.
    if (depth + (parts.length > 0 ? 2 : 1) > LIVE_MAX_DEPTH) {
      if (parts.length === 0) {
        cardLimit('a picture with gfx.drift is drawn as layers, a level deeper than the picture: put it in the widget\'s column ' +
          'or in a row in it, not deeper')
      }
      cardLimit('a picture with gfx.moving parts is drawn as layers, two levels deeper than the picture: put it directly in the ' +
        'widget\'s column, not in a row or column inside it')
    }
    let cover = pictureCovers(item.style)
    let w = item.w
    let h = item.h
    let pointer = item.pointer
    surfaces -= 1
    item.kind = 'layers'
    item.parts = true
    item.ops = ''
    item.pointer = ''
    item.pic = -1
    let layers: CardNode[] = []
    let picture = (shapes: GfxOp[], layerKey: string, layerDepth: number, slot: number): CardNode => {
      surfaces += 1
      if (surfaces > LIVE_MAX_SURFACES) {
        cardLimit('a widget has at most ' + LIVE_MAX_SURFACES.toString() + ' pictures, and a picture with moving parts is one for what is ' +
          'still under them, one for each part and one for what is over them: use fewer parts or pictures')
      }
      let layer = make('surface', layerKey, layerDepth, slot)
      layer.ops = encodeGfxOps(shapes)
      layer.w = w
      layer.h = h
      layer.pic = surfaces - 1
      layer.style = layers.length === 0 ? (cover ? 'cover' : 'default') : (cover ? 'cover clear' : 'clear')
      if (layers.length === 0) { layer.pointer = pointer }
      return layer
    }
    let still: GfxOp[] = []
    let flush = (): void => {
      if (still.length === 0) { return }
      layers.push(picture(still, key + '.l' + layers.length.toString(), depth + 1, -1))
      still = []
    }
    // A picture that starts with a drift or a moving part still has a still bottom layer, its background, to take its touches: else
    // the part would carry the picture's background and turn it with itself.
    if (ops.length > 0 && (ops[0].kind === 'drift' || ops[0].kind === 'moving')) { layers.push(picture([], key + '.l0', depth + 1, -1)) }
    for (let o of ops) {
      check()
      if (o.kind === 'drift') {
        flush()
        drifts += 1
        let strip = make('drift', key + '.d' + layers.length.toString(), depth + 1, -1)
        strip.style = o.fx
        strip.value = driftSlices(o.text)
        strip.ops = encodeGfxOps([o])
        strip.w = w
        strip.h = h
        strip.pic = drifts - 1
        if (cover) { strip.cover = true }
        layers.push(strip)
        continue
      }
      if (o.kind !== 'moving') { still.push(o); continue }
      flush()
      if (CARD_MOTIONS.indexOf(o.fx) < 0) { cardLimit('gfx.moving style "' + o.fx + '" does not play on a card: use ' + CARD_MOTIONS.join(', ')) }
      if (!Number.isFinite(o.sweep)) { cardLimit('gfx.moving trigger must be a number (this one is not: a square root of a negative number?)') }
      motions += 1
      if (motions > LIVE_MAX_MOTIONS) { cardLimit('a widget has at most ' + LIVE_MAX_MOTIONS.toString() + ' movements (ui.Motion and gfx.moving)') }
      let motion = make('motion', key + '.m' + layers.length.toString(), depth + 1, motions - 1)
      motion.style = o.fx
      motion.trigger = o.sweep
      motion.px = Math.round(1000 * o.x / w) / 1000
      motion.py = Math.round(1000 * o.y / h) / 1000
      motion.children = [picture(o.children, key + '.p' + layers.length.toString(), depth + 2, motions - 1)]
      layers.push(motion)
    }
    flush()
    item.children = layers
    linkScene(item)
  }
  // What a ui.Surface's draw function returns for the state, run once per frame for each picture: drawsParts looks at it before
  // project draws it. A failed run is not kept, so project runs it again and says why.
  let drawings = new Map<VeraUiNode, GfxOp[]>()
  let drawingOf = (node: VeraUiNode): GfxOp[] => {
    check()
    let known = drawings.get(node)
    if (known !== undefined) { return known }
    let ops = decodeGfx(adapter.execute(node.label, [adapter.state]))
    check()
    if (options.strict) {
      let validate = (list: GfxOp[]): void => {
        for (let op of list) {
          check()
          if (op.kind === 'text') { checkText(op.text) }
          validate(op.children)
        }
      }
      validate(ops)
    }
    drawings.set(node, ops)
    return ops
  }
  // Whether a ui.Surface's drawing has moving parts: then a ui.Motion around it is dropped (project), since the parts move by themselves
  // and the two levels it takes are the ones the parts' layers need. A drift alone keeps its Motion: it slides, the Motion moves it all.
  let drawsParts = (node: VeraUiNode): boolean => {
    if (node.kind !== 'surface' || node.label.length === 0) { return false }
    try {
      return drawingOf(node).some((o: GfxOp): boolean => o.kind === 'moving')
    } catch (e) {
      if (options.strict) { throw e as Error }
      return false
    }
  }
  let project = (node: VeraUiNode, depth: number, key: string, motionSlot: number): CardNode => {
    check()
    if (node.kind === 'motion' && node.children.length === 1 && drawsParts(node.children[0])) {
      return project(node.children[0], depth, key, motionSlot)
    }
    count += 1
    if (count > maxNodes) { cardLimit('widget exceeds ' + maxNodes.toString() + ' nodes') }
    if (depth > LIVE_MAX_DEPTH) { cardLimit(depthMessage(node.kind)) }
    let spec = CATALOG.find((entry): boolean => entry.nodeKind === node.kind)
    if (spec === undefined || !spec.card) { cardLimit('Not card-safe: ' + node.kind) }
    if (node.kind === 'apptheme' && key !== '0') { cardLimit('AppTheme must be the widget root') }
    let item = new CardNode()
    item.key = key
    item.kind = node.kind
    item.text = node.kind === 'numbertext' ? node.prefix + formatVeraNumber(node.numberValue, node.decimals, node.minimumDigits) + node.suffix : node.text
    if (item.text.length > LIVE_MAX_TEXT) { cardLimit('widget text exceeds 256 characters') }
    if (node.kind === 'path') {
      if (node.commands.length > LIVE_MAX_COMMANDS) { cardLimit('widget shape exceeds ' + LIVE_MAX_COMMANDS.toString() + ' characters') }
      item.commands = node.commands
    }
    if (node.kind === 'motion') {
      motions += 1
      if (motions > LIVE_MAX_MOTIONS) { cardLimit('a widget has at most ' + LIVE_MAX_MOTIONS.toString() + ' ui.Motion') }
      if (CARD_MOTIONS.indexOf(node.style) < 0) {
        cardLimit('ui.Motion style "' + node.style + '" does not play on a card: use ' + CARD_MOTIONS.join(', '))
      }
      if (!Number.isFinite(node.numberValue)) { cardLimit('ui.Motion trigger must be a number') }
      item.style = node.style
      item.trigger = node.numberValue
    }
    item.slot = node.kind === 'motion' ? motions - 1 : motionSlot
    if (node.kind === 'surface') {
      surfaces += 1
      if (surfaces > LIVE_MAX_SURFACES) { cardLimit('a widget has at most ' + LIVE_MAX_SURFACES.toString() + ' ui.Surface') }
      if (node.action.length > 0) {
        cardLimit('a card has no frames: leave the frame handler of ui.Surface empty (""), the picture is drawn once for each state')
      }
      if (node.label.length === 0) { cardLimit('ui.Surface needs the name of its draw function') }
      if (!(node.minimum > 0) || !(node.maximum > 0) ||
          !Number.isFinite(node.minimum) || !Number.isFinite(node.maximum)) {
        cardLimit('ui.Surface width and height must be finite and above 0')
      }
      let ops = drawingOf(node)
      let shapes = 0
      let drawn = 0
      for (let o of ops) { shapes += o.count; drawn += o.drawn }
      if (shapes > LIVE_MAX_SHAPES) {
        cardLimit('a card picture has at most ' + LIVE_MAX_SHAPES.toString() + ' shapes; this one has ' + shapes.toString() +
          '. Many of the same (bubbles, bricks, stars, dots in a grid) is one gfx.repeat(columns, rows, dx, dy, [the shapes of one]), ' +
          'which counts its shapes once; draw only what differs from copy to copy (a popped bubble) over it, or show fewer')
      }
      if (drawn > LIVE_MAX_DRAWN) {
        cardLimit('a card picture paints at most ' + LIVE_MAX_DRAWN.toString() + ' shapes, every copy of a gfx.repeat counted; this one ' +
          'paints ' + drawn.toString() + ': use fewer copies or fewer shapes in each')
      }
      let nested = (list: GfxOp[], top: boolean): boolean =>
        list.some((o: GfxOp): boolean => (!top && (o.kind === 'moving' || o.kind === 'drift')) || nested(o.children, false))
      if (nested(ops, true)) {
        cardLimit('gfx.moving and gfx.drift must be among the shapes the draw function returns, not inside a gfx.group, an effect or each other')
      }
      item.ops = encodeGfxOps(ops)
      item.w = node.minimum
      item.h = node.maximum
      item.pointer = node.value
      item.pic = surfaces - 1
      item.style = node.style
      if (ops.some((o: GfxOp): boolean => o.kind === 'moving' || o.kind === 'drift')) { splitParts(item, ops, depth, key) }
    }
    item.action = node.action
    item.value = node.eventValue
    item.enabled = node.enabled
    item.color = node.kind === 'path' ? pathFill(theme, node.style) : theme.inkStrong
    item.fill = theme.surface
    if (node.kind === 'path') { item.size = 64 }
    if (node.kind === 'timer') {
      timers += 1
      if (timers > LIVE_MAX_TIMERS) { cardLimit('a widget has at most ' + LIVE_MAX_TIMERS.toString() + ' ui.Timer') }
      if (!Number.isFinite(node.numberValue)) { cardLimit('ui.Timer millis must be a number') }
      item.val = node.numberValue
      item.max = node.checked ? 1 : 0
      item.pic = timers - 1
    }
    if (node.kind === 'text' || node.kind === 'numbertext' || node.kind === 'timer') {
      // The theme's roles, with the card's sizes (CardStyle): the app's text styles reach the card instead of being flattened to three sizes.
      item.size = cardTextSize(node.style)
      item.color = textInk(theme, node.style)
      let weight = textWeight(theme, node.style)
      if (weight !== 400) { item.weight = weight }
      let family = cardTextFamily(theme, node.style)
      if (family.length > 0) { item.family = family }
      let spacing = cardLetterSpacing(theme, node.style)
      if (spacing !== 0) { item.spacing = spacing }
    }
    if (node.kind === 'button') {
      item.fill = buttonFill(theme, node.style)
      item.color = buttonInk(theme, node.style)
      if (theme.radiusControl !== 10) { item.radius = theme.radiusControl }
    }
    if (node.kind === 'divider') { item.color = theme.line }
    if (node.kind === 'column' || node.kind === 'row') {
      let gap = cardGap(node.kind, node.style)
      if (gap !== (node.kind === 'row' ? 8 : 6)) { item.gap = gap }
      // A column is centred on a card unless it says 'end'; a row is spread evenly unless it says 'split', 'end' or 'joined'.
      if (node.style === 'end' || (node.kind === 'row' && (node.style === 'split' || node.style === 'joined'))) { item.align = node.style }
      let panel = cardPanelFill(theme, node.style)
      if (panel.length > 0) {
        item.panel = panel
        item.pad = CARD_PANEL_PAD
        item.radius = theme.radiusControl
      }
    }
    if (node.kind === 'progressring') { item.kind = 'ring' }
    if (node.kind === 'metricgroup') { item.kind = node.columns > 1 ? 'row' : 'column' }
    if (node.kind === 'icon') {
      item.commands = iconOf(node.icon)
      item.size = cardTextSize('heading')
      item.color = toneInk(theme, node.style, theme.inkStrong)
    }
    if (node.kind === 'iconbutton') {
      item.commands = iconOf(node.icon)
      item.size = 36
      item.fill = node.style === 'quiet' ? '#00000000' : node.style === 'secondary' ? theme.secondaryFill : buttonFill(theme, node.style)
      item.color = node.style === 'quiet' || node.style === 'secondary' ? theme.secondaryInk : theme.onPrimary
    }
    if (node.kind === 'badge') {
      item.commands = node.icon.length > 0 ? iconOf(node.icon) : ''
      item.color = toneInk(theme, node.style, theme.inkSoft)
      item.fill = toneFill(theme, node.style, theme.surface)
      item.radius = theme.radiusSmall
    }
    if (node.kind === 'toggle' || node.kind === 'checkbox') {
      // A switch: its label, on or off (val 1 or 0), the colour it is on in and the colour it is off in, and the check mark's path for a box.
      item.text = node.label
      item.val = node.checked ? 1 : 0
      item.color = theme.primary
      item.fill = theme.lineStrong
      item.ink = theme.ink
      if (node.kind === 'checkbox') { item.commands = iconOf('check') }
    }
    if (node.kind === 'progress' || node.kind === 'progressring') {
      item.text = node.label
      item.val = node.eventValue
      item.max = node.maximum > 0 ? node.maximum : 100
      item.color = toneEdge(theme, node.style, theme.primary)
      item.fill = theme.lineSoft
      item.ink = theme.inkStrong
      if (node.kind === 'progressring') {
        item.sub = node.text.length > 0 ? node.text : Math.round(100 * node.eventValue / item.max).toString() + '%'
        item.size = 52
      }
    }
    if (node.kind === 'stat') { statOf(item, node, depth, key, motionSlot, node.text) }
    if (node.kind === 'numberstat') {
      statOf(item, node, depth, key, motionSlot, node.prefix + formatVeraNumber(node.numberValue, node.decimals, node.minimumDigits) + node.suffix)
    }
    if (node.kind === 'sparkline') {
      item.kind = 'column'
      item.gap = 2
      let kids: CardNode[] = []
      if (node.label.length > 0) {
        let label = make('text', key + '.l', depth + 1, motionSlot)
        label.text = node.label
        label.size = cardTextSize('caption')
        label.color = theme.inkSoft
        kids.push(label)
      }
      surfaces += 1
      if (surfaces > LIVE_MAX_SURFACES) { cardLimit('a widget has at most ' + LIVE_MAX_SURFACES.toString() + ' pictures (ui.Surface or ui.Sparkline)') }
      if (node.series.length > 30 && node.bars) { cardLimit('a card sparkline with bars has at most 30 values') }
      let chart = make('surface', key + '.c', depth + 1, motionSlot)
      chart.ops = encodeGfxOps(sparkOps(node.series, node.series2, node.maximum, node.bars))
      chart.w = 100
      chart.h = 36
      chart.pic = surfaces - 1
      kids.push(chart)
      item.children = kids
    }
    if (node.kind !== 'stat' && node.kind !== 'numberstat' && node.kind !== 'sparkline' && !(item.parts === true)) {
      item.children = node.children.map((child: VeraUiNode, index: number): CardNode => project(child, depth + 1, key + '.' + index.toString(), item.slot))
    }
    // A touch on any part of the scene plays all its movements: the stick swings and the drum answers.
    if (node.kind === 'layers') { linkScene(item) }
    return item
  }
  // The theme wrapper consumes no layout level but is still validated and counted.
  let tree = project(root, root.kind === 'apptheme' ? 0 : 1, '0', -1)
  frame.nodes = root.kind === 'apptheme' ? tree.children : [tree]
  if (options.strict) {
    let validate = (nodes: CardNode[]): void => {
      for (let node of nodes) {
        check()
        checkText(node.text)
        if (node.sub !== undefined) { checkText(node.sub) }
        validate(node.children)
      }
    }
    validate(frame.nodes)
  }
  let coverProblem = coverError(frame.nodes)
  if (coverProblem.length > 0) { cardLimit(coverProblem) }
  let side = pictureRoom(frame)
  for (let picture of allPictures(frame.nodes, [])) { picture.size = Math.max(PICTURE_SIDE_MIN, Math.min(size.pictureMax, side)) }
  frame.veil = veilShare(frame)
  // Rejects taps from an older frame or state. A digest, not the state itself: the token is in the card's data, which has
  // a size budget, and in every key of its layout, so it must not grow with the app's data.
  let stamp = options.stateStamp === undefined ? veraStateStamp(program.vbc2) : options.stateStamp
  let tokenDigest = options.tokenDigest
  if (tokenDigest === undefined) {
    let digestOf = options.digestOf
    if (digestOf === undefined) { throw new WidgetFrameError('RENDER_ERROR', 'widget token digest required') }
    tokenDigest = digestOf(adapter.encodedState())
  }
  frame.token = program.versionId + ':' + stamp + ':' + tokenDigest
  frame.live = true
  check()
  options.checkSize?.(frame)
  check()
  return frame
}

function frameActions(nodes: CardNode[]): WidgetActionDescriptor[] {
  let actions: WidgetActionDescriptor[] = []
  let seen = new Set<string>()
  let add = (action: WidgetActionDescriptor): void => {
    let key = JSON.stringify(action)
    if (!seen.has(key)) { seen.add(key); actions.push(action) }
  }
  let pictured = (list: CardNode[]): boolean => list.some((node: CardNode): boolean =>
    node.kind === 'surface' || node.kind === 'path' || pictured(node.children))
  let walk = (list: CardNode[]): void => {
    for (let node of list) {
      if (node.enabled) {
        if ((node.kind === 'button' || node.kind === 'iconbutton' || node.kind === 'path') && node.action.length > 0) {
          if (!Number.isFinite(node.value)) { cardLimit('widget action value must be a number') }
          add({ kind: 'fixed', handler: node.action, value: node.value })
        }
        if ((node.kind === 'toggle' || node.kind === 'checkbox') && node.action.length > 0) {
          add({ kind: 'switch', handler: node.action })
        }
        if (node.kind === 'surface' && node.pointer.length > 0 &&
            Number.isFinite(node.w) && node.w > 0 && Number.isFinite(node.h) && node.h > 0) {
          add({ kind: 'surface', handler: node.pointer, width: node.w, height: node.h })
        }
        if ((node.kind === 'layers' && node.links !== undefined && node.links.length > 0) ||
            (node.kind === 'motion' && node.links === undefined && pictured(node.children))) {
          add({ kind: 'TOUCH_ACTION' })
        }
      }
      walk(node.children)
    }
  }
  walk(nodes)
  return actions
}

function validateSavedValue(raw: Object, check: () => void): void {
  check()
  if (!Array.isArray(raw)) { throw new WidgetFrameError('INVALID_STATE') }
  let parts = raw as Object[]
  let tag = parts[0]
  if (tag === 'z' && parts.length === 1) { return }
  if (parts.length === 2 && ((tag === 'n' && typeof parts[1] === 'number' && Number.isFinite(parts[1] as number)) ||
      (tag === 's' && typeof parts[1] === 'string') || (tag === 'b' && typeof parts[1] === 'boolean'))) { return }
  if (tag === 'a' && parts.length === 2 && Array.isArray(parts[1])) {
    for (let value of parts[1] as Object[]) { validateSavedValue(value, check) }
    return
  }
  if (tag === 'o' && parts.length === 3 && typeof parts[1] === 'string' && Array.isArray(parts[2])) {
    let names = new Set<string>()
    for (let entry of parts[2] as Object[]) {
      if (!Array.isArray(entry)) { throw new WidgetFrameError('INVALID_STATE') }
      let pair = entry as Object[]
      if (pair.length !== 2 || typeof pair[0] !== 'string' || names.has(pair[0] as string)) {
        throw new WidgetFrameError('INVALID_STATE')
      }
      names.add(pair[0] as string)
      validateSavedValue(pair[1], check)
    }
    return
  }
  throw new WidgetFrameError('INVALID_STATE')
}

export function placeholderFrame(dimension: number, versionId: string): LiveFrame {
  let frame = new LiveFrame()
  frame.dimension = cardSize(dimension).dimension
  frame.versionId = versionId
  frame.icon = ''
  frame.actions = []
  frame.live = false
  frame.status = 'Open app to initialize state'
  return frame
}

export function removedAppFrame(dimension: number): LiveFrame {
  let frame = placeholderFrame(dimension, '')
  frame.title = 'App removed'
  frame.status = 'Tap to choose an app'
  return frame
}

/**
 * A widget saved before the card refused ambient time can still read the clock in widget(); the card cannot draw
 * it, so say why and what to do instead of the generic "Open app to initialize state".
 */
export function clockWidgetFrame(dimension: number, versionId: string, projectId: string, title: string,
    icon: string): LiveFrame {
  let frame = placeholderFrame(dimension, versionId)
  frame.projectId = projectId
  frame.title = title
  frame.icon = icon
  frame.status = 'Widget needs an update: it reads the clock. Open VERA and make it again.'
  return frame
}

export function isClockWidgetError(error: Error): boolean {
  return error instanceof WidgetFrameError && error.message === AMBIENT_TIME_ERROR
}


function widgetFrameClock(limits: WidgetFrameLimits): () => number {
  let deadlineMs = limits.deadlineMs === undefined ? 100 : limits.deadlineMs
  let shared = limits.budget === undefined ? undefined : widgetFrameBudgets.get(limits.budget)
  if (limits.budget !== undefined && (shared === undefined || limits.now !== undefined)) {
    throw new WidgetFrameError('OVERRUN')
  }
  let now = shared === undefined ? (limits.now === undefined ? (): number => Date.now() : limits.now) : shared.clock
  if (!Number.isFinite(deadlineMs) || deadlineMs < 0 || typeof now !== 'function') {
    throw new WidgetFrameError('OVERRUN')
  }
  let started = -1
  let last = -1
  return (): number => {
    let current: number
    try { current = now() } catch (_error) { throw new WidgetFrameError('OVERRUN') }
    if (!Number.isFinite(current) || current < 0 || current < last) { throw new WidgetFrameError('OVERRUN') }
    if (started < 0) { started = current }
    last = current
    if (current - started >= deadlineMs) { throw new WidgetFrameError('OVERRUN') }
    return current
  }
}

export function createWidgetFrameBudget(options: WidgetFrameBudgetOptions): WidgetFrameBudget {
  let clock = widgetFrameClock({ deadlineMs: options.deadlineMs, now: options.now })
  clock()
  let budget: WidgetFrameBudget = new WidgetFrameBudgetHandle()
  widgetFrameBudgets.set(budget, { deadlineMs: options.deadlineMs, clock: clock })
  return budget
}

interface WidgetRenderDiagnostic {
  event: string
  result: string
  appId: string
  subtype?: number
  revision?: number
  durationMs: number
  stage: string
}

function renderDiagnostic(result: string, started: number, stage: string, program?: WidgetFrameProgram,
    metadata?: WidgetStatePreparationMetadata, dimension?: number): void {
  try {
    let appId = program?.appId
    let revision = metadata?.revision
    let diagnostic: WidgetRenderDiagnostic = { event: 'WIDGET_SNAPSHOT_RENDER', result: result,
      appId: typeof appId === 'string' && appId.length <= 512 && /^[^\/\\\u0000-\u001f]+\/[^\/\\\u0000-\u001f]+$/.test(appId) ? appId : '',
      subtype: dimension === 2 || dimension === 3 || dimension === 4 ? dimension : undefined,
      revision: revision !== undefined && Number.isSafeInteger(revision) && revision >= 0 ? revision : undefined,
      durationMs: Math.max(0, Date.now() - started), stage: stage }
    console.info(JSON.stringify(diagnostic))
  } catch (_error) {}
}

export function prepareWidgetFrame(program: WidgetFrameProgram, encodedState: string, metadata: WidgetStatePreparationMetadata,
    digestOf: WidgetStateDigest, limits: WidgetFrameLimits = {}): PreparedWidgetFrame {
  let started = Date.now()
  try {
    let clock = widgetFrameClock(limits)
    let check = (): void => { clock() }
    check()
    let source: WidgetFrameProgram = { appId: program.appId, projectId: program.projectId, versionId: program.versionId,
      title: program.title, icon: program.icon, vbc2: program.vbc2 }
    let snapshot: WidgetStatePreparationMetadata = { vmGeneration: metadata.vmGeneration, revision: metadata.revision,
      stamp: metadata.stamp, stateDigest: metadata.stateDigest }
    for (let part of [source.projectId, source.versionId]) {
      if (typeof part !== 'string' || part.length === 0 || part === '.' || part === '..' || /[\/\\\u0000-\u001f]/.test(part)) {
        throw new WidgetFrameError('INVALID_STATE')
      }
    }
    if (typeof encodedState !== 'string' || encodedState.length === 0 ||
        typeof source.vbc2 !== 'string' || source.appId !== source.projectId + '/' + source.versionId ||
        !Number.isSafeInteger(snapshot.vmGeneration) || snapshot.vmGeneration < 0 ||
        !Number.isSafeInteger(snapshot.revision) || snapshot.revision < 0 ||
        typeof snapshot.stamp !== 'string' || snapshot.stamp.length === 0 ||
        (snapshot.stateDigest !== undefined && typeof snapshot.stateDigest !== 'string') ||
        (snapshot.stateDigest === '' && snapshot.revision !== 0) || snapshot.stamp !== veraStateStamp(source.vbc2)) {
      throw new WidgetFrameError('INVALID_STATE')
    }
    let raw: Object
    try {
      raw = JSON.parse(encodedState) as Object
      validateSavedValue(raw, check)
    } catch (error) {
      if (error instanceof WidgetFrameError) { throw error }
      throw new WidgetFrameError('INVALID_STATE')
    }
    check()
    let digest = snapshot.stateDigest === '' ? '' : digestOf(encodedState)
    if (snapshot.stateDigest !== undefined && snapshot.stateDigest !== digest) {
      throw new WidgetFrameError('INVALID_STATE')
    }
    check()
    let module = deserializeVbc2(source.vbc2)
    check()
    let widget = module.functions.find((fn): boolean => fn.name === 'widget')
    if (widget === undefined) { cardLimit('widget entry required') }
    let tokenDigest = digest === '' ? stateDigest(JSON.stringify(raw)) : digest
    check()
    let prepared: PreparedWidgetFrame = new PreparedWidgetFrameHandle()
    preparedWidgetFrames.set(prepared, { encodedState: encodedState, raw: raw, program: source, module: module,
      hasSize: widget.parameterCount === 2, tokenDigest: tokenDigest, metadata: { vmGeneration: snapshot.vmGeneration,
        revision: snapshot.revision, stamp: snapshot.stamp, stateDigest: digest } })
    check()
    return prepared
  } catch (error) {
    let failure = error instanceof WidgetFrameError ? error : new WidgetFrameError('RENDER_ERROR')
    renderDiagnostic(failure.result, started, 'prepare', program, metadata)
    throw failure
  }
}

export function buildWidgetFrame(prepared: PreparedWidgetFrame, dimension: number,
    limits: WidgetFrameLimits = {}): LiveFrame {
  let started = Date.now()
  let saved: PreparedWidgetFrameData | undefined
  try {
    let maxSteps = limits.maxSteps === undefined ? LIVE_MAX_STEPS : limits.maxSteps
    let deadlineMs = limits.deadlineMs === undefined ? 100 : limits.deadlineMs
    if (!Number.isSafeInteger(maxSteps) || maxSteps < 0) { throw new WidgetFrameError('OVERRUN') }
    let clock = widgetFrameClock(limits)
    let check = (): void => { clock() }
    check()
    saved = preparedWidgetFrames.get(prepared)
    if (saved === undefined) { throw new WidgetFrameError('INVALID_STATE') }
    let source = saved.program
    let encodedState = saved.encodedState
    let snapshot = saved.metadata
    let state: RuntimeValue
    try {
      let raw = saved.raw
      state = decodeRuntimeValue(raw)
    } catch (error) {
      if (error instanceof WidgetFrameError) { throw error }
      throw new WidgetFrameError('INVALID_STATE')
    }
    check()
    let module = saved.module
    let host = new WidgetFrameHost()
    host.effectsAllowed = false
    let steps = 0
    let execute = (entry: string, args: RuntimeValue[]): RuntimeValue => {
      check()
      if (entry === 'init' || entry === 'view' || entry === 'widgetRefresh') {
        throw new WidgetFrameError('RENDER_ERROR', 'invalid widget draw entry')
      }
      let vm = new VirtualMachine(module, host, maxSteps - steps, { now: clock, deadlineMs: deadlineMs }, { journalMode: 'JOURNAL' })
      let scope = vm.beginTurn(new Object(), state)
      try {
        let result = vm.executePure(entry, args)
        steps += vm.stepsExecuted()
        check()
        scope.accept()
        return result
      } catch (error) {
        scope.rollback()
        throw error as Error
      }
    }
    let frame = projectWidgetFrame(source, dimension, { hasWidget: true, hasSize: saved.hasSize,
      state: state, execute: execute, encodedState: (): string => encodedState },
      { maxNodes: 40, strict: true, checkBudget: check, stateStamp: snapshot.stamp, tokenDigest: saved.tokenDigest })
    frame.sourceVersion = { vmGeneration: snapshot.vmGeneration, revision: snapshot.revision,
      versionId: source.versionId, stamp: snapshot.stamp, stateDigest: snapshot.stateDigest }
    frame.actions = frameActions(frame.nodes)
    check()
    if (cardFrameBytes(frame) + CARD_DELIVERY_RESERVE_BYTES > LIVE_MAX_JSON) { cardLimit('widget binding exceeds size budget') }
    check()
    renderDiagnostic('OK', started, 'build', source, snapshot, frame.dimension)
    return frame
  } catch (error) {
    let result: WidgetFrameResult = 'RENDER_ERROR'
    if (error instanceof RuntimeTrap) {
      if (error.trapCode === 'R-BUDGET' || error.trapCode === 'R0017') { result = 'OVERRUN' }
      else if (error.trapCode === 'R0028' ||
          (error.trapCode === 'R0021' && error.message === 'view tree too deep (max 8)')) { result = 'CARD_LIMIT' }
    }
    let failure = error instanceof WidgetFrameError ? error : new WidgetFrameError(result)
    renderDiagnostic(failure.result, started, 'build', saved?.program, saved?.metadata, dimension)
    throw failure
  }
}
