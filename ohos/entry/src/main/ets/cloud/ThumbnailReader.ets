import { rcp } from '@kit.RemoteCommunicationKit'
import { image } from '@kit.ImageKit'
import { checkFor } from './AccountCookies'
import { thumbnailUrl } from './ContentLinks'

const LIMIT = 2 * 1024 * 1024
const API_PATH = /^\/1\/clouddrive\/file\/(?:thumbnail|preview|video\/thumbnail)$/

// Quark also uses public uc.cn image hosts. A suffix match alone must never
// authorize a cookie, even for another service in that same domain.
export function protectedThumbnail(value: string): string {
  const parts = /^https:\/\/(drive-pc\.quark\.cn|pc-api\.uc\.cn)(?::443)?(\/[^?#]*)(?:\?[^#]*)?$/i.exec(value)
  if (!parts || !API_PATH.test(parts[2])) return ''
  return parts[1].toLowerCase() === 'drive-pc.quark.cn' ? 'quark' : 'uc'
}

function approved(platform: string, url: string): boolean {
  if (!thumbnailUrl(platform, [url])) return false
  try {
    return !/[?&](?:__pus|__puus|__pugs|__puuid)=/i.test(decodeURIComponent(url))
  } catch { return false }
}

export function accountThumbnail(platform: string, url: string): boolean {
  return !!platform && protectedThumbnail(url) === platform && approved(platform, url)
}

function header(fields: rcp.ResponseHeaders, key: string): string {
  const names = Object.keys(fields).filter((name: string) => name.toLowerCase() === key)
  if (!names.length) return ''
  if (names.length !== 1) throw new Error('thumbnail')
  const value = fields[names[0]]
  if (typeof value === 'string') return value.trim()
  if (Array.isArray(value) && value.length === 1) return value[0].trim()
  throw new Error('thumbnail')
}

function lengthOf(fields: rcp.ResponseHeaders): number {
  const value = header(fields, 'content-length')
  if (!value) return -1
  if (!/^\d+$/.test(value) || Number(value) > LIMIT) throw new Error('thumbnail')
  return Number(value)
}

function redirect(platform: string, from: string, location: string): string {
  const sameHost = /^https:\/\/[a-z0-9.-]+(?::443)?/i.exec(from)?.[0] ?? ''
  const next = /^\/[^/]/.test(location) ? sameHost + location : location
  if (!approved(platform, next)) throw new Error('thumbnail')
  return next
}

function raster(type: string): boolean {
  return /^image\/(?:png|jpe?g|gif|webp|avif|heic|heif|bmp)$/i.test(type)
}

export class ThumbnailReader {
  private client?: rcp.Session
  private stopped: boolean = false

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch {}
  }

  async read(platform: string, value: string, cookie: string, current: () => boolean): Promise<ArrayBuffer> {
    const provider = checkFor(platform)
    if (!provider || !accountThumbnail(platform, value) || /[\x00-\x1f\x7f]/.test(cookie)) {
      throw new Error('thumbnail')
    }
    const visited = new Set<string>()
    let remaining = LIMIT
    let url = value
    for (let hop = 0; hop <= 5; hop++) {
      if (this.stopped || !current() || visited.has(url)) break
      visited.add(url)
      // Each hop gets its own cookie-free transport. A CDN redirect cannot
      // re-enable authorization by returning to the original host.
      const headers: Record<string, string> = { 'User-Agent': 'Mozilla/5.0', 'Referer': provider.web + '/' }
      if (hop === 0 && cookie) headers['Cookie'] = cookie
      const request = new rcp.Request(url, 'GET', headers)
      const chunks: ArrayBuffer[] = []
      let length = 0
      const budget = remaining
      const events: rcp.HttpEventsHandler = {
        onHeaderReceive: (fields: rcp.ResponseHeaders) => {
          try { if (lengthOf(fields) > budget) this.cancel() } catch { this.cancel() }
        }
      }
      request.destination = (part: ArrayBuffer): void => {
        if (this.stopped || !part.byteLength) return
        if (part.byteLength > remaining || chunks.length >= 4096 || !current()) { this.cancel(); return }
        remaining -= part.byteLength
        length += part.byteLength
        chunks.push(part)
      }
      const client = rcp.createSession({ requestConfiguration: {
        transfer: { autoRedirect: false, timeout: { connectMs: 5000, transferMs: 12000 } },
        tracing: { httpEventsHandler: events }
      } })
      this.client = client
      try {
        const response = await client.fetch(request)
        if (this.stopped || !current()) break
        const fields = response.headers
        const code = response.statusCode
        if ([301, 302, 303, 307, 308].includes(code)) {
          url = redirect(platform, url, header(fields, 'location'))
          continue
        }
        if (!length || (code !== 200 && code !== 206)) break
        const reported = lengthOf(fields)
        const type = header(fields, 'content-type').split(';')[0].trim().toLowerCase()
        const range = header(fields, 'content-range')
        if ((reported >= 0 && reported !== length) || (type && type !== 'application/octet-stream' && !raster(type)) ||
          ((code === 206 || range) && range !== 'bytes 0-' + (length - 1) + '/' + length)) break
        if (chunks.length === 1) return chunks[0]
        const result = new ArrayBuffer(length)
        const output = new Uint8Array(result)
        let offset = 0
        for (const chunk of chunks) {
          output.set(new Uint8Array(chunk), offset)
          offset += chunk.byteLength
        }
        return result
      } finally {
        this.client = undefined
        try { client.close() } catch {}
      }
    }
    throw new Error('thumbnail')
  }
}

export async function decodeThumbnail(data: ArrayBuffer): Promise<image.PixelMap> {
  const source = image.createImageSource(data)
  try {
    const info = await source.getImageInfo()
    const width = info.size.width
    const height = info.size.height
    if (!raster(info.mimeType) || width <= 0 || height <= 0 || width > 4096 || height > 4096 ||
      width * height > 8388608) throw new Error('thumbnail')
    const scale = Math.min(1, 288 / Math.max(width, height))
    return await source.createPixelMap({ desiredSize: {
      width: Math.max(1, Math.round(width * scale)), height: Math.max(1, Math.round(height * scale))
    } })
  } finally { await source.release() }
}
