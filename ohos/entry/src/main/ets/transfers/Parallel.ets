import { fileIo as fs } from '@kit.CoreFileKit'
import { http } from '@kit.NetworkKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { RangePool, RangeRetries } from './RangePool'
import { Download, Phase, rangeTotal, sample, sliceAt, validResponse } from './TransferModel'

const CHUNK = 1024 * 1024 * 2

function field(res: http.HttpResponse, key: string): string {
  const headers = (res.header ?? {}) as Record<string, string>
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() === key) return String(headers[name]).trim()
  }
  return ''
}

// Only used on public links, without custom headers. A strong entity tag and
// exact byte ranges are mandatory to avoid mixing different versions of a file.
export class Parallel {
  private url: string
  private item: Download
  private tag: string = ''
  private bytes: number = 0
  private claimed: number = 0
  private finished: Set<number> = new Set<number>()
  private stopped: boolean = false
  private failed: boolean = false
  private retained: boolean = false
  private retry?: RangeRetries
  private clients: Set<http.HttpRequest> = new Set<http.HttpRequest>()
  private work: Promise<boolean> | undefined = undefined

  constructor(url: string, item: Download) {
    this.url = url
    this.item = item
  }

  private async fetch(first: number, last: number): Promise<http.HttpResponse> {
    if (!this.retry) throw new Error('cancelled')
    return this.retry.request<http.HttpResponse>(Math.floor(first / CHUNK), () => this.request(first, last))
  }

  private async request(first: number, last: number): Promise<http.HttpResponse> {
    if (this.stopped || this.failed) throw new Error('cancelled')
    if (RangePool.cooling(this.url)) throw new Error('limited')
    const client = http.createHttp()
    this.clients.add(client)
    try {
      const headers: Record<string, string> = { 'Range': 'bytes=' + first + '-' + last, 'Accept-Encoding': 'identity' }
      if (this.tag.length > 0) headers['If-Match'] = this.tag
      const res = await client.request(this.url, {
        method: http.RequestMethod.GET,
        header: headers,
        usingCache: false,
        maxLimit: CHUNK,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 10000,
        readTimeout: 20000
      })
      const code = res.responseCode
      if (last === 0) this.item.httpStatus = Number.isInteger(code) && code >= 100 && code < 600 ? code : 0
      if (code === 429 || code === 503) {
        const delayed = RangePool.defer(this.url, field(res, 'retry-after'))
        if (code === 429 || delayed) throw new Error('limited')
      }
      if (code === 408 || code >= 500) throw new Error('transient')
      const encoding = field(res, 'content-encoding').toLowerCase()
      if (res.responseCode !== 206 || encoding !== '' && encoding !== 'identity') throw new Error('无法分片')
      return res
    } catch (error) {
      // Only retry a transport timeout or an empty server reply. Certificate,
      // redirect and local failures require a different remedy.
      const code = (error as BusinessError).code
      if (code === 2300028 || code === 2300052) throw new Error('transient')
      throw error as Error
    } finally {
      if (this.clients.delete(client)) client.destroy()
    }
  }

  private async worker(fd: number): Promise<void> {
    try {
      while (!this.stopped && !this.failed && this.claimed * CHUNK < this.item.total) {
        const index = this.claimed++
        if (this.finished.has(index)) continue
        const piece = sliceAt(index, this.item.total, CHUNK)
        const res = await this.fetch(piece.first, piece.last)
        if (this.stopped || this.failed) return
        const buf = res.result as ArrayBuffer
        if (field(res, 'etag') !== this.tag ||
          !validResponse(field(res, 'content-range'), buf.byteLength, piece, this.item.total)) {
          throw new Error('分片校验失败')
        }
        if (await fs.write(fd, buf, { offset: piece.first }) !== buf.byteLength) throw new Error('写入失败')
        this.finished.add(index)
        this.bytes += buf.byteLength
        sample(this.item, this.bytes, Date.now())
      }
    } catch (error) { this.fail((error as Error).message) }
  }

  private fail(reason: string): void {
    if (this.stopped || this.failed) return
    this.failed = true
    if (reason === 'limited' || reason === 'transient' || RangePool.cooling(this.url)) {
      this.retained = true
      this.item.rangeReason = reason === 'limited' || RangePool.cooling(this.url) ? 'limited' : 'transient'
      this.item.detail = this.item.rangeReason === 'limited' ? '请稍后重试' : '传输中断，可继续下载'
    }
    this.cancel()
  }

  private async download(path: string): Promise<boolean> {
    try {
      if (!this.tag) {
        const probe = await this.fetch(0, 0)
        if (this.stopped) return false
        const tag = field(probe, 'etag')
        const total = rangeTotal(field(probe, 'content-range'), tag)
        if (total < 4 * CHUNK || (probe.result as ArrayBuffer).byteLength !== 1) return false
        this.tag = tag
        this.item.total = total
      }
      const file = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)
      try {
        const workers: Array<Promise<void>> = []
        for (let i = 0; i < 4; i++) workers.push(this.worker(file.fd))
        await Promise.all(workers)
        if (this.stopped || this.failed || this.bytes !== this.item.total) return false
        await fs.fsync(file.fd)
        return (await fs.stat(file.fd)).size === this.item.total
      } finally {
        await fs.close(file.fd)
      }
    } catch (error) {
      this.fail((error as Error).message)
      return false
    }
  }

  start(path: string): Promise<boolean> {
    this.claimed = 0
    this.failed = false
    this.stopped = false
    this.retained = false
    this.retry = new RangeRetries(this.item, () => this.bytes)
    this.item.transport = 'public'
    this.item.rangeReason = ''
    this.item.phase = Phase.Running
    this.item.sampleTime = 0
    this.work = this.download(path)
    return this.work
  }

  paused(): boolean {
    return this.stopped
  }

  preserve(): boolean { return this.retained }
  disconnected(): boolean { return false }

  private cancel(): void {
    this.retry?.cancel()
    this.clients.forEach((client: http.HttpRequest) => {
      try {
        client.destroy()
      } catch (_) {
        // Already closed.
      }
    })
    this.clients.clear()
  }

  async pause(): Promise<void> {
    this.stopped = true
    this.cancel()
    if (this.work) await this.work
  }
}
