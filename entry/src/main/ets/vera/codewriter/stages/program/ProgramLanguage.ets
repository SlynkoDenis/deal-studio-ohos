import { languageWith } from '../CatalogueLanguage'

/** The components a full-canvas program is shown: the surface, the frame around it, and a few controls for outside it. */
const SURFACE_COMPONENTS: string[] = ['AppTheme', 'Surface', 'Column', 'Row', 'Text', 'Header', 'Button', 'ActionBar']

/** The components a 3D program is shown: the world, the frame around it, and the few controls and texts beside it. */
export const WORLD_COMPONENTS: string[] = ['AppTheme', 'World', 'Column', 'Row', 'Text', 'Header', 'Button', 'ActionBar']

/**
 * The language for writing a full-canvas program: the generation prompt with its catalogue replaced by the surface's
 * components and std/gfx, and its advice on composing screens of sections replaced by the surface guide and example.
 * `language` is the generation prompt as a host holds it, with the catalogue spliced in or not.
 */
export function surfaceLanguage(language: string, guide: string): string {
  return languageWith(language, SURFACE_COMPONENTS, guide)
}

/** The language for writing a 3D program: the World's components and std/scene, with the world guide and its example. */
export function worldLanguage(language: string, guide: string): string {
  return languageWith(language, WORLD_COMPONENTS, guide)
}

/** For a scene: in a whole program the section's __PASSTHROUGH__ has been written out, so the guide is read with that. */
export const SCENE_IN_PROGRAM: string = '\nThe scene below is already part of a whole program: where the guide says to return only ' +
  'the fields a handler changes with __PASSTHROUGH__, this program writes every field out; keep doing that. A setting the ' +
  'change adds that the scene settles from (a new kind of bet, a choice) is copied into the scene\'s own fields when the ' +
  'motion starts, beside the ones already copied there, and settled from that copy: the form may change while it moves.\n'

export function usesOnly(source: string, kinds: string[]): boolean {
  let found = source.match(new RegExp('ui\\.([A-Z][A-Za-z]*)\\(', 'g'))
  if (found === null) { return true }
  for (let call of found) {
    if (kinds.indexOf(call.substring(3, call.length - 1)) < 0) { return false }
  }
  return true
}
