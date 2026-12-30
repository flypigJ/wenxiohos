// AGPL-3.0-only. Adapted from lib/data/providers/pan123.dart.
// A 123 download node can reply with JSON instead of an HTTP redirect.
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { deviceInfo } from '@kit.BasicServicesKit'
import { publicAllowed, publicContent } from './ContentLinks'
import { DriveFile } from './Files'

const panPeekBytes = 8192
const panInvalid = '123 网盘未返回有效的原文件地址，请刷新后重试'

export function pan123Headers(): Record<string, string> {
  return { 'Referer': 'https://yun.123pan.cn/',
    'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
      '(KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36' }
}

export function pan123Original(url: string): boolean {
  if (!publicContent('pan123', url)) return false
  const decoded = decodeURIComponent(url)
  return !/^https:\/\/(?:user|login|passport|captcha|thumb|preview)\./i.test(decoded) &&
    !/[?&](?:auth-key|auth-value|loginuuid|sharekey|sharepwd|bearer)=/i.test(decoded)
}

function panHeader(headers: rcp.ResponseHeaders, key: string): string {
  if (!headers) return ''
  const names = Object.keys(headers).filter((name: string) => name.toLowerCase() === key)
  if (!names.length) return ''
  if (names.length > 1) throw new Error(panInvalid)
  const value = headers[names[0]]
  if (typeof value === 'string') return value.trim()
  if (Array.isArray(value) && value.length === 1) return value[0].trim()
  throw new Error(panInvalid)
}

function panHandoff(body: Uint8Array): string {
  try {
    const text = util.TextDecoder.create('utf-8').decodeToString(body)
    const reply = JSON.parse(text) as Record<string, Object>
    const data = reply['data'] as Record<string, Object>
    if ((reply['code'] === 0 || reply['code'] === '0') && reply['success'] !== false &&
      publicAllowed(reply) && publicAllowed(data) && typeof data['redirect_url'] === 'string') {
      const next = data['redirect_url'] as string
      if (next) return next
    }
  } catch {}
  throw new Error(panInvalid)
}

export class Pan123Content {
  private client?: rcp.Session
  private stopped: boolean = false

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch {}
  }

  async resolve(start: string, file: DriveFile): Promise<string> {
    if (file.folder || file.downloadBlocked) throw new Error(panInvalid)
    let url = start
    const seen = new Set<string>()
    for (let step = 0; step < 5; step++) {
      if (this.stopped) throw new Error('已停止')
      if (seen.has(url) || !pan123Original(url)) throw new Error(panInvalid)
      seen.add(url)
      const next = await this.peek(url, file)
      if (this.stopped) throw new Error('已停止')
      if (!next) return url
      url = next
    }
    throw new Error('123 下载地址跳转过多，请重新获取')
  }

  private async peek(url: string, file: DriveFile): Promise<string> {
    let status = 0
    let fields: rcp.ResponseHeaders = {}
    const events: rcp.HttpEventsHandler = {
      onHeaderReceive: (value: rcp.ResponseHeaders) => { fields = value }
    }
    if (deviceInfo.sdkApiVersion >= 20) events.onStatusCodeReceive = (value: number) => { status = value }
    // No account headers, shared cookie jar or automatic HTTP redirects.
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 5000, transferMs: 10000 } },
      tracing: { httpEventsHandler: events }
    } })
    this.client = client
    try {
      const headers = pan123Headers()
      headers['User-Agent'] = 'Dart/3.12 (dart:io)'
      headers['Range'] = 'bytes=0-' + (panPeekBytes - 1)
      headers['Accept-Encoding'] = 'identity'
      const request = new rcp.Request(url, 'GET', headers)
      const bytes = new Uint8Array(panPeekBytes)
      let size = 0
      request.destination = (chunk: ArrayBuffer): void => {
        if (this.stopped || size > panPeekBytes) return
        if (size + chunk.byteLength > panPeekBytes) {
          size += chunk.byteLength
          try { client.cancel(request) } catch {}
          return
        }
        bytes.set(new Uint8Array(chunk), size)
        size += chunk.byteLength
      }
      try {
        const reply = await client.fetch(request)
        status = reply.statusCode
        fields = reply.headers
      } catch {
        if (size <= panPeekBytes || !status) throw new Error(panInvalid)
      }
      if (this.stopped) throw new Error(panInvalid)
      if ([301, 302, 303, 307, 308].includes(status)) {
        const location = panHeader(fields, 'location')
        if (!location || size > panPeekBytes) throw new Error(panInvalid)
        return location
      }
      if (status !== 200 && status !== 206) throw new Error(panInvalid)
      const length = panHeader(fields, 'content-length')
      const encoding = panHeader(fields, 'content-encoding')
      const range = panHeader(fields, 'content-range')
      const type = panHeader(fields, 'content-type').split(';')[0].trim().toLowerCase()
      if ((encoding && encoding.toLowerCase() !== 'identity') || type === 'application/problem+json' ||
        (['text/html', 'application/xhtml+xml'].includes(type) && !/\.x?html?$/i.test(file.name))) throw new Error(panInvalid)
      const known = file.bytes > 0 && file.exactBytes !== false
      if (size > panPeekBytes) {
        // A node may ignore Range. Only an observed HTTP 200 with the exact
        // original length can survive cancelling the oversized probe.
        if (status === 200 && !range && known && size <= file.bytes && length === String(file.bytes) &&
          (type !== 'application/json' || /\.json$/i.test(file.name))) return ''
        throw new Error(panInvalid)
      }
      if (length && (!/^\d+$/.test(length) || Number(length) !== size)) throw new Error(panInvalid)
      if (status === 206) {
        const match = /^bytes 0-(\d+)\/(\d+)$/i.exec(range)
        if (!size || (range && (!match || Number(match[1]) + 1 !== size || Number(match[2]) < size ||
          (known && Number(match[2]) !== file.bytes)))) throw new Error(panInvalid)
        return ''
      }
      // An original JSON document may itself contain a redirect_url. Never
      // reinterpret a full-size file, an attachment or an ambiguous body.
      if (range) throw new Error(panInvalid)
      if (known && size === file.bytes) return ''
      const attachment = /^attachment(?:;|$)/i.test(panHeader(fields, 'content-disposition'))
      if (attachment || (!known && (!/[?&]auto_redirect=0(?:&|$)/i.test(url) || /\.json$/i.test(file.name)))) {
        if (known) throw new Error(panInvalid)
        return ''
      }
      return panHandoff(bytes.subarray(0, size))
    } catch {
      throw new Error(this.stopped ? '已停止' : panInvalid)
    } finally {
      this.client = undefined
      client.close()
    }
  }
}
