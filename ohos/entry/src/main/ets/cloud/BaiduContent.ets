// AGPL-3.0-only. Follows baidu.dart and baidu_local_preview.dart.
// All redirects are resolved here. The player and transfer agent receive a
// single checked HTTPS endpoint and must not forward credentials on redirect.
import { rcp } from '@kit.RemoteCommunicationKit'
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit'
import { baiduMedia } from './ContentLinks'
import { DriveSource, exactLength } from './Files'

type BaiduHeaders = Record<string, string>

export const netdiskAgent = 'netdisk;13.15.4;AsterLink;android-android;13;JSbridge4.4.0;jointBridge;1.1.0;'

export function baiduHeaders(cookie: string): BaiduHeaders {
  const headers: BaiduHeaders = { 'Referer': 'https://pan.baidu.com/', 'User-Agent': netdiskAgent,
    'Accept-Encoding': 'identity', 'Content-Transfer-Encoding': 'binary' }
  const pairs = cookie.split(';').map((part: string) => part.trim()).filter((part: string) =>
    /^(?:BDUSS|BDUSS_BFESS|STOKEN|BDCLND)=[!-~]+$/.test(part))
  if (pairs.length) headers['Cookie'] = pairs.join('; ')
  return headers
}

export function baiduOriginal(url: string): boolean {
  if (!baiduMedia(url)) return false
  try {
    const decoded = decodeURIComponent(url).replace(/%[0-7][0-9a-f]/gi, (code: string) => decodeURIComponent(code))
    const path = decoded.split('?')[0]
    return !/^https:\/\/(?:thumb(?:nail)?|preview|captcha|passport)\./i.test(path) &&
      !/\/(?:s|share|preview|thumb(?:nail)?|captcha|verify|login|vcode|checkcode|passport|validate)(?:[/.]|$)/i.test(path) &&
      !/[\x00-\x1f\x7f\\]|[?&](?:authorization|cookie|bduss(?:_bfess)?|bdstoken|stoken|sekey|bdclnd|access_token|refresh_token|password|pwd|captcha|vcode|thumbnail|preview)=/i.test(decoded) &&
      !/[?&](?:method|action)=(?:preview|thumbnail|captcha|verify|login)(?:&|$)/i.test(decoded)
  } catch { return false }
}

function responseField(headers: rcp.ResponseHeaders, key: string): string {
  const keys = Object.keys(headers).filter((name: string) => name.toLowerCase() === key)
  if (!keys.length) return ''
  const raw = headers[keys[0]]
  if (keys.length === 1 && typeof raw === 'string') return raw.trim()
  if (keys.length === 1 && Array.isArray(raw) && raw.length === 1 && typeof raw[0] === 'string') return raw[0].trim()
  throw new Error('百度返回的文件信息不完整')
}

function baiduLocation(url: string, fields: rcp.ResponseHeaders): string {
  const next = responseField(fields, 'location')
  if (/^\/(?!\/)/.test(next)) return (url.match(/^https:\/\/[^/]+/i)?.[0] ?? '') + next
  if (next.startsWith('?')) return url.split('?')[0] + next
  return next
}

const baiduSample = 1024
const badVideo = '百度未返回有效的原始视频，请刷新后重试'
const badBaiduFile = '百度未返回有效的原文件，请刷新后重试'
const baiduThrottle = '请求过于频繁，请稍后重试'

interface BaiduReply {
  statusCode: number
  headers: rcp.ResponseHeaders
}

interface BaiduTrace {
  status: number
  headers?: rcp.ResponseHeaders
  ambiguous: boolean
}

interface BaiduProbe {
  reply: BaiduReply
  prefix: Uint8Array
  used: number
  fullLength?: number
}

function baiduPrefix(probe: BaiduProbe): string {
  let text = ''
  for (let i = 0; i < probe.used; i++) text += String.fromCharCode(probe.prefix[i])
  if (/^(?:\xff\xfe|\xfe\xff)/.test(text)) text = text.slice(2).replace(/\x00/g, '')
  return text.replace(/^(?:\xef\xbb\xbf)?\s*/, '')
}

function baiduProbeLength(probe: BaiduProbe, expected: number): number {
  if (probe.fullLength !== undefined && probe.fullLength === expected) return expected
  const status = probe.reply.statusCode
  const fields = probe.reply.headers
  const used = probe.used
  if ((status !== 200 && status !== 206) || !used || used > baiduSample) throw new Error(badBaiduFile)
  const encoding = responseField(fields, 'content-encoding').toLowerCase()
  const length = responseField(fields, 'content-length')
  if ((encoding && encoding !== 'identity') || (length && exactLength(length) !== used)) throw new Error(badBaiduFile)
  const range = responseField(fields, 'content-range')
  let total = used
  if (status === 206) {
    const match = /^bytes 0-(\d+)\/(\d+)$/i.exec(range)
    total = exactLength(match?.[2]) ?? 0
    if (!total || Number(match?.[1]) !== used - 1 || used !== Math.min(total, baiduSample)) throw new Error(badBaiduFile)
  } else if (range || !length) throw new Error(badBaiduFile)
  if (total !== expected) throw new Error('文件大小已变化，请刷新目录')
  return total
}

// A node may ignore Range. Only the complete, known original length and an
// unambiguous HTTP 200 can certify a deliberately interrupted response.
function checkedBaiduType(headers: rcp.ResponseHeaders, expected: number): string {
  const type = responseField(headers, 'content-type').toLowerCase()
  const mime = type.split(';')[0].trim()
  const encoding = responseField(headers, 'content-encoding').toLowerCase()
  const names = Object.keys(headers)
  const office = /^application\/vnd\.openxmlformats-officedocument\.(?:wordprocessingml\.document|spreadsheetml\.sheet|presentationml\.presentation)$/.test(mime)
  if (!Number.isSafeInteger(expected) || expected <= baiduSample ||
    responseField(headers, 'content-length') !== String(expected) ||
    (names.some((name: string) => name.toLowerCase() === 'content-encoding') && encoding !== 'identity') ||
    !/^[a-z0-9.+_-]+\/[a-z0-9.+_-]+$/.test(mime) || (!office && /html|json|xml|mpegurl/.test(mime)) ||
    names.some((name: string) =>
      /^(?:content-range|transfer-encoding|location|content-location|refresh|retry-after|www-authenticate)$/i.test(name))) {
    throw new Error(badBaiduFile)
  }
  return type
}

export class BaiduContent {
  private client?: rcp.Session
  private stopped: boolean = false

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch {}
  }

  private session(timeout: number, capture: boolean, trace: BaiduTrace): rcp.Session {
    const events: rcp.HttpEventsHandler = {}
    if (capture && deviceInfo.sdkApiVersion >= 20) {
      events.onStatusCodeReceive = (status: number) => {
        if (trace.status !== 0) trace.ambiguous = true
        trace.status = status
      }
      events.onHeaderReceive = (fields: rcp.ResponseHeaders) => {
        if (trace.headers) trace.ambiguous = true
        trace.headers = fields
      }
    }
    return rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: timeout } },
      tracing: { httpEventsHandler: events }
    } })
  }

  private async peek(client: rcp.Session, url: string, headers: BaiduHeaders, trace: BaiduTrace,
    expected: number): Promise<BaiduProbe> {
    trace.status = 0
    trace.headers = undefined
    trace.ambiguous = false
    const fields: BaiduHeaders = { 'Range': 'bytes=0-' + (baiduSample - 1) }
    for (const name of Object.keys(headers)) fields[name] = headers[name]
    const request = new rcp.Request(url, 'GET', fields)
    const prefix = new Uint8Array(baiduSample)
    let received = 0
    let interrupted = false
    let overflow = false
    request.destination = (chunk: ArrayBuffer): void => {
      if (this.stopped || !chunk.byteLength) return
      if (received < baiduSample) {
        prefix.set(new Uint8Array(chunk, 0, Math.min(chunk.byteLength, baiduSample - received)), received)
      }
      received += chunk.byteLength
      if (received > baiduSample && !overflow) {
        overflow = true
        try {
          client.cancel(request)
          interrupted = true
        } catch {
          try { client.cancel() } catch {}
        }
      }
    }
    let response: rcp.Response | undefined
    try { response = await client.fetch(request) } catch (error) {
      if (!interrupted || (error as BusinessError)?.code !== 1007900992) throw error as Error
    }
    if (this.stopped) throw new Error('已停止')
    // The video node can throttle independently of the metadata endpoint.
    // Preserve the batch stop reason even when its error page was truncated.
    if (response?.statusCode === 429 || trace.status === 429) throw new Error(baiduThrottle)
    if (received <= baiduSample && response) {
      return { reply: { statusCode: response.statusCode, headers: response.headers }, prefix, used: received }
    }
    const observed = trace.headers
    if (!interrupted || trace.ambiguous || trace.status !== 200 || !observed || received > expected) {
      throw new Error(badBaiduFile)
    }
    const type = checkedBaiduType(observed, expected)
    if (response && (response.statusCode !== 200 || received !== expected ||
      checkedBaiduType(response.headers, expected) !== type)) throw new Error(badBaiduFile)
    const result: BaiduProbe = { reply: { statusCode: 200, headers: observed }, prefix,
      used: baiduSample, fullLength: expected }
    const head = baiduPrefix(result)
    if (!head || /^(?:[<\[{]|HTTP\/|#EXTM3U)/i.test(head)) throw new Error(badBaiduFile)
    return result
  }

  async video(start: string, bytes: number, web: boolean, check: () => Promise<void>): Promise<DriveSource | undefined> {
    if (this.stopped || !baiduOriginal(start)) throw new Error(badVideo)
    const headers: BaiduHeaders = { 'User-Agent': web ? 'netdisk' :
      'com.android.chrome/131.0.6778.200 (Linux;Android 10) AndroidXMedia3/1.5.1', 'Accept-Encoding': 'identity' }
    const trace: BaiduTrace = { status: 0, ambiguous: false }
    const client = this.session(12000, true, trace)
    this.client = client
    try {
      const seen = new Set<string>()
      let url = start
      for (let step = 0; step <= 5; step++) {
        if (!baiduOriginal(url) || seen.has(url)) throw new Error('百度视频地址跳转异常')
        await check()
        if (this.stopped) throw new Error('已停止')
        seen.add(url)
        const probe = await this.peek(client, url, headers, trace, bytes)
        const reply = probe.reply
        if ([301, 302, 303, 307, 308].includes(reply.statusCode)) {
          url = baiduLocation(url, reply.headers)
          continue
        }
        if (![200, 206].includes(reply.statusCode) || !probe.used) throw new Error(badVideo)
        const type = responseField(reply.headers, 'content-type').split(';')[0].trim().toLowerCase()
        const head = baiduPrefix(probe)
        if (/html|json|xml/.test(type) || /^(?:[<\[{]|HTTP\/)/i.test(head)) throw new Error(badVideo)
        // A playlist can prompt another official VideoURL lookup, never a segment fetch.
        if (/mpegurl/.test(type) || /^#EXTM3U/i.test(head)) return undefined
        if (type && !type.startsWith('video/') && !['application/octet-stream', 'application/mp4',
          'application/x-matroska', 'binary/octet-stream'].includes(type)) throw new Error(badVideo)
        const size = baiduProbeLength(probe, bytes)
        return { url, headers, bytes: size }
      }
      throw new Error('百度视频地址跳转过多')
    } finally {
      this.client = undefined
      client.close()
    }
  }

  async resolve(start: string, bytes: number, headers: BaiduHeaders, name: string,
    check: () => Promise<void>, lengthKnown: boolean = bytes > 0, personal: boolean = false): Promise<string> {
    if (!baiduOriginal(start) || this.stopped) throw new Error('百度未提供可信的下载地址')
    const trace: BaiduTrace = { status: 0, ambiguous: false }
    const client = this.session(18000, personal && lengthKnown && bytes > baiduSample, trace)
    this.client = client
    try {
      let url = start
      const seen = new Set<string>()
      for (let step = 0; step < 5; step++) {
        if (!baiduOriginal(url) || seen.has(url)) throw new Error('百度返回的下载地址异常')
        await check()
        if (this.stopped) throw new Error('已停止')
        seen.add(url)
        // The signed PCS dispatcher serves GETs and may route HEAD differently.
        const dispatcher = /^https:\/\/(?:[a-z0-9.-]+\.)?(?:pcs\.baidu\.com|baidupcs\.com)(?::443)?\/(?:file\/|rest\/2\.0\/pcs\/file(?:\?|$))/i
        const probe = personal && bytes > 0 && dispatcher.test(url) ? await this.peek(client, url, headers, trace, bytes) : undefined
        const reply = probe ? probe.reply : await client.fetch(new rcp.Request(url, 'HEAD', headers))
        if (this.stopped) throw new Error('已停止')
        const status = reply.statusCode
        if ([301, 302, 303, 307, 308].includes(status)) {
          url = baiduLocation(url, reply.headers)
          continue
        }
        if (status === 401) throw new Error('登录已过期，请重新登录')
        if (status === 429) throw new Error(baiduThrottle)
        // Some object stores explicitly disallow HEAD. An unredirected GET
        // is safe for the same, already validated download endpoint.
        if (!probe && (status === 405 || status === 501)) return url
        if (status !== 200 && !(probe && status === 206)) throw new Error('百度未允许直接读取该文件')
        const length = probe ? String(baiduProbeLength(probe, bytes)) : responseField(reply.headers, 'content-length')
        if (length && (!/^\d+$/.test(length) || (lengthKnown && Number(length) !== bytes))) {
          throw new Error('文件大小已变化，请刷新目录')
        }
        const mime = responseField(reply.headers, 'content-type').split(';')[0].trim().toLowerCase()
        if (mime === 'application/problem+json') throw new Error('百度未返回原始文件')
        if (probe && !/\.(?:html?|xhtml|json)$/i.test(name) &&
          /^(?:<!doctype\s+html|<html\b|\{\s*"(?:errno|error_code|error|code)")/i.test(baiduPrefix(probe))) {
          throw new Error(badBaiduFile)
        }
        if (['text/html', 'application/xhtml+xml', 'application/json'].includes(mime)) {
          const expected = mime === 'application/json' ? /\.json$/i.test(name) : /\.(?:html?|xhtml)$/i.test(name)
          const attachment = /^attachment(?:;|$)/i.test(responseField(reply.headers, 'content-disposition'))
          if (!expected || !attachment || bytes <= 0 || Number(length) !== bytes) throw new Error('百度未返回原始文件')
        }
        return url
      }
      throw new Error('百度下载地址已失效，请刷新后重试')
    } finally {
      this.client = undefined
      client.close()
    }
  }
}
