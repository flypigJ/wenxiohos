// AGPL-3.0-only. Directory-only pacing from lib/data/providers/pan123.dart.
import { rcp } from '@kit.RemoteCommunicationKit'
import { Json } from './drives/Protocol'

interface PanPage {
  owner: Pan123Listing
  read: () => Promise<Json>
  resolve: (value: Json) => void
  reject: (reason: Error) => void
}

function retryTime(headers: rcp.ResponseHeaders): number {
  const names = Object.keys(headers).filter((name: string) => name.toLowerCase() === 'retry-after')
  if (names.length !== 1) return 0
  const entry = headers[names[0]]
  const value = typeof entry === 'string' ? entry : entry?.length === 1 ? entry[0] : ''
  if (!value) return 0
  const raw = value.trim()
  if (/^\d+$/.test(raw)) return Math.min(Number.MAX_SAFE_INTEGER, Date.now() + Number(raw) * 1000)
  if (!/^[A-Za-z]{3}, \d{2} [A-Za-z]{3} \d{4} \d{2}:\d{2}:\d{2} GMT$/.test(raw)) return 0
  const date = Date.parse(raw)
  return Number.isFinite(date) && new Date(date).toUTCString() === raw ? date : 0
}

// The provider rate limit spans public and personal pages. Only individual
// GETs enter this queue; a retry signs a new request for the same page.
export class Pan123Listing {
  static readonly limited: Error = new Error('123 请求过于频繁，请稍后重试')
  private static interval: number = 600
  private static next: number = 0
  private static waiting: PanPage[] = []
  private static running?: PanPage
  private closed: boolean = false
  private resume?: () => void

  static throttle(headers?: rcp.ResponseHeaders): Error {
    if (headers) Pan123Listing.next = Math.max(Pan123Listing.next, retryTime(headers))
    return Pan123Listing.limited
  }

  close(): void {
    this.closed = true
    const stopped = new Error('已停止')
    Pan123Listing.waiting = Pan123Listing.waiting.filter((page: PanPage) => {
      if (page.owner !== this) return true
      page.reject(stopped)
      return false
    })
    const active = Pan123Listing.running
    if (active?.owner === this) active.reject(stopped)
    this.resume?.()
  }

  page(read: () => Promise<Json>): Promise<Json> {
    return new Promise<Json>((resolve, reject) => {
      if (this.closed) { reject(new Error('已停止')); return }
      Pan123Listing.waiting.push({ owner: this, read, resolve, reject })
      Pan123Listing.run()
    })
  }

  private static async run(): Promise<void> {
    if (Pan123Listing.running) return
    while (Pan123Listing.waiting.length) {
      const job = Pan123Listing.waiting.shift()
      if (!job) return
      Pan123Listing.running = job
      try { job.resolve(await job.owner.issue(job.read)) }
      catch (err) { job.reject(err as Error) }
      finally { Pan123Listing.running = undefined }
    }
  }

  private async issue(read: () => Promise<Json>): Promise<Json> {
    for (let attempt = 0; attempt < 3; attempt++) {
      const delay = Pan123Listing.next - Date.now()
      // Never let a large Retry-After wrap into an immediate timer.
      if (delay > 2147483647) throw Pan123Listing.limited
      if (delay > 0) {
        await new Promise<void>((resolve) => {
          const timer = setTimeout(resolve, delay)
          this.resume = (): void => { clearTimeout(timer); resolve() }
        })
        this.resume = undefined
      }
      if (this.closed) throw new Error('已停止')
      Pan123Listing.next = Date.now() + Pan123Listing.interval
      try {
        return await read()
      } catch (err) {
        if (err !== Pan123Listing.limited) throw err as Error
        Pan123Listing.interval = 1000
        const backoff = [2000, 5000, 10000][attempt]
        Pan123Listing.next = Math.max(Pan123Listing.next, Date.now() + backoff)
        if (this.closed) throw new Error('已停止')
      }
    }
    throw Pan123Listing.limited
  }
}
