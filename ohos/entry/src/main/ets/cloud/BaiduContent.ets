// AGPL-3.0-only. Follows baidu.dart and baidu_local_preview.dart.
// All redirects are resolved here. The player and transfer agent receive a
// single checked HTTPS endpoint and must not forward credentials on redirect.
import { rcp } from '@kit.RemoteCommunicationKit'
import { baiduMedia } from './ContentLinks'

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
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() !== key) continue
    const raw = headers[name]
    if (Array.isArray(raw)) {
      if (raw.length !== 1) throw new Error('百度返回的文件信息不完整')
      return raw[0].trim()
    }
    if (typeof raw === 'string') return raw.trim()
  }
  return ''
}

export class BaiduContent {
  private client?: rcp.Session
  private stopped: boolean = false

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch {}
  }

  async resolve(start: string, bytes: number, headers: BaiduHeaders, name: string = '',
    check?: () => Promise<void>): Promise<string> {
    const valid = (url: string): boolean => check ? baiduOriginal(url) : baiduMedia(url)
    if (!valid(start) || this.stopped) throw new Error('百度未提供可信的下载地址')
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.client = client
    try {
      let url = start
      const seen = new Set<string>()
      for (let step = 0; step < 5; step++) {
        if (!valid(url) || seen.has(url)) throw new Error('百度返回的下载地址异常')
        if (check) await check()
        if (this.stopped) throw new Error('已停止')
        seen.add(url)
        const reply = await client.fetch(new rcp.Request(url, 'HEAD', headers))
        if (this.stopped) throw new Error('已停止')
        const status = reply.statusCode
        if ([301, 302, 303, 307, 308].includes(status)) {
          url = responseField(reply.headers, 'location')
          continue
        }
        if (status === 401) throw new Error('登录已过期，请重新登录')
        if (status === 429) throw new Error('请求过于频繁，请稍后重试')
        // Some object stores explicitly disallow HEAD. An unredirected GET
        // is safe for the same, already validated download endpoint.
        if (status === 405 || status === 501) return url
        if (status !== 200) throw new Error('百度未允许直接读取该文件')
        const length = responseField(reply.headers, 'content-length')
        if (length && (!/^\d+$/.test(length) || (bytes > 0 && Number(length) !== bytes))) {
          throw new Error('文件大小已变化，请刷新目录')
        }
        const mime = responseField(reply.headers, 'content-type').split(';')[0].trim().toLowerCase()
        if (check && ['text/html', 'application/xhtml+xml', 'application/json', 'application/problem+json'].includes(mime)) {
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
