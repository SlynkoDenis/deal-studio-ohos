import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'

export function stateDigestOf(payload: string): string {
  try {
    let digest = cryptoFramework.createMd('SHA256')
    digest.updateSync({ data: payload.length === 0 ? new Uint8Array(0) : new util.TextEncoder().encodeInto(payload) })
    let hex = ''
    for (let byte of digest.digestSync().data) { hex += byte.toString(16).padStart(2, '0') }
    return 'sha256:' + hex
  } catch (error) {
    throw new Error('Could not compute widget state digest: ' + (error as Error).message)
  }
}
