// AGPL-3.0-only. Official short-link routing from lib/data/providers/wopan.dart.
// A short code is not a share ID. Resolve it without account or share cookies.
import { rcp } from '@kit.RemoteCommunicationKit'

const woRouteError = '联通分享短链接无法解析，请使用官方完整分享地址'
const woAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'

interface WoLocation {
  shareId: string
  shareCode: string
  clientId: string
}

interface WoHop extends WoLocation {
  address: string
}

function woParameter(value: string): string {
  try {
    const decoded = decodeURIComponent(value)
    if (!/[\x00-\x1f\x7f\\]/.test(decoded)) return decoded
  } catch {}
  throw new Error(woRouteError)
}

function woRoute(raw: string, code: string): WoHop {
  if (!raw || raw.length > 4096 || /[\s\x00-\x1f\x7f\\]/.test(raw)) throw new Error(woRouteError)
  const match = /^(https?):\/\/(pan\.wo\.cn|panservice\.mail\.wo\.cn)(?::(\d+))?(\/[^?#]*)?(?:\?([^#]*))?(?:#([^#]*))?$/i.exec(raw)
  if (!match || match[3] && match[3] !== (match[1].toLowerCase() === 'https' ? '443' : '80')) {
    throw new Error(woRouteError)
  }
  const path = match[4] || '/'
  const search = match[5] ?? ''
  const fragment = match[6] ?? ''
  if (!/^\/[a-zA-Z0-9_./-]*$/.test(path) || path.includes('//') || /(?:^|\/)\.{1,2}(?:\/|$)/.test(path) ||
    /^(?:\/\/|[a-z][a-z0-9+.-]*:)/i.test(woParameter(fragment).trimStart())) throw new Error(woRouteError)
  const fields = new Map<string, string>()
  const query = fragment.includes('?') ? fragment.slice(fragment.indexOf('?') + 1) :
    fragment.startsWith('/') ? '' : fragment
  for (const source of [search, query]) {
    for (const pair of source.split('&')) {
      if (!pair) continue
      const at = pair.indexOf('=')
      const key = woParameter(at < 0 ? pair : pair.slice(0, at)).toLowerCase()
      const value = woParameter(at < 0 ? '' : pair.slice(at + 1))
      if (/^(?:authorization|cookie|access_?token|refresh_?token|session|password|ticket|x-yp-access-token)$/.test(key)) {
        throw new Error(woRouteError)
      }
      const name = key === 'surl' ? 'shareid' : key
      if (!['shareid', 'sharecode', 'clientid'].includes(name)) continue
      if (fields.has(name) && fields.get(name) !== value) throw new Error(woRouteError)
      fields.set(name, value)
    }
  }
  const shareId = fields.get('shareid') ?? ''
  const shareCode = code || fields.get('sharecode') || ''
  const client = fields.get('clientid') ?? ''
  if (fields.has('shareid') && !/^[a-zA-Z0-9_-]{1,200}$/.test(shareId) || !/^[a-zA-Z0-9_-]{0,32}$/.test(shareCode)) {
    throw new Error(woRouteError)
  }
  if (!shareId && !/^\/s\/[a-zA-Z0-9_-]{1,200}\/?$/.test(path)) throw new Error(woRouteError)
  return { shareId, shareCode, clientId: /^\d{10}$/.test(client) ? client : '1001000021',
    address: 'https://panservice.mail.wo.cn' + path + (search ? '?' + search : '') }
}

function woRedirect(address: string, location: string): string {
  if (!location || /[\s\x00-\x1f\x7f\\]/.test(location)) throw new Error(woRouteError)
  if (/^https?:\/\//i.test(location)) return location
  if (location.startsWith('//')) return 'https:' + location
  if (location.startsWith('/')) return 'https://panservice.mail.wo.cn' + location
  if (location.startsWith('#')) return address + location
  const path = address.split('?')[0]
  if (location.startsWith('?')) return path + location
  return path.substring(0, path.lastIndexOf('/') + 1) + location
}

export class WopanShare {
  private readonly address: string
  private readonly code: string
  private found?: WoLocation
  private client?: rcp.Session
  private stopped: boolean = false

  constructor(address: string, code: string) {
    this.address = address
    this.code = code
  }

  fork(): WopanShare {
    const copy = new WopanShare(this.address, this.code)
    copy.found = this.found
    return copy
  }

  cancel(): void {
    if (this.stopped) return
    this.stopped = true
    this.found = undefined
    try { this.client?.cancel() } catch {}
  }

  async location(): Promise<WoLocation> {
    if (this.stopped) throw new Error('已停止')
    if (this.found) return this.found
    const visited = new Set<string>()
    let url = this.address
    let pass = this.code
    for (let hop = 0; hop < 6; hop++) {
      const route = woRoute(url, pass)
      if (route.shareId) {
        this.found = { shareId: route.shareId, shareCode: route.shareCode, clientId: route.clientId }
        return this.found
      }
      if (visited.has(route.address) || hop === 5) throw new Error(woRouteError)
      visited.add(route.address)
      pass = route.shareCode
      url = woRedirect(route.address, await this.redirect(route.address))
      if (this.stopped) throw new Error('已停止')
    }
    throw new Error(woRouteError)
  }

  private async redirect(url: string): Promise<string> {
    for (let attempt = 0; attempt < 3; attempt++) {
      if (this.stopped) throw new Error('已停止')
      const client = rcp.createSession({ requestConfiguration: {
        transfer: { autoRedirect: false, timeout: { connectMs: 4000, transferMs: 8000 } }
      } })
      this.client = client
      try {
        const request = new rcp.Request(url, 'GET', { 'User-Agent': woAgent })
        let count = 0
        request.destination = (part: ArrayBuffer): void => {
          count += part.byteLength
          if (count > 16384) {
            try { client.cancel(request) } catch {}
          }
        }
        let response: rcp.Response
        try { response = await client.fetch(request) }
        catch { throw new Error(this.stopped ? '已停止' : woRouteError) }
        if (this.stopped) throw new Error('已停止')
        const headers: rcp.ResponseHeaders = response.headers ?? {}
        const names = Object.keys(headers)
        if (count > 16384 || names.some((key: string) => /^(?:retry-after|www-authenticate)$/i.test(key))) break
        if ([502, 503, 504].includes(response.statusCode)) continue
        if (![301, 302, 303, 307, 308].includes(response.statusCode)) break
        const keys = names.filter((key: string) => key.toLowerCase() === 'location')
        if (keys.length !== 1) break
        const value = headers[keys[0]]
        if (typeof value === 'string') return value
        if (Array.isArray(value) && value.length === 1 && typeof value[0] === 'string') return value[0]
        break
      } finally {
        this.client = undefined
        client.close()
      }
    }
    throw new Error(woRouteError)
  }
}
