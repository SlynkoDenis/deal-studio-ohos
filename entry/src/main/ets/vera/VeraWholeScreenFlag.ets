// TODO(dslynko): rework this module

/** The whole screen as one hole before any generation; `--ps veraWhole 0` turns it off, for comparison. */
let wholeScreen: boolean = true
export function setWholeScreenEnabled(on: boolean): void { wholeScreen = on }
export function wholeScreenEnabled(): boolean { return wholeScreen }
