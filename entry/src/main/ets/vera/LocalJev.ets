import { dealerLocalJevStatus } from 'libdealer.so'

/** Developer-only local selector; readiness means the embedded bundle actually loaded. */
export class LocalJev {
  private ready: boolean = false
  private note: string = 'not loaded'
  private loading: Promise<void> | null = null
  private source: string = ''

  isReady(): boolean { return this.ready }
  statusNote(): string { return this.note }
  identity(): string { return this.source }

  prepare(): Promise<void> {
    if (this.loading !== null) { return this.loading! }
    this.note = 'loading'
    this.loading = this.load()
    return this.loading!
  }

  private async load(): Promise<void> {
    try {
      let text: string = dealerLocalJevStatus()
      let status = JSON.parse(text) as Record<string, Object>
      this.ready = status['ready'] === true && status['abi'] === 1 && status['productionAllowed'] === false
      this.source = text
      this.note = this.ready ? 'experimental / uncalibrated' : String(status['reason'] || 'unavailable')
    } catch (_e) {
      this.ready = false
      this.note = 'native module unavailable'
    }
  }
}

export const localJev: LocalJev = new LocalJev()
