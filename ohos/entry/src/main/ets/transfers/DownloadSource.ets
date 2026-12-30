// A source belongs to one in-process selection. The queue index must never
// contain a resolver, request header, share code or signed URL.
import { request } from '@kit.BasicServicesKit'
import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { MediaRefresh, MediaSourceTicket } from '../media/MediaFormat'
import { checkedUrl, Download, lanesFor, resetRate } from './TransferModel'
import { WifiAccess } from './WifiAccess'

export function expiredStatus(status: number): boolean {
  return status === 401 || status === 403 || status === 410
}

// Apply the same eligibility rules to a new ticket and a self-transfer
// fallback. The requested setting is captured when the task is queued.
export function configureRanges(item: Download, url: string, configured: number): void {
  if (!item.platform) return
  const profile = item.fast ? 'quark_fast' : item.platform
  item.rangeMode = configured ? 'manual' : 'auto'
  item.rangeLanes = 0
  item.rangeReason = ''
  const maximum = lanesFor(profile, configured, true)
  if (configured === 1) item.rangeReason = 'manual-single'
  else if (maximum <= 1) item.rangeReason = 'unsupported'
  else if (item.limit) item.rangeReason = 'rate-cap'
  else if (!item.expectedSize) item.rangeReason = 'unknown-size'
  else if (item.expectedSize < 16 * 1024 * 1024) item.rangeReason = 'small-file'
  else if (!url.startsWith('https://')) item.rangeReason = 'insecure-url'
  else item.rangeLanes = configured ? maximum : lanesFor(profile, 0, WifiAccess.unmetered())
  item.transport = item.rangeLanes ? '' : 'system'
}

// The first link and every renewal use the same Wi-Fi policy, cancellation,
// timeout and original-file checks. No synthetic or empty URL is needed.
export class SourceRequest {
  private stop?: () => void
  private cancelled: boolean = false

  cancel(): void {
    this.cancelled = true
    this.stop?.()
  }

  async resolve(item: Download, current: () => boolean, refresh: MediaRefresh,
    fastEnabled: () => boolean = () => false): Promise<MediaSourceTicket> {
    if (this.cancelled || this.stop || !current()) throw new Error('cancelled')
    let active = true
    let pin = false
    let timer = -1
    const valid = (): boolean => active && !this.cancelled && current() && (!item.wifi || pin && WifiAccess.valid())
    try {
      if (item.wifi) {
        pin = await WifiAccess.acquire()
        if (!pin) throw new Error('offline')
      }
      if (!valid()) throw new Error('cancelled')
      const allowFast = fastEnabled()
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
        refresh(valid, (cancel: () => void) => {
          if (!active) cancel()
          else close = cancel
        }, allowFast).then(resolve, reject)
      })
      if (!valid()) throw new Error('cancelled')
      const url = checkedUrl(received.url)
      if (!url.startsWith('https://') || !Number.isSafeInteger(received.bytes) || received.bytes <= 0 ||
        received.bytes !== item.expectedSize) throw new Error('version')
      const ticket: MediaSourceTicket = { url, headers: received.headers, bytes: received.bytes }
      if (received.fast === true) {
        if (!allowFast || !fastEnabled()) throw new Error('denied')
        ticket.fast = true
      } else if (allowFast && received.fastReason &&
        ['conversation', 'history', 'message', 'send', 'token', 'ticket', 'origin', 'size'].includes(received.fastReason)) {
        ticket.fastReason = received.fastReason
      }
      return ticket
    } finally {
      active = false
      this.stop = undefined
      if (timer !== -1) clearTimeout(timer)
      if (pin) await WifiAccess.release().catch(() => {})
    }
  }
}

export class DownloadSource {
  private readonly refresh: MediaRefresh
  private pending?: SourceRequest
  private detach?: () => void
  private status: number = 0
  private attempts: number = 0
  private readonly renewals: number
  private generation: number = 0
  private closed: boolean = false
  private issued: MediaSourceTicket
  private readonly rejected: Set<string> = new Set()
  private readonly save: () => boolean
  private readonly ordinary: number
  private readonly fastEnabled: () => boolean
  private staleReservation: boolean = false
  private refused: boolean = false
  private readonly watchLogin?: () => () => boolean
  private loginExpired?: () => boolean

  constructor(url: string, headers: Record<string, string>, size: number, refresh: MediaRefresh,
    save: () => boolean, retries: number = 2, ordinary: number = 0, fastEnabled: () => boolean = () => false,
    watchLogin?: () => () => boolean) {
    // Re-authorizing a rejected ticket is different from retrying transport
    // errors. Do not hammer a provider with dozens of credentialed requests.
    this.renewals = Math.min(2, retries)
    this.issued = { url, headers, bytes: size }
    this.save = save
    this.refresh = refresh
    this.ordinary = ordinary
    this.fastEnabled = fastEnabled
    this.watchLogin = watchLogin
  }

  url(): string { return this.issued.url }
  headers(): Record<string, string> { return this.issued.headers }
  replaced(): boolean { return this.staleReservation }
  restoreRefusal(): void { this.refused = true }
  denied(): boolean { return this.refused || expiredStatus(this.status) }
  canRenew(): boolean { return !this.closed && this.attempts < this.renewals }
  resetBudget(): void { this.attempts = 0; this.loginExpired = undefined }

  // Only the provider's signed-in resolver can mark a login as expired.
  // A CDN refusal by itself only requests a replacement URL.
  takeExpiredLogin(): (() => boolean) | undefined {
    const active = this.loginExpired
    this.loginExpired = undefined
    return active
  }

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

  cancel(): void { this.pending?.cancel() }

  close(): void {
    this.closed = true
    this.cancel()
    this.unwatch()
  }

  // ETags are resource-scoped. Remember which URL supplied verified bytes,
  // without retaining the URL or pinning them to expiring request headers.
  locationKey(tid: string, url: string = this.issued.url): string {
    const key = hash.createHash('sha256')
    key.update(new util.TextEncoder().encodeInto(JSON.stringify([tid, url])).buffer as ArrayBuffer)
    return key.digest().toLowerCase()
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
    if (!this.canRenew() || this.pending || !current()) throw new Error('denied')
    this.attempts++
    this.rejected.add(this.fingerprint(this.issued))
    const pending = new SourceRequest()
    this.pending = pending
    this.loginExpired = undefined
    const watching = this.watchLogin?.()
    try {
      const fast = (): boolean => item.platform === 'quark' && !!item.owner && item.fast && this.fastEnabled()
      const ticket = await pending.resolve(item, () => !this.closed && current(), this.refresh, fast)
      if (this.closed || !current()) throw new Error('cancelled')
      if (ticket.bytes !== this.issued.bytes) throw new Error('version')
      if (this.rejected.has(this.fingerprint(ticket))) throw new Error('denied')
      return ticket
    } catch (error) {
      if (watching && (error as Error)?.message === '登录已过期' && !this.closed && current() && watching()) {
        this.loginExpired = watching
      }
      throw error as Error
    } finally { this.pending = undefined }
  }

  // Once the job falls back to an ordinary grant it can never promote
  // itself again, even if a later refresh finds a reusable message.
  reprofile(item: Download, ticket: MediaSourceTicket): boolean {
    if (item.platform !== 'quark' || !item.fast || ticket.fast) return false
    item.fast = false
    configureRanges(item, ticket.url, this.ordinary)
    return true
  }

  accept(ticket: MediaSourceTicket, changedRoute?: Download, reserved: boolean = false): void {
    this.unwatch()
    this.staleReservation = !reserved
    this.issued = ticket
    this.status = 0
    this.refused = false
    if (!changedRoute) return
    resetRate(changedRoute)
    changedRoute.activeLanes = 0
    changedRoute.peakLanes = 0
    changedRoute.usedLanes = 0
    changedRoute.timedRanges = 0
    changedRoute.tlsRanges = 0
    changedRoute.httpStatus = 0
    changedRoute.httpVersion = ''
  }
}
