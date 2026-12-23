import { common } from '@kit.AbilityKit'
import { loadRawfileText } from '../LlamaEngine'
import { LOCAL_MODEL } from '../LocalModelConfig'
import { setRequestIndexText } from '../LocalSignatures'
import { GenerationResources } from './GenerationResources'

let resources: Promise<GenerationResources> | undefined = undefined

/** Bundled generation assets shared by Chat and Generate; a failed required read can be retried. */
export function loadGenerationResources(context: common.Context): Promise<GenerationResources> {
  if (resources === undefined) {
    resources = readResources(context).catch((e: Error): GenerationResources => {
      resources = undefined
      throw e
    })
  }
  return resources
}

async function readResources(context: common.Context): Promise<GenerationResources> {
  let mgr = context.resourceManager
  let skill = await loadRawfileText(mgr, 'vera-skill.txt')
  if (skill.trim().length === 0) { throw new Error('Generation skill is empty.') }
  if (LOCAL_MODEL.requestsV2) {
    try {
      setRequestIndexText(await loadRawfileText(mgr, 'local-requests.json'))
    } catch (e) {
      console.warn('VERA-LOCAL no request index: ' + (e as Error).message)
    }
  }
  return new GenerationResources(skill)
}
