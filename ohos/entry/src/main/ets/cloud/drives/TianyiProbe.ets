import { rcp } from '@kit.RemoteCommunicationKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { tianyiAddress, tianyiWebAgent } from './Tianyi'

const unverifiedOriginal = '天翼下载受文件大小限制，未确认视频原件'

function skyHeader(headers: rcp.ResponseHeaders, key: string): string {
  const names = Object.keys(headers).filter((name: string) => name.toLowerCase() === key)
  if (!names.length) return ''
  const raw = headers[names[0]]
  if (names.length === 1 && typeof raw === 'string' && raw.trim()) return raw.trim()
  if (names.length === 1 && Array.isArray(raw) && raw.length === 1 && typeof raw[0] === 'string' && raw[0].trim()) {
    return raw[0].trim()
  }
  throw new Error(unverifiedOriginal)
}

// The optional preview endpoint can point at a playlist or an error page.
// Never expose the account, follow a redirect or retain more than 512 bytes.
export class TianyiProbe {
  private client?: rcp.Session
  private stopped: boolean = false

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch {}
  }

  async check(url: string, expected: number): Promise<void> {
    if (this.stopped || !Number.isSafeInteger(expected) || expected <= 0 || tianyiAddress(url) !== url) {
      throw new Error(unverifiedOriginal)
    }
    const size = Math.min(expected, 512)
    const prefix = new Uint8Array(size)
    let count = 0
    let status = 0
    let fields: rcp.ResponseHeaders = {}
    const events: rcp.HttpEventsHandler = {
      onHeaderReceive: (raw: rcp.ResponseHeaders) => { fields = raw }
    }
    if (deviceInfo.sdkApiVersion >= 20) events.onStatusCodeReceive = (code: number) => { status = code }
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 12000 } },
      tracing: { httpEventsHandler: events }
    } })
    this.client = client
    try {
      const request = new rcp.Request(url, 'GET', { 'User-Agent': tianyiWebAgent,
        'Referer': 'https://cloud.189.cn/', 'Accept-Encoding': 'identity', 'Range': 'bytes=0-' + (size - 1) })
      request.destination = (part: ArrayBuffer): void => {
        if (this.stopped || count > size) return
        prefix.set(new Uint8Array(part, 0, Math.min(part.byteLength, size - count)), count)
        count += part.byteLength
        if (count > size) {
          try { client.cancel(request) } catch {}
        }
      }
      try {
        const response = await client.fetch(request)
        status = response.statusCode
        fields = response.headers
      } catch {
        // A server ignoring Range can still certify the whole size when the
        // SDK delivered HTTP 200 and response headers before our cancellation.
        if (count <= size || status !== 200) throw new Error(unverifiedOriginal)
      }
      const type = skyHeader(fields, 'content-type').split(';')[0].trim().toLowerCase()
      const encoding = skyHeader(fields, 'content-encoding').toLowerCase()
      const range = skyHeader(fields, 'content-range').toLowerCase()
      const length = skyHeader(fields, 'content-length')
      const partial = status === 206 && count === size && (!length || length === String(size)) &&
        range === 'bytes 0-' + (size - 1) + '/' + expected
      const whole = status === 200 && !range && length === String(expected) &&
        count <= expected && (count === expected || count > size)
      let text = ''
      for (let i = 0; i < prefix.length; i++) text += String.fromCharCode(prefix[i])
      if (this.stopped || (!partial && !whole) || (encoding && encoding !== 'identity') ||
        (type && !/^(?:video\/[\w.+-]+|(?:application|binary)\/(?:octet-stream|mp4|x-matroska))$/.test(type)) ||
        /mpegurl|dash\+xml/i.test(type) || /^(?:\xEF\xBB\xBF)?\s*(?:#EXTM3U|<|\{|\[)/i.test(text)) {
        throw new Error(unverifiedOriginal)
      }
    } finally {
      this.client = undefined
      client.close()
    }
  }
}
