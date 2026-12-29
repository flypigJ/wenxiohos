import { deviceInfo } from '@kit.BasicServicesKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { ByteSlice } from './TransferModel'
import { WifiAccess } from './WifiAccess'

export interface RangeReply {
  bytes: ArrayBuffer
  status: number
  range: string
  tag: string
  modified: string
  encoding: string
}

// Bound memory and live connections globally, including concurrent folder jobs.
// Waiters from other files take turns as connections are released.
interface WaitingRange {
  owner: RangePool
  size: number
  ready: () => void
  cancel: () => void
}

class Slots {
  private static used: number = 0
  private static bytes: number = 0
  private static queue: WaitingRange[] = []

  static async take(owner: RangePool, size: number): Promise<void> {
    if (!Number.isSafeInteger(size) || size < 1 || size > 256 * 1024) throw new Error('invalid')
    await new Promise<void>((resolve, reject) => {
      Slots.queue.push({ owner, size, ready: resolve, cancel: () => reject(new Error('cancelled')) })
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

  private static admit(): void {
    // A 512-lane Quark task uses 128 KiB blocks. Concurrent 256 KiB
    // workers count twice, including buffers still being written to disk.
    while (Slots.queue.length && Slots.used < 512 && Slots.bytes + Slots.queue[0].size <= 64 * 1024 * 1024) {
      const next = Slots.queue.shift()
      if (!next) return
      Slots.bytes += next.size
      Slots.used++
      next.ready()
    }
  }

  static release(size: number): void {
    Slots.bytes -= size
    Slots.used--
    Slots.admit()
  }
}

function readField(headers: rcp.ResponseHeaders, key: string): string {
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() !== key) continue
    const value = headers[name]
    if (typeof value === 'string') return value.trim()
    if (Array.isArray(value) && value.length === 1) return value[0].trim()
  }
  return ''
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
  private rateLimited: boolean = false
  disconnected: boolean = false

  constructor(source: string, headers: Record<string, string>, wifi: boolean, cap: number) {
    this.source = source
    this.original = headers
    this.wifi = wifi
    this.cap = cap
  }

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
      }
      if (this.stopped) return false
      const transfer: rcp.TransferConfiguration = {
        autoRedirect: false, timeout: { connectMs: 10000, transferMs: 60000 }
      }
      // Independent HTTP/1.1 streams match the desktop client's range transport.
      if (deviceInfo.sdkApiVersion >= 26) transfer.httpVersionSelectCallback = () => '1.1'
      this.session = rcp.createSession({
        connectionConfiguration: { maxConnectionsPerHost: this.cap, maxTotalConnections: this.cap },
        requestConfiguration: { transfer }
      })
      return true
    } catch { return false }
  }

  async get(piece: ByteSlice, validator: string, progress: (count: number) => void,
    consume: (reply: RangeReply) => Promise<void>): Promise<void> {
    const size = piece.last - piece.first + 1
    if (this.stopped || this.rateLimited) throw new Error('cancelled')
    await Slots.take(this, size)
    try {
      const session = this.session
      if (!session || this.stopped || this.rateLimited) throw new Error('cancelled')
      const headers: Record<string, string> = {}
      for (const name of Object.keys(this.original)) headers[name] = this.original[name]
      headers['Accept-Encoding'] = 'identity'
      headers['Range'] = 'bytes=' + piece.first + '-' + piece.last
      if (validator) headers['If-Range'] = validator
      const request = new rcp.Request(this.source, 'GET', headers)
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
      try {
        response = await session.fetch(request)
      } catch {
        if (overflow) throw new Error('invalid')
        throw new Error(this.stopped ? 'cancelled' : 'transient')
      }
      if (this.stopped) throw new Error('cancelled')
      const code = response.statusCode
      if (code === 429) {
        this.rateLimited = true
        throw new Error('limited')
      }
      if (code === 401 || code === 403) throw new Error('denied')
    if (code === 408 || code >= 500) throw new Error('transient')
      if (code !== 206 || overflow) throw new Error('invalid')
      if (length !== size) throw new Error('transient')
      const h = response.headers
      await consume({ bytes: buffer, status: code, range: readField(h, 'content-range'), tag: readField(h, 'etag'),
        encoding: readField(h, 'content-encoding'), modified: readField(h, 'last-modified') })
    } finally { Slots.release(size) }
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
