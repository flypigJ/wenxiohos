// The c parameter limits simultaneous requests on this signed file URL.
// Share the allowance across local consumers without storing the ticket in
// the queue, checkpoints, or the process-wide table.
import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { providerContent } from '../cloud/ContentLinks'

interface TicketWaiter {
  owner: Object
  ready: () => void
  cancel: () => void
}

interface TicketUsage {
  limit: number
  active: number
  waiting: TicketWaiter[]
}

export class Pan115Ticket {
  private static readonly live: Map<string, TicketUsage> = new Map()
  private static readonly pending: Set<string> = new Set()
  private readonly key: string
  readonly limit: number

  private constructor(url: string, limit: number) {
    const digest = hash.createHash('sha256')
    digest.update(new util.TextEncoder().encodeInto(url).buffer as ArrayBuffer)
    this.key = digest.digest()
    this.limit = limit
  }

  static from(url: string): Pan115Ticket | undefined {
    if (!providerContent(url, ['115.com', '115cdn.com', '115cdn.net', '115cdn.cn'])) return undefined
    const query = url.indexOf('?')
    if (query < 0) return undefined
    let limit = 0
    for (const pair of url.slice(query + 1).split('&')) {
      const eq = pair.indexOf('=')
      let key = eq < 0 ? pair : pair.slice(0, eq)
      try { key = decodeURIComponent(key) } catch { continue }
      if (key !== 'c') continue
      let value = ''
      try { value = eq < 0 ? '' : decodeURIComponent(pair.slice(eq + 1)) } catch {}
      // Zero is unrestricted. An ambiguous value cannot lift another cap.
      const count = /^\d+$/.test(value) && Number.isSafeInteger(Number(value)) ? Number(value) : 1
      if (count > 0 && (!limit || count < limit)) limit = count
    }
    if (!limit) return undefined
    const path = url.indexOf('/', 8)
    const host = url.slice(8, path).toLowerCase().replace(/:443$/, '')
    return new Pan115Ticket(host + url.slice(path), limit)
  }

  // Until the OS returns its handle, a surviving task could use one slot
  // on any capped 115 URL. Count it once, even across repeated polls.
  static expect(tid: string): void {
    Pan115Ticket.pending.add(tid)
  }

  static resolved(tid: string): void {
    if (!Pan115Ticket.pending.delete(tid)) return
    Pan115Ticket.live.forEach((usage: TicketUsage, key: string) => Pan115Ticket.drain(key, usage))
  }

  private static drain(key: string, usage: TicketUsage): void {
    while (usage.active + Pan115Ticket.pending.size < usage.limit && usage.waiting.length) {
      usage.active++
      usage.waiting.shift()?.ready()
    }
    if (!usage.active && !usage.waiting.length) Pan115Ticket.live.delete(key)
  }

  private usage(): TicketUsage {
    const current = Pan115Ticket.live.get(this.key)
    if (current) return current
    const created: TicketUsage = { limit: this.limit, active: 0, waiting: [] }
    Pan115Ticket.live.set(this.key, created)
    return created
  }

  canStart(): boolean {
    const usage = Pan115Ticket.live.get(this.key)
    return !usage?.waiting.length && (usage?.active ?? 0) + Pan115Ticket.pending.size < this.limit
  }

  // Bind an already-running task before dropping its unknown reservation.
  claim(running: boolean = false): boolean {
    if (!running && !this.canStart()) return false
    this.usage().active++
    return true
  }

  async take(owner: Object): Promise<void> {
    if (this.claim()) return
    await new Promise<void>((resolve, reject) => {
      this.usage().waiting.push({ owner, ready: resolve, cancel: () => reject(new Error('cancelled')) })
    })
  }

  cancel(owner: Object): void {
    const usage = Pan115Ticket.live.get(this.key)
    if (!usage) return
    usage.waiting = usage.waiting.filter((wait: TicketWaiter) => {
      if (wait.owner !== owner) return true
      wait.cancel()
      return false
    })
    Pan115Ticket.drain(this.key, usage)
  }

  release(): void {
    const usage = Pan115Ticket.live.get(this.key)
    if (!usage?.active) return
    usage.active--
    Pan115Ticket.drain(this.key, usage)
  }
}
