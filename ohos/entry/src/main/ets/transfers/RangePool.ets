import { deviceInfo } from '@kit.BasicServicesKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { ByteSlice, rangeHeaders } from './TransferModel'
import { WifiAccess } from './WifiAccess'
import { expiredStatus } from './DownloadSource'

export interface RangeReply {
  bytes: ArrayBuffer
  status: number
  range: string
  tag: string
  modified: string
  date: string
  encoding: string
}

// Bound memory and live connections globally, including concurrent folder jobs.
// Waiters from other files take turns as connections are released.
interface WaitingRange {
  owner: RangePool
  offset: number
  size: number
  ready: () => void
  cancel: () => void
}

class Slots {
  private static used: number = 0
  private static live: Map<RangePool, number> = new Map<RangePool, number>()
  private static bytes: number = 0
  private static queue: WaitingRange[] = []

  static async take(owner: RangePool, size: number, offset: number): Promise<void> {
    if (!Number.isSafeInteger(size) || size < 1 || size > 256 * 1024) throw new Error('invalid')
    await new Promise<void>((resolve, reject) => {
      Slots.queue.push({ owner, size, offset, ready: resolve, cancel: () => reject(new Error('cancelled')) })
      Slots.admit()
    })
  }

  static cancel(owner: RangePool): void {
    Slots.queue = Slots.queue.filter((waiting: WaitingRange) => {
      if (waiting.owner !== owner) return true
      waiting.cancel()
      return false
    })
    Slots.admit()
  }

  static admit(): void {
    // A 512-lane Quark task uses 128 KiB blocks. Concurrent 256 KiB
    // workers count twice, including buffers still being written to disk.
    while (Slots.queue.length && Slots.used < 512) {
      const index = Slots.queue.findIndex((w: WaitingRange) =>
        (Slots.live.get(w.owner) ?? 0) < w.owner.limit() && Slots.bytes + w.size <= 64 * 1024 * 1024)
      if (index < 0) return
      const first = Slots.queue[index]
      const needed = first.owner.needed?.()
      if (needed?.length && !needed.includes(first.offset)) {
        // Swap only this owner's waiting slots. Other files keep their exact
        // place, and the replacement must fit the remaining memory budget.
        const preferred = Slots.queue.findIndex((w: WaitingRange) => w.owner === first.owner &&
          needed.includes(w.offset) && Slots.bytes + w.size <= 64 * 1024 * 1024)
        if (preferred >= 0) {
          Slots.queue[index] = Slots.queue[preferred]
          Slots.queue[preferred] = first
        }
      }
      const next = Slots.queue.splice(index, 1)[0]
      Slots.live.set(next.owner, (Slots.live.get(next.owner) ?? 0) + 1)
      Slots.bytes += next.size
      Slots.used++
      next.ready()
    }
  }

  static release(owner: RangePool, size: number): void {
    const used = Slots.live.get(owner) ?? 0
    if (used <= 1) Slots.live.delete(owner)
    else Slots.live.set(owner, used - 1)
    Slots.bytes -= size
    Slots.used--
    Slots.admit()
  }
}

function readField(headers: rcp.ResponseHeaders, key: string): string {
  let result = ''
  let found = false
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() !== key) continue
    if (found) throw new Error('invalid')
    const value = headers[name]
    if (typeof value === 'string') result = value.trim()
    else if (Array.isArray(value) && value.length === 1) result = value[0].trim()
    else throw new Error('invalid')
    found = true
  }
  return result
}

// Only retain the origin's host and port, never a signed path or query.
function rangeHost(source: string): string {
  const authority = /^https:\/\/([a-z0-9.-]{1,254}|\[[0-9a-f:]{2,39}\])(?::(\d{1,5}))?(?:[/?#]|$)/i.exec(source)
  if (!authority) return ''
  const host = authority[1].toLowerCase().replace(/\.$/, '')
  const port = authority[2] ? Number(authority[2]) : 443
  if (!port || port > 65535 || host.length > 253) return ''
  if (host.startsWith('[')) {
    const sides = host.slice(1, -1).split('::')
    const groups = sides.filter((part: string) => part.length > 0).join(':').split(':')
    if (host !== '[::]' && (sides.length > 2 || (sides.length === 2 ? groups.length >= 8 : groups.length !== 8) ||
      !groups.every((group: string) => /^[0-9a-f]{1,4}$/.test(group)))) return ''
  } else if (!host.split('.').every((label: string) => /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return ''
  return port === 443 ? host : host + ':' + port
}

export class RangePool {
  private static deadlines: Map<string, number> = new Map()

  static cooling(source: string): boolean {
    return RangePool.blocked(rangeHost(source))
  }

  private static blocked(host: string): boolean {
    const until = RangePool.deadlines.get(host)
    if (!until) return false
    if (until > Date.now()) return true
    RangePool.deadlines.delete(host)
    return false
  }

  // As in the desktop range transport, all jobs for a busy host must
  // observe Retry-After. Leave the checkpoint available for manual resume.
  static defer(source: string, value: string): boolean {
    if (!value) return false
    const host = rangeHost(source)
    if (!host) return false
    const now = Date.now()
    let until = 0
    if (/^\d+$/.test(value)) {
      until = Math.min(Number.MAX_SAFE_INTEGER, now + Number(value) * 1000)
    } else if (/^[A-Za-z]{3}, \d{2} [A-Za-z]{3} \d{4} \d{2}:\d{2}:\d{2} GMT$/.test(value)) {
      until = Date.parse(value)
      if (new Date(until).toUTCString() !== value) return false
    }
    if (!Number.isFinite(until) || until <= now) return false
    let first = ''
    let earliest = Infinity
    RangePool.deadlines.forEach((end: number, key: string) => {
      if (end <= now) RangePool.deadlines.delete(key)
      else if (end < earliest) {
        first = key
        earliest = end
      }
    })
    if (RangePool.deadlines.size >= 256 && !RangePool.deadlines.has(host)) RangePool.deadlines.delete(first)
    RangePool.deadlines.set(host, Math.max(until, RangePool.deadlines.get(host) ?? 0))
    return true
  }

  private session?: rcp.Session
  private networkTimer: number = -1
  private pinned: boolean = false
  private bindingChecked: boolean = false
  private stopped: boolean = false
  private source: string
  private readonly host: string
  private original: Record<string, string>
  private wifi: boolean
  private cap: number
  private readonly maximum: number
  private meteredCap: number
  private activity: (delta: number) => void
  private transfer: rcp.TransferConfiguration = {
    autoRedirect: false, timeout: { connectMs: 10000, transferMs: 60000 }
  }
  private rateLimited: boolean = false
  disconnected: boolean = false
  needed?: () => number[]

  constructor(source: string, headers: Record<string, string>, wifi: boolean, cap: number,
    meteredCap: number = 0, activity: (delta: number) => void = () => {}, maximum: number = 0) {
    this.source = source
    this.host = rangeHost(source)
    this.original = headers
    this.wifi = wifi
    this.cap = cap
    this.maximum = Math.max(cap, maximum)
    this.meteredCap = meteredCap
    this.activity = activity
  }

  limit(): number { return this.cap }

  async open(): Promise<boolean> {
    try {
      if (this.wifi) {
        this.pinned = await WifiAccess.acquire()
        if (!this.pinned) return false
        this.networkTimer = setInterval(() => {
          if (!WifiAccess.valid()) {
            this.disconnected = true
            this.cancel()
          }
        }, 850)
      } else if (this.meteredCap > 0 && this.meteredCap < this.maximum) {
        // A downgrade limits new work immediately. After Wi-Fi returns, grow
        // by waves and wake blocked work even if all old sockets are stalled.
        this.networkTimer = setInterval(() => {
          if (this.stopped || this.rateLimited) return
          const before = this.cap
          this.cap = WifiAccess.unmetered() ? Math.min(this.maximum, before * 2) : this.meteredCap
          if (this.cap > before) Slots.admit()
        }, 850)
      }
      if (this.stopped) return false
      // Independent HTTP/1.1 streams match the desktop client's range transport.
      if (deviceInfo.sdkApiVersion >= 26) this.transfer.httpVersionSelectCallback = () => '1.1'
      this.session = rcp.createSession({
        connectionConfiguration: { maxConnectionsPerHost: this.maximum, maxTotalConnections: this.maximum },
        requestConfiguration: { transfer: this.transfer }
      })
      return true
    } catch { return false }
  }

  private checkBinding(): void {
    if (!this.wifi || this.bindingChecked) return
    if (!WifiAccess.bound()) {
      this.disconnected = true
      this.cancel()
      throw new Error('offline')
    }
    // Concurrent admissions in the same microtask wave share two IPCs.
    // Do not carry a successful check across an async network completion.
    this.bindingChecked = true
    Promise.resolve().then(() => { this.bindingChecked = false })
  }

  private recordBusy(code: number, headers: rcp.ResponseHeaders): boolean {
    if (code !== 429 && code !== 503) return false
    let delayed = false
    try { delayed = RangePool.defer(this.source, readField(headers, 'retry-after')) } catch {}
    if (delayed || code === 429) this.rateLimited = true
    return delayed
  }

  private checkStatus(code: number): void {
    if (code === 429 || (code === 503 && this.rateLimited)) {
      this.rateLimited = true
      throw new Error('limited')
    }
    if (expiredStatus(code)) throw new Error('denied')
    if (code === 408 || code >= 500) throw new Error('transient')
    if (code === 200) throw new Error('range-ignored')
    if (code !== 206) throw new Error('invalid')
  }

  async get(piece: ByteSlice, validator: string, progress: (count: number) => void,
    consume: (reply: RangeReply) => Promise<void>, expectedSize: number = 0): Promise<void> {
    const size = piece.last - piece.first + 1
    if (this.stopped) throw new Error('cancelled')
    if (this.rateLimited || RangePool.blocked(this.host)) throw new Error('limited')
    await Slots.take(this, size, piece.first)
    try {
      const session = this.session
      if (!session || this.stopped) throw new Error('cancelled')
      if (this.rateLimited || RangePool.blocked(this.host)) throw new Error('limited')
      this.checkBinding()
      const headers = rangeHeaders(this.original, validator)
      headers['Range'] = 'bytes=' + piece.first + '-' + piece.last
      const request = new rcp.Request(this.source, 'GET', headers)
      let status = 0
      let delayed = false
      let refusal: rcp.ResponseHeaders | undefined = undefined
      if (deviceInfo.sdkApiVersion >= 20) {
        // Stop admitting other jobs on receipt of the headers, even while
        // a slow error body is still being read. Count a delta only once.
        const events: rcp.HttpEventsHandler = {
          onStatusCodeReceive: (value: number) => {
            status = value
            if (refusal && !delayed) delayed = this.recordBusy(status, refusal)
          },
          onHeaderReceive: (fields: rcp.ResponseHeaders) => {
            if (!status) refusal = fields
            else if (!delayed) delayed = this.recordBusy(status, fields)
          }
        }
        request.configuration = { transfer: this.transfer, tracing: { httpEventsHandler: events } }
      }
      const buffer = new ArrayBuffer(size)
      const bytes = new Uint8Array(buffer)
      let length = 0
      let overflow = false
      request.destination = (part: ArrayBuffer): void => {
        if (this.stopped || overflow) return
        if (length + part.byteLength > size) {
          overflow = true
          try { session.cancel(request) } catch {}
          return
        }
        bytes.set(new Uint8Array(part), length)
        length += part.byteLength
        progress(length)
      }
      let response: rcp.Response
      this.activity(1)
      try {
        response = await session.fetch(request)
      } catch {
        if (this.stopped) throw new Error('cancelled')
        // An error page may be larger than the probe. Preserve a known
        // refusal even when we cancelled the response to bound its size.
        if (status) this.checkStatus(status)
        if (overflow) throw new Error('invalid')
        throw new Error('transient')
      } finally { this.activity(-1) }
      if (this.stopped) throw new Error('cancelled')
      const code = response.statusCode
      if (!delayed) this.recordBusy(code, response.headers)
      this.checkStatus(code)
      const range = readField(response.headers, 'content-range')
      const total = /\/(\d+)$/.exec(range)
      if (expectedSize && total && Number(total[1]) !== expectedSize) throw new Error('version-changed')
      if (overflow) throw new Error('invalid')
      if (length !== size) throw new Error('transient')
      const h = response.headers
      await consume({ bytes: buffer, status: code, range, tag: readField(h, 'etag'),
        encoding: readField(h, 'content-encoding'), modified: readField(h, 'last-modified'), date: readField(h, 'date') })
    } finally { Slots.release(this, size) }
  }

  cancel(): void {
    this.stopped = true
    Slots.cancel(this)
    try { this.session?.cancel() } catch {}
  }

  async close(): Promise<void> {
    if (this.networkTimer !== -1) clearInterval(this.networkTimer)
    this.cancel()
    try { this.session?.close() } catch {}
    this.session = undefined
    if (this.pinned) {
      this.pinned = false
      try { await WifiAccess.release() } catch {}
    }
  }
}
