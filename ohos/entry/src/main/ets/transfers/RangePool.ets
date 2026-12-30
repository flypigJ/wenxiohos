import { deviceInfo } from '@kit.BasicServicesKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { ByteSlice, Download, rangeHeaders, validResponse } from './TransferModel'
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
  type?: string
}

export interface RangeObservation {
  version: (tag: string, modified: string, date: string) => string
  probe: (status: number, version?: string) => void
  payload: (delta: number) => void
  timing: (handshake: boolean) => void
}

// One transient retry tests a failed route before allowing the rest of that
// burst to share the existing repair lanes. All requests still take slots.
export class RangeRetries {
  private readonly recovery: Promise<void>[] = []
  private recovering?: Promise<boolean>
  private cursor: number = 0
  private stopped: boolean = false
  private readonly timers: Set<() => void> = new Set()
  private readonly item: Download
  private readonly verified: () => number

  constructor(item: Download, verified: () => number) {
    this.item = item
    this.verified = verified
  }

  cancel(): void {
    this.stopped = true
    this.timers.forEach((wake: () => void) => wake())
    this.timers.clear()
  }

  private async wait(ms: number): Promise<void> {
    let wake: (() => void) | undefined = undefined
    try {
      await new Promise<void>((resolve) => {
        const timer = setTimeout(resolve, ms)
        wake = (): void => { clearTimeout(timer); resolve() }
        this.timers.add(wake)
      })
    } finally {
      if (wake) this.timers.delete(wake)
    }
  }

  async request<T>(index: number, send: () => Promise<T>, lanes: number = 1): Promise<T> {
    if (this.stopped) throw new Error('cancelled')
    try {
      return await send()
    } catch (err) {
      const reason = (err as Error).message
      if (this.stopped || !this.item.retryLimit) throw err as Error
      const available = Math.max(1, Math.min(4, Math.floor(lanes / 16)))
      if (reason === 'wrong-interval') {
        // A matching validator, total and a well-formed but wrong span
        // permit one new request. Never accept that response's bytes.
        return this.enqueue<T>(this.cursor++ % available, index, send)
      }
      if (reason !== 'transient') throw err as Error
      if (available === 1) return this.enqueue<T>(0, index, send)
      const failedAt = Date.now()
      if (this.recovering) {
        const ready = await this.recovering
        if (this.stopped) throw new Error('cancelled')
        const slot = ready ? this.cursor++ % available : 0
        return this.enqueue<T>(slot, index, send, 0, 0, failedAt)
      }
      const before = this.verified()
      const first = this.enqueue<T>(0, index, send)
      this.recovering = first.then(() => this.verified() > before, () => false)
      try { return await first } finally { this.recovering = undefined }
    }
  }

  private enqueue<T>(slot: number, index: number, send: () => Promise<T>, attempt: number = 0,
    stalled: number = 0, failedAt: number = Date.now()): Promise<T> {
    const previous = this.recovery[slot] ?? Promise.resolve()
    const work = previous.then(() => this.recover<T>(slot, index, failedAt, send, attempt, stalled))
    this.recovery[slot] = work.then(() => {}, () => this.cancel())
    return work
  }

  private async recover<T>(slot: number, index: number, failedAt: number, send: () => Promise<T>,
    first: number, stalled: number): Promise<T> {
    let verified = this.verified()
    // The desktop retry intervals are 2s, 5s, then 10s. Count time spent
    // waiting behind another range towards the first interval.
    for (let attempt = first; attempt < Math.min(64, this.item.retryLimit); attempt++) {
      if (this.stopped) throw new Error('cancelled')
      const elapsed = Math.max(0, Date.now() - failedAt)
      const delay = attempt === 0 ? Math.max(0, 2000 - elapsed) : attempt === 1 ? 5000 : 10000
      await this.wait(delay + (Math.abs(index) % 17) * 17)
      if (this.stopped) throw new Error('cancelled')
      this.item.retries++
      try {
        return await send()
      } catch (err) {
        const reason = (err as Error).message
        if (reason !== 'transient' && reason !== 'wrong-interval') throw err as Error
        const current = this.verified()
        stalled = current > verified ? 0 : stalled + 1
        verified = current
        if (stalled >= 2 || attempt + 1 >= Math.min(64, this.item.retryLimit)) break
        // Only move to slot zero. A failed transport in a repair lane
        // must not keep its own stream of retries or reset the budget.
        if (slot !== 0 && reason === 'transient') return this.enqueue<T>(0, index, send, attempt + 1, stalled)
      }
    }
    throw new Error('transient')
  }
}

// A fast, checked interval can cover several checkpoint slots.
export const MAX_STREAM_SPAN: number = 1024 * 1024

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
    if (!Number.isSafeInteger(size) || size < 1 || size > MAX_STREAM_SPAN) throw new Error('invalid')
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

  private static wanted(range: WaitingRange, offsets: number[]): boolean {
    return offsets.some((byte: number) => byte >= range.offset && byte < range.offset + range.size)
  }

  static admit(): void {
    // Skip owners at their own cap, but let free bytes accumulate for the
    // first eligible request. Otherwise a busy 128 KiB stream can claim
    // every release before a waiting 256 KiB request ever fits.
    const budget = 64 * 1024 * 1024
    while (Slots.queue.length && Slots.used < 512 && Slots.bytes < budget) {
      const index = Slots.queue.findIndex((w: WaitingRange) =>
        (Slots.live.get(w.owner) ?? 0) < w.owner.limit())
      if (index < 0) return
      const first = Slots.queue[index]
      const needed = first.owner.needed?.()
      let choice = index
      if (needed?.length && !Slots.wanted(first, needed)) {
        const preferred = Slots.queue.findIndex((w: WaitingRange) => w.owner === first.owner &&
          Slots.wanted(w, needed))
        if (preferred >= 0) choice = preferred
      }
      // Only swap this owner's slots once the chosen offset can start.
      const next = Slots.queue[choice]
      if (Slots.bytes + next.size > budget) return
      if (choice !== index) Slots.queue[choice] = first
      Slots.queue.splice(index, 1)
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
  const authority = /^https?:\/\/([a-z0-9.-]{1,254}|\[[0-9a-f:]{2,39}\])(?::(\d{1,5}))?(?:[/?#]|$)/i.exec(source)
  if (!authority) return ''
  const host = authority[1].toLowerCase().replace(/\.$/, '')
  const secure = /^https:/i.test(source)
  const port = authority[2] ? Number(authority[2]) : secure ? 443 : 80
  if (!port || port > 65535 || host.length > 253) return ''
  if (host.startsWith('[')) {
    const sides = host.slice(1, -1).split('::')
    const groups = sides.filter((part: string) => part.length > 0).join(':').split(':')
    if (host !== '[::]' && (sides.length > 2 || (sides.length === 2 ? groups.length >= 8 : groups.length !== 8) ||
      !groups.every((group: string) => /^[0-9a-f]{1,4}$/.test(group)))) return ''
  } else if (!host.split('.').every((label: string) => /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return ''
  if (!secure) return 'http://' + host + ':' + port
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
  unavailable: string = 'pool-unavailable'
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
  onCancel?: () => void
  // A copy waiting behind another transfer must still own both accounts
  // at admission. Never start a queued read on a stale selection.
  authorizeCopy?: () => void
  needed?: () => number[]
  observation?: RangeObservation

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
        this.pinned = await WifiAccess.acquire((reason: string) => { this.unavailable = reason })
        if (!this.pinned) return false
        // Pinning positively rechecks both Wi-Fi and cost. If the route
        // recovered since scheduling, don't retain its stale metered cap.
        if (this.meteredCap > 0) this.cap = this.maximum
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
      this.unavailable = 'pool-session'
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

  // A probe or the last block can be smaller than an error page. Capture
  // the refusal before the bounded reader cancels an oversized body.
  static watchCopy(source: string, request: rcp.Request, transfer: rcp.TransferConfiguration):
    (response?: rcp.Response) => string {
    if (RangePool.cooling(source)) throw new Error('rate-limit')
    let status = 0
    let fields: rcp.ResponseHeaders | undefined = undefined
    let delayed = false
    if (deviceInfo.sdkApiVersion >= 20) {
      const events: rcp.HttpEventsHandler = {
        onStatusCodeReceive: (code: number) => {
          status = code
          if (fields && !delayed) delayed = RangePool.observeDelay(source, code, fields)
        },
        onHeaderReceive: (incoming: rcp.ResponseHeaders) => {
          fields = incoming
          if (status && !delayed) delayed = RangePool.observeDelay(source, status, incoming)
        }
      }
      request.configuration = { transfer, tracing: { httpEventsHandler: events } }
    }
    return (response?: rcp.Response): string => {
      if (response) {
        status = response.statusCode
        if (!delayed) delayed = RangePool.observeDelay(source, status, response.headers)
      }
      if (delayed || status === 429) return 'rate-limit'
      if (expiredStatus(status)) return RangePool.cooling(source) ? 'rate-limit' : 'denied'
      return ''
    }
  }

  private static observeDelay(source: string, code: number, headers: rcp.ResponseHeaders): boolean {
    if (code !== 429 && code !== 503) return false
    try { return RangePool.defer(source, readField(headers, 'retry-after')) } catch { return false }
  }

  limited(): boolean { return this.rateLimited || RangePool.blocked(this.host) }

  private recordBusy(code: number, headers: rcp.ResponseHeaders): boolean {
    const delayed = RangePool.observeDelay(this.source, code, headers)
    if (delayed || code === 429) this.rateLimited = true
    return delayed
  }

  private checkStatus(code: number): void {
    if (code === 429 || (code === 503 && this.rateLimited)) {
      this.rateLimited = true
      throw new Error('limited')
    }
    if (expiredStatus(code)) throw new Error(this.limited() ? 'limited' : 'denied')
    if (code === 408 || code >= 500) throw new Error('transient')
    if (code === 200) throw new Error('range-ignored')
    if (code !== 206) throw new Error('invalid')
  }

  // An interrupted body is retryable only when the headers already received
  // do not contradict the requested object and interval. Never commit here.
  private checkInterval(headers: rcp.ResponseHeaders, piece: ByteSlice, total: number, validator: string): void {
    const range = readField(headers, 'content-range')
    const size = piece.last - piece.first + 1
    const length = /\/(\d+)$/.exec(range)
    if (total && length && Number(length[1]) !== total) throw new Error('version-changed')
    if (validator) {
      const tag = readField(headers, 'etag')
      const identity = this.observation?.version(tag, readField(headers, 'last-modified'), readField(headers, 'date')) ?? tag
      if (identity !== validator) throw new Error('version-changed')
    }
    const coding = readField(headers, 'content-encoding')
    const declared = readField(headers, 'content-length')
    if ((coding && coding.toLowerCase() !== 'identity') || (total && !validResponse(range, size, piece, total)) ||
      (declared && (!/^\d+$/.test(declared) || Number(declared) !== size))) throw new Error('invalid')
  }

  private matches(headers: rcp.ResponseHeaders, piece: ByteSlice, total: number, validator: string): boolean {
    if (!validator) return false
    try {
      this.checkInterval(headers, piece, total, validator)
      return true
    } catch { return false }
  }

  async get(piece: ByteSlice, validator: string, progress: (count: number) => void,
    consume: (reply: RangeReply) => Promise<void>, expectedSize: number = 0): Promise<void> {
    const size = piece.last - piece.first + 1
    if (this.stopped) throw new Error('cancelled')
    if (this.limited()) throw new Error('limited')
    await Slots.take(this, size, piece.first)
    try {
      const session = this.session
      if (!session || this.stopped) throw new Error('cancelled')
      if (this.limited()) throw new Error('limited')
      this.checkBinding()
      this.authorizeCopy?.()
      const headers = rangeHeaders(this.original, validator)
      headers['Range'] = 'bytes=' + piece.first + '-' + piece.last
      const request = new rcp.Request(this.source, 'GET', headers)
      let status = 0
      let delayed = false
      let incoming: rcp.ResponseHeaders | undefined = undefined
      const observe = this.observation
      let receiving = false
      if (deviceInfo.sdkApiVersion >= 20) {
        // Stop admitting other jobs on receipt of the headers, even while
        // a slow error body is still being read. Count a delta only once.
        const events: rcp.HttpEventsHandler = {
          onStatusCodeReceive: (value: number) => {
            status = value
            if (value === 429) this.rateLimited = true
            if (incoming && !delayed) delayed = this.recordBusy(status, incoming)
          },
          onHeaderReceive: (fields: rcp.ResponseHeaders) => {
            incoming = fields
            if (status && !delayed) delayed = this.recordBusy(status, fields)
          }
        }
        request.configuration = { transfer: this.transfer,
          tracing: { httpEventsHandler: events, collectTimeInfo: !!observe && piece.first > 0 } }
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
        if (observe && !receiving && part.byteLength > 0 && piece.first > 0 && status === 206 &&
          incoming && this.matches(incoming, piece, expectedSize, validator)) {
          receiving = true
          observe.payload(1)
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
        if (piece.first === 0) observe?.probe(status)
        // An error page may be larger than the probe. Preserve a known
        // refusal even when we cancelled the response to bound its size.
        if (status) this.checkStatus(status)
        if (status === 206 && incoming) this.checkInterval(incoming, piece, expectedSize, validator)
        if (overflow) throw new Error('invalid')
        throw new Error('transient')
      } finally {
        if (receiving) observe?.payload(-1)
        this.activity(-1)
      }
      if (this.stopped) throw new Error('cancelled')
      const code = response.statusCode
      if (piece.first === 0) observe?.probe(code, response.httpVersion)
      if (!delayed) this.recordBusy(code, response.headers)
      this.checkStatus(code)
      const range = readField(response.headers, 'content-range')
      const total = /\/(\d+)$/.exec(range)
      if (expectedSize && total && Number(total[1]) !== expectedSize) throw new Error('version-changed')
      const h = response.headers
      if (overflow || length !== size) {
        if (status === 206 && incoming && incoming !== h) this.checkInterval(incoming, piece, expectedSize, validator)
        this.checkInterval(h, piece, expectedSize, validator)
        throw new Error(overflow ? 'invalid' : 'transient')
      }
      let type = ''
      if (this.authorizeCopy) {
        this.authorizeCopy()
        const declared = readField(h, 'content-length')
        if (declared && (!/^\d+$/.test(declared) || Number(declared) !== size)) throw new Error('version-changed')
        type = readField(h, 'content-type').split(';')[0].trim().toLowerCase()
      }
      await consume({ bytes: buffer, status: code, range, tag: readField(h, 'etag'), type,
        encoding: readField(h, 'content-encoding'), modified: readField(h, 'last-modified'), date: readField(h, 'date') })
      if (observe && piece.first > 0 && !this.stopped) {
        // RCP times are cumulative from request start. Count a positive TLS
        // stage, not the number of physical sockets. Timings are optional.
        try {
          const times = response.timeInfo
          if (times && Number.isFinite(times.connectTimeMs) && times.connectTimeMs >= 0 &&
            Number.isFinite(times.tlsHandshakeTimeMs) && times.tlsHandshakeTimeMs >= times.connectTimeMs) {
            observe.timing(times.tlsHandshakeTimeMs > times.connectTimeMs)
          }
        } catch {}
      }
    } finally { Slots.release(this, size) }
  }

  cancel(): void {
    this.stopped = true
    this.onCancel?.()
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
