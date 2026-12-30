// The relay owns one private cache descriptor. A range can go straight to
// its final offset only after an exact response for the same representation.
import { DriveSource } from '../Files'
import { Pan115Ticket } from '../../transfers/Pan115Ticket'
import { RangePool, RangeReply, RangeRetries } from '../../transfers/RangePool'
import { ByteSlice, Download, lanesFor, validResponse } from '../../transfers/TransferModel'
import { WifiAccess } from '../../transfers/WifiAccess'
import { checkCopyContent, checkCopyTarget } from './CopyPolicy'

const PROBE = 8192

export interface CopySink {
  check: () => void
  first: (bytes: ArrayBuffer, version: string) => void
  write: (offset: number, bytes: ArrayBuffer) => Promise<void>
}

export class CopyRanges {
  private readonly pool: RangePool
  private readonly ticket?: Pan115Ticket
  private readonly retry: RangeRetries
  private readonly maximum: number
  private readonly name: string
  private readonly bytes: number
  private readonly sink: CopySink
  private stopped: boolean = false
  private failed?: Error
  private version: string = ''
  private done: number = 0
  private next: number = PROBE
  private sequential: boolean = false

  constructor(platform: string, fileName: string, bytes: number, source: DriveSource, wifi: boolean,
    configured: number, retries: number, sink: CopySink) {
    checkCopyTarget(platform, source.url, source.headers)
    if (source.fast || !Number.isSafeInteger(bytes) || bytes < 16 * 1024 * 1024 ||
      source.bytes !== undefined && source.bytes !== bytes) throw new Error('copy-changed')
    if (RangePool.cooling(source.url)) throw new Error('rate-limit')
    this.name = fileName
    this.bytes = bytes
    this.sink = sink
    if (platform === 'pan115') this.ticket = Pan115Ticket.from(source.url)
    const ticketMax = this.ticket?.limit ?? 512
    this.maximum = Math.min(lanesFor(platform, configured, true), ticketMax, 512)
    const metered = configured ? 0 : Math.min(this.maximum, lanesFor(platform, 0, false))
    const initial = metered && !WifiAccess.unmetered() ? metered : this.maximum
    this.pool = new RangePool(source.url, source.headers, wifi, initial, metered, () => {}, this.maximum)
    const budget = new Download()
    budget.retryLimit = retries
    this.retry = new RangeRetries(budget, () => this.done)
    this.pool.authorizeCopy = () => this.check()
    this.pool.onCancel = () => {
      this.retry.cancel()
      this.ticket?.cancel(this)
    }
  }

  cancel(): void {
    this.stopped = true
    this.pool.cancel()
  }

  private check(): void {
    if (this.pool.disconnected) throw new Error('copy-wifi')
    if (this.failed) throw this.failed
    if (this.stopped) throw new Error('stopped')
    this.sink.check()
  }

  private async receive(piece: ByteSlice, response: RangeReply): Promise<void> {
    this.check()
    if (response.status !== 206 || response.encoding && response.encoding.toLowerCase() !== 'identity' ||
      !validResponse(response.range, response.bytes.byteLength, piece, this.bytes)) throw new Error('copy-changed')
    checkCopyContent(this.name, response.type ?? '', response.bytes, piece.first === 0)
    if (piece.first === 0) {
      if (!/^"[!#-~]{1,254}"$/.test(response.tag)) {
        // Preserve the old sequential reader's Last-Modified path. No
        // bytes have been written and the parallel readers never started.
        if ((!response.tag || /^W\/"[!#-~]{1,254}"$/.test(response.tag)) &&
          /^[A-Za-z]{3}, \d\d [A-Za-z]{3} \d{4} \d\d:\d\d:\d\d GMT$/.test(response.modified)) {
          this.sequential = true
          return
        }
        throw new Error('copy-reply')
      }
      this.version = response.tag
      this.sink.first(response.bytes, this.version)
    } else if (!this.version || response.tag !== this.version) throw new Error('copy-changed')
    await this.sink.write(piece.first, response.bytes)
    this.done += response.bytes.byteLength
    this.check()
  }

  private async request(piece: ByteSlice): Promise<void> {
    let admitted = false
    try {
      this.check()
      if (this.ticket) {
        await this.ticket.take(this)
        admitted = true
        this.check()
      }
      await this.pool.get(piece, this.version, () => {},
        (response: RangeReply): Promise<void> => this.receive(piece, response), this.bytes)
    } finally {
      if (admitted) this.ticket?.release()
    }
  }

  private async worker(block: number): Promise<void> {
    try {
      while (!this.stopped && this.next < this.bytes) {
        this.check()
        const first = this.next
        this.next = Math.min(this.bytes, first + block)
        const piece = new ByteSlice(first, this.next - 1)
        await this.retry.request<void>(first, () => this.request(piece), this.maximum)
      }
    } catch (error) {
      if (!this.failed) {
        this.failed = error as Error
        this.cancel()
      }
    }
  }

  async transfer(): Promise<boolean> {
    try {
      this.check()
      if (this.maximum < 2 || !await this.pool.open()) {
        this.check()
        return false
      }
      await this.retry.request<void>(0, () => this.request(new ByteSlice(0, PROBE - 1)))
      this.check()
      if (this.sequential) return false
      const block = (this.maximum > 256 || this.bytes < 64 * 1024 * 1024 ? 128 : 256) * 1024
      const count = Math.min(this.maximum, Math.ceil((this.bytes - PROBE) / block))
      const workers: Promise<void>[] = []
      for (let i = 0; i < count && !this.stopped && this.next < this.bytes; i++) {
        if (i >= 16 && (i & (i - 1)) === 0) await new Promise<void>((done) => setTimeout(done, 220))
        if (!this.stopped) workers.push(this.worker(block))
      }
      // Workers absorb the first error and cancel siblings. Wait for all
      // outstanding writes before DriveCopy closes or reuses the descriptor.
      await Promise.all(workers)
      this.check()
      if (this.done !== this.bytes) throw new Error('copy-changed')
      return true
    } catch (error) {
      if (this.pool.disconnected) throw new Error('copy-wifi')
      const reason = (error as Error).message
      // A sibling may already have seen a 429 header while its error
      // body is still pending. Do not renew a concurrent 403 in that case.
      if (reason === 'limited' || this.pool.limited()) throw new Error('rate-limit')
      if (reason === 'version-changed') throw new Error('copy-changed')
      if (reason === 'range-ignored' || reason === 'invalid') throw new Error('copy-reply')
      throw error as Error
    } finally { await this.pool.close() }
  }
}
