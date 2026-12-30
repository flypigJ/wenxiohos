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

export class RangePool {
  private session?: rcp.Session
  private networkTimer: number = -1
  private pinned: boolean = false
  private stopped: boolean = false
  private source: string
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

  private checkStatus(code: number): void {
    if (code === 429) {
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
    if (this.stopped || this.rateLimited) throw new Error('cancelled')
    await Slots.take(this, size, piece.first)
    try {
      const session = this.session
      if (!session || this.stopped || this.rateLimited) throw new Error('cancelled')
      const headers = rangeHeaders(this.original, validator)
      headers['Range'] = 'bytes=' + piece.first + '-' + piece.last
      const request = new rcp.Request(this.source, 'GET', headers)
      let status = 0
      if (deviceInfo.sdkApiVersion >= 20) {
        const events: rcp.HttpEventsHandler = {
          onStatusCodeReceive: (value: number) => { status = value }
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
