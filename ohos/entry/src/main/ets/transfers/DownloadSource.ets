// A source belongs to one in-process selection. The queue index must never
// contain a resolver, request header, share code or signed URL.
import { request } from '@kit.BasicServicesKit'
import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { MediaRefresh, MediaSourceTicket } from '../media/MediaFormat'
import { checkedUrl, Download } from './TransferModel'
import { WifiAccess } from './WifiAccess'

export function expiredStatus(status: number): boolean {
  return status === 401 || status === 403 || status === 410
}

export class DownloadSource {
  private readonly refresh: MediaRefresh
  private stop?: () => void
  private detach?: () => void
  private status: number = 0
  private attempts: number = 0
  private readonly renewals: number
  private generation: number = 0
  private closed: boolean = false
  private issued: MediaSourceTicket
  private readonly rejected: Set<string> = new Set()
  private readonly save: () => boolean

  constructor(url: string, headers: Record<string, string>, size: number, refresh: MediaRefresh,
    save: () => boolean, retries: number = 2) {
    // Re-authorizing a rejected ticket is different from retrying transport
    // errors. Do not hammer a provider with dozens of credentialed requests.
    this.renewals = Math.min(2, retries)
    this.issued = { url, headers, bytes: size }
    this.save = save
    this.refresh = refresh
  }

  url(): string { return this.issued.url }
  headers(): Record<string, string> { return this.issued.headers }
  replaced(): boolean { return this.rejected.size > 0 }
  denied(): boolean { return expiredStatus(this.status) }
  canRenew(): boolean { return !this.closed && this.attempts < this.renewals }
  resetBudget(): void { this.attempts = 0 }

  watch(task: request.agent.Task): void {
    this.unwatch()
    if (this.closed) return
    const generation = this.generation
    const receive = (reply: request.agent.HttpResponse): void => {
      if (generation === this.generation && reply.statusCode >= 200) this.status = reply.statusCode
    }
    try {
      task.on('response', receive)
      this.detach = (): void => { task.off('response', receive) }
    } catch {}
  }

  unwatch(): void {
    this.generation++
    try { this.detach?.() } catch {}
    this.detach = undefined
  }

  cancel(): void { this.stop?.() }

  close(): void {
    this.closed = true
    this.cancel()
    this.unwatch()
  }

  private fingerprint(source: MediaSourceTicket): string {
    const fields = Object.keys(source.headers).map((key: string) =>
      key.toLowerCase() + '\n' + source.headers[key].trim()).sort()
    const key = hash.createHash('sha256')
    key.update(new util.TextEncoder().encodeInto(JSON.stringify([source.url, JSON.stringify(fields)])).buffer as ArrayBuffer)
    return key.digest()
  }

  retire(item: Download): boolean {
    // Persist only that the OS reservation is stale. A crash during renewal
    // must not let a new writer combine it with a replacement's checkpoint.
    item.sourceExpired = true
    return this.save()
  }

  async next(item: Download, current: () => boolean): Promise<MediaSourceTicket> {
    if (!this.canRenew() || this.stop || !current()) throw new Error('denied')
    this.attempts++
    this.rejected.add(this.fingerprint(this.issued))
    let active = true
    let pin = false
    let timer = -1
    const valid = (): boolean => active && !this.closed && current() && (!item.wifi || pin && WifiAccess.valid())
    try {
      if (item.wifi) {
        pin = await WifiAccess.acquire()
        if (!pin) throw new Error('offline')
      }
      if (!valid()) throw new Error('cancelled')
      const received = await new Promise<MediaSourceTicket>((resolve, reject) => {
        let close: (() => void) | undefined
        const interrupt = (): void => {
          if (!active) return
          active = false
          // Cancel the listing before its strict Wi-Fi binding is released.
          try { close?.() } catch {}
          reject(new Error('cancelled'))
        }
        this.stop = interrupt
        timer = setTimeout(interrupt, 60000)
        this.refresh(valid, (cancel: () => void) => {
          if (!active) cancel()
          else close = cancel
        }).then(resolve, reject)
      })
      if (!valid()) throw new Error('cancelled')
      const url = checkedUrl(received.url)
      if (!url.startsWith('https://') || !Number.isSafeInteger(received.bytes) || received.bytes <= 0 ||
        received.bytes !== item.expectedSize || received.bytes !== this.issued.bytes) throw new Error('version')
      const ticket: MediaSourceTicket = { url, headers: received.headers, bytes: received.bytes }
      if (this.rejected.has(this.fingerprint(ticket))) throw new Error('denied')
      return ticket
    } finally {
      active = false
      this.stop = undefined
      if (timer !== -1) clearTimeout(timer)
      if (pin) await WifiAccess.release().catch(() => {})
    }
  }

  accept(ticket: MediaSourceTicket): void {
    this.unwatch()
    this.issued = ticket
    this.status = 0
  }
}
