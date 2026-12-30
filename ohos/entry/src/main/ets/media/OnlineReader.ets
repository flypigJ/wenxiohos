import { rcp } from '@kit.RemoteCommunicationKit'
import { MediaRefresh, MediaSourceTicket } from './MediaFormat'
import { RangePool } from '../transfers/RangePool'
import { Pan115Ticket } from '../transfers/Pan115Ticket'

export function privateSource(url: string, headers: Record<string, string>, cloud: boolean): boolean {
  return cloud || Object.keys(headers).length > 0 || /^https?:\/\/(?:[^\/?#]*@|.*[?#])/i.test(url)
}

export function previewError(reason: string): string {
  if (reason === 'archive') return '文件实际是压缩包，请下载后解压查看'
  if (reason === 'binary') return '文件包含二进制内容，无法作为文本预览'
  if (reason === 'encoding') return '无法识别文本编码，支持 UTF-8、UTF-16 和 GBK'
  if (reason === 'denied') return '无权读取文件或登录已过期，请返回网盘重新打开'
  if (reason === 'refresh') return '无法更新文件链接，请重试或返回网盘重新打开'
  if (reason === 'changed') return '文件已变化，请刷新目录后重新打开'
  if (reason === 'limit') return '文件超过在线预览上限，请下载后打开'
  if (reason === 'redirect') return '网盘返回了跳转地址，请刷新目录后重试'
  if (reason === 'range') return '该地址不支持分段播放，请下载后打开'
  if (reason === 'manifest') return '该网盘提供的是播放列表，请使用独立音视频文件'
  if (reason === 'office') return '此设备暂不支持预览该文档'
  return '无法读取文件，请检查网络和访问权限'
}

function field(headers: rcp.ResponseHeaders, name: string): string {
  let found: string | undefined = undefined
  for (const key of Object.keys(headers)) {
    if (key.toLowerCase() !== name) continue
    if (found !== undefined) throw new Error('changed')
    const raw = headers[key]
    const value = Array.isArray(raw) && raw.length === 1 ? raw[0] : raw
    if (typeof value !== 'string') throw new Error('changed')
    found = value.trim()
  }
  return found ?? ''
}

export interface MediaBlock {
  data: ArrayBuffer
  total: number
  type: string
  version: string
}

// Each reader is pinned to one URL and a snapshot of the provider's request
// headers. Neither the player nor a remote document can supply a different URL.
export class OnlineReader {
  private session: rcp.Session
  private readonly transfer: rcp.TransferConfiguration = {
    autoRedirect: false, timeout: { connectMs: 9000, transferMs: 45000 }
  }
  private source: string
  private authorization: Record<string, string> = {}
  private request?: rcp.Request
  private readonly ticket?: Pan115Ticket
  private readonly authorized?: () => boolean
  private stopped: boolean = false
  private generation: number = 0

  private static snapshot(url: string, headers: Record<string, string>, cloud: boolean): Record<string, string> {
    if (!/^https?:\/\/[^@\/?#\s\\]+(?:[/?#]|$)/i.test(url) || /[\s\\\x00-\x1f\x7f]/.test(url) ||
      ((cloud || Object.keys(headers).length > 0) && !/^https:\/\//i.test(url))) throw new Error('denied')
    const copy: Record<string, string> = {}
    for (const key of Object.keys(headers)) {
      if (!/^(?:user-agent|referer|origin|cookie|authorization|sec-ch-ua|accept|accept-language|x-[\w-]+)$/i.test(key)) continue
      if (typeof headers[key] !== 'string' || /[\r\n\x00]/.test(headers[key])) throw new Error('denied')
      copy[key] = headers[key]
    }
    return copy
  }

  static async renew(refresh: MediaRefresh, current: () => boolean, expected: number,
    register?: (cancel: () => void) => void): Promise<MediaSourceTicket> {
    if (!current()) throw new Error('cancelled')
    let next: MediaSourceTicket
    try {
      next = await refresh(current, register)
    } catch {
      // Provider errors can contain signed addresses or account information.
      throw new Error(current() ? 'refresh' : 'cancelled')
    }
    try {
      if (!current()) throw new Error('cancelled')
      if (!next || !next.headers || typeof next.url !== 'string') throw new Error('refresh')
      if (!Number.isSafeInteger(next.bytes) || next.bytes < 0 ||
        (expected > 0 && next.bytes !== expected)) throw new Error('changed')
      const ticket: MediaSourceTicket = { url: next.url, bytes: next.bytes, headers: OnlineReader.snapshot(next.url, next.headers, true) }
      if (next.release) ticket.release = next.release
      return ticket
    } catch (error) {
      next?.release?.()
      throw new Error((error as Error).message)
    }
  }

  constructor(url: string, headers: Record<string, string>, cloud: boolean, authorized?: () => boolean) {
    const fixed = privateSource(url, headers, cloud)
    this.authorization = OnlineReader.snapshot(url, headers, cloud)
    this.source = url.split('#')[0]
    // Both personal and shared 115 originals carry this fixed Referer.
    // Only count provider file reads, never arbitrary URLs containing c.
    if (cloud && Object.keys(this.authorization).some((key: string) =>
      key.toLowerCase() === 'referer' && this.authorization[key] === 'https://115.com/')) {
      this.ticket = Pan115Ticket.from(this.source)
      this.authorized = authorized
    }
    this.transfer.autoRedirect = !fixed
    this.session = rcp.createSession({ requestConfiguration: { transfer: this.transfer } })
  }

  cancel(): void {
    this.generation++
    this.ticket?.cancel(this)
    if (this.request) {
      try { this.session.cancel(this.request) } catch {}
      this.request = undefined
    }
  }

  close(): void {
    if (this.stopped) return
    this.stopped = true
    this.cancel()
    this.authorization = {}
    this.source = ''
    try { this.session.close() } catch {}
  }

  async read(cap: number, expected: number, offset: number = -1, version: string = '',
    purposeCopy: boolean = false): Promise<MediaBlock> {
    if (this.stopped) throw new Error('cancelled')
    if (!Number.isSafeInteger(cap) || cap < 1 || cap > 32 * 1024 * 1024 || !Number.isSafeInteger(offset) ||
      offset < -1 || !Number.isSafeInteger(expected) || expected < 0) throw new Error('limit')
    const range = offset >= 0
    if (!range && expected > cap) throw new Error('limit')
    if (range && expected && offset >= expected) throw new Error('range')
    this.cancel()
    const serial = this.generation
    const headers: Record<string, string> = { 'Accept-Encoding': 'identity' }
    for (const key of Object.keys(this.authorization)) headers[key] = this.authorization[key]
    const end = Math.min(offset + cap, expected || Number.MAX_SAFE_INTEGER) - 1
    if (range) headers['Range'] = 'bytes=' + offset + '-' + end
    if (range && version) headers['If-Range'] = version
    const request = new rcp.Request(this.source, 'GET', headers)
    const parts: ArrayBuffer[] = []
    let count = 0
    let excess = false
    request.destination = (part: ArrayBuffer): void => {
      if (excess || this.generation !== serial || !part.byteLength) return
      if (count + part.byteLength > cap) {
        excess = true
        try { this.session.cancel(request) } catch {}
        return
      }
      parts.push(part)
      count += part.byteLength
    }
    let response: rcp.Response
    let refusal: ((reply?: rcp.Response) => string) | undefined = undefined
    let admitted = false
    try {
      if (this.ticket) {
        await this.ticket.take(this)
        admitted = true
        if (this.generation !== serial || this.stopped || (this.authorized && !this.authorized())) {
          throw new Error('cancelled')
        }
      }
      this.request = request
      if (purposeCopy) refusal = RangePool.watchCopy(this.source, request, this.transfer)
      response = await this.session.fetch(request)
    } catch (error) {
      if (this.generation !== serial || this.request !== request) throw new Error('cancelled')
      if (purposeCopy && !refusal) throw error as Error
      const reason = refusal?.()
      if (reason) throw new Error(reason)
      if (excess) throw new Error(range ? 'range' : 'limit')
      throw new Error('network')
    } finally {
      if (admitted) this.ticket?.release()
      if (this.request === request) this.request = undefined
    }
    if (this.generation !== serial) throw new Error('cancelled')
    const code = response.statusCode
    const reason = refusal?.(response)
    if (reason) throw new Error(reason)
    if (code === 401 || code === 403) throw new Error('denied')
    if (code >= 300 && code < 400) throw new Error('redirect')
    if (code !== 200 && code !== 206) throw new Error('network')
    if (excess) throw new Error(range ? 'range' : 'limit')
    const h = response.headers
    const type = field(h, 'content-type').split(';')[0].toLowerCase().trim()
    const encoding = field(h, 'content-encoding').toLowerCase()
    const length = field(h, 'content-length')
    if (encoding && encoding !== 'identity') throw new Error('changed')
    if (length && Number(length) !== count) throw new Error('changed')
    const tag = field(h, 'etag')
    const modified = field(h, 'last-modified')
    const stamp = /^"[^"\r\n]{1,254}"$/.test(tag) ? tag :
      (/^[A-Za-z]{3}, \d\d [A-Za-z]{3} \d{4} \d\d:\d\d:\d\d GMT$/.test(modified) ? modified : '')
    if (version && stamp !== version) throw new Error('changed')
    let total = count
    if (code === 206) {
      const match = /^bytes (\d+)-(\d+)\/(\d+)$/i.exec(field(h, 'content-range'))
      if (!match || Number(match[1]) !== Math.max(0, offset) ||
        Number(match[2]) !== Number(match[1]) + count - 1) throw new Error('changed')
      total = Number(match[3])
      if (!Number.isSafeInteger(total) || total <= Number(match[2]) || !count ||
        (!range && total !== count) || (range && Number(match[2]) > end)) throw new Error('changed')
    } else if (offset > 0) throw new Error('range')
    if (expected > 0 && expected !== total) throw new Error('changed')
    const data = new ArrayBuffer(count)
    const bytes = new Uint8Array(data)
    let pos = 0
    for (const part of parts) {
      bytes.set(new Uint8Array(part), pos)
      pos += part.byteLength
    }
    return { data, total, type, version: stamp }
  }
}
