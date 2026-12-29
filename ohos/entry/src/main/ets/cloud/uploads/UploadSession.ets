// AGPL-3.0-only. One foreground upload, one account snapshot and one parent.
// Only the API endpoints below can receive a cookie. The object store sees
// only a temporary per-request authorization issued by Quark or UC.
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { accountCookie } from '../AccountStore'
import { accountFields, checkFor } from '../AccountCookies'
import { Personal } from '../Personal'
import { DriveFile } from '../Files'
import { UploadFile, validParent } from './UploadFile'

export type UploadFields = Record<string, string>
export type UploadReply = Record<string, Object>
export interface UploadResponse {
  raw: string
  etag: string
  date: string
}

export function replyValue(data: UploadReply, key: string): string {
  const value = data[key]
  return typeof value === 'string' || typeof value === 'number' ? String(value) : ''
}

export function parseReply(raw: string, baidu: boolean = false): UploadReply {
  if (baidu) {
    raw = raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
      (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)
  }
  let reply: UploadReply
  try { reply = JSON.parse(raw) as UploadReply } catch { throw new Error('reply') }
  if (!reply || typeof reply !== 'object' || Array.isArray(reply)) throw new Error('reply')
  return reply
}

function header(headers: rcp.ResponseHeaders, key: string): string {
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() !== key) continue
    const value = headers[name]
    if (typeof value === 'string') return value.trim()
    if (Array.isArray(value) && value.length === 1) return value[0].trim()
    throw new Error('reply')
  }
  return ''
}

export function pcsOrigin(url: string): string {
  const match = /^https:\/\/([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.pcs\.baidu\.com)(?::443)?\/?$/i.exec(url)
  return match && !/[\s\\]/.test(url) ? 'https://' + match[1].toLowerCase() : ''
}

export function ossOrigin(endpoint: string, bucket: string): string {
  if (!/^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/.test(bucket) || /[\s\\]/.test(endpoint)) return ''
  const match = /^https:\/\/(?:([a-z0-9-]+)\.)?(oss-[a-z0-9-]+\.aliyuncs\.com)(?::443)?\/?$/.exec(endpoint)
  if (!match || (match[1] && match[1] !== bucket)) return ''
  return 'https://' + bucket + '.' + match[2]
}

export class UploadSession {
  readonly platform: string
  readonly parent: string
  readonly api: string
  private cookie: string
  private current: () => boolean
  private drive: Personal
  private client?: rcp.Session
  private stopped: boolean = false
  private changed: boolean = false
  private storage: string = ''
  private verifiedFolder?: Map<string, DriveFile[]>
  submitted: boolean = false

  constructor(platform: string, parent: string, cookie: string, current: () => boolean) {
    const check = checkFor(platform)
    if (!check || !cookie || accountFields(platform, cookie) !== cookie) throw new Error('login')
    this.platform = platform
    this.parent = parent
    this.api = check.origin
    this.cookie = cookie
    this.current = current
    this.drive = new Personal(platform, undefined, cookie)
  }

  check(): void {
    if (this.changed || !this.current()) throw new Error('account')
    if (this.stopped) throw new Error('cancel')
  }

  async checkAccount(): Promise<void> {
    this.check()
    let value = ''
    try { value = await accountCookie(this.api, this.cookie) } catch {}
    this.check()
    if (!value || value !== this.cookie) throw new Error('account')
  }

  close(changed: boolean = false): void {
    if (this.stopped) return
    this.stopped = true
    this.changed = changed
    this.cookie = ''
    this.storage = ''
    this.verifiedFolder = undefined
    this.drive.close()
    try { this.client?.cancel() } catch {}
  }

  bindStorage(origin: string): void {
    this.check()
    const baidu = this.platform === 'baidu'
    const expected = baidu ? pcsOrigin(origin) : ossOrigin(origin, origin.slice(8).split('.')[0])
    if (!expected || origin !== expected || (this.storage && this.storage !== origin)) throw new Error('host')
    this.storage = origin
  }

  private async list(): Promise<DriveFile[]> {
    await this.checkAccount()
    let entries: DriveFile[]
    try { entries = await this.drive.list(this.parent) } catch (err) {
      this.check()
      if (/登录已过期|请重新登录网盘/.test((err as Error).message)) throw new Error('login')
      throw new Error('list')
    }
    this.check()
    if (entries.some((row: DriveFile) => !row.id || !row.name)) throw new Error('list')
    return entries
  }

  private async matches(target: string): Promise<DriveFile[]> {
    const entries = await this.list()
    const name = target.normalize('NFC').toLowerCase()
    return entries.filter((row: DriveFile) => row.name.normalize('NFC').toLowerCase() === name)
  }

  async vacant(file: UploadFile): Promise<void> {
    if ((await this.matches(file.name)).length) throw new Error('duplicate')
    await file.unchanged()
  }

  private identity(row: DriveFile): string {
    return this.platform === 'baidu' ? row.grant ?? '' : row.id
  }

  async directory(name: string, previous: string): Promise<DriveFile> {
    let matches = await this.matches(name)
    if (!matches.length && !previous) {
      this.check()
      this.submitted = true
      await this.drive.writeName(this.parent, name)
      for (let trial = 0; trial < 4; trial++) {
        if (trial) await new Promise<void>((resolve) => setTimeout(resolve, 650))
        matches = await this.matches(name)
        if (matches.length) break
      }
    }
    if (matches.length !== 1 || !matches[0].folder || matches[0].name !== name) {
      throw new Error(previous ? 'replaced' : this.submitted ? 'receipt' : 'duplicate')
    }
    const item = matches[0]
    const key = this.identity(item)
    if (!key || !validParent(this.platform, item.id) || item.id === this.parent ||
      item.id === '0' || item.id === '/' || (previous && key !== previous)) throw new Error('replaced')
    await this.checkAccount()
    return item
  }

  async verifyCompleted(name: string, size: number, key: string): Promise<void> {
    this.check()
    // Only prior receipts share this snapshot. Preflight, commit and final
    // confirmation always obtain fresh listings from the selected account.
    if (!this.verifiedFolder) {
      const index = new Map<string, DriveFile[]>()
      for (const entry of await this.list()) {
        const folded = entry.name.normalize('NFC').toLowerCase()
        const existing = index.get(folded)
        if (existing) existing.push(entry)
        else index.set(folded, [entry])
      }
      this.verifiedFolder = index
    }
    const rows = this.verifiedFolder.get(name.normalize('NFC').toLowerCase()) ?? []
    if (rows.length !== 1 || rows[0].folder || rows[0].name !== name ||
      Number(rows[0].bytes) !== size || this.identity(rows[0]) !== key) throw new Error('replaced')
  }

  async confirm(file: UploadFile, id: string): Promise<string> {
    file.confirming()
    for (let trial = 0; trial < 4; trial++) {
      if (trial > 0) await new Promise<void>((resolve) => setTimeout(resolve, 650))
      const matches = await this.matches(file.name)
      if (!matches.length) continue
      const entry = matches[0]
      const remote = this.identity(entry)
      if (matches.length !== 1 || entry.folder || entry.name !== file.name || Number(entry.bytes) !== file.size ||
        !remote || (id && id !== remote)) throw new Error('receipt')
      await this.checkAccount()
      return remote
    }
    throw new Error('pending')
  }

  async send(method: rcp.HttpMethod, url: string, headers: UploadFields, body?: rcp.RequestContent,
    progress?: (ratio: number) => void): Promise<UploadResponse> {
    await this.checkAccount()
    const object = !!this.storage && url.startsWith(this.storage + '/')
    const pcs = this.platform === 'baidu' && url.startsWith('https://d.pcs.baidu.com/rest/2.0/pcs/file?')
    if (/[\s\\#]/.test(url) || (!url.startsWith(this.api) && !pcs && !object)) throw new Error('host')
    const requestHeaders: UploadFields = {}
    for (const key of Object.keys(headers)) {
      if (/^(?:cookie|host|proxy-authorization)$/i.test(key) || /[\r\n\x00]/.test(headers[key])) throw new Error('host')
      requestHeaders[key] = headers[key]
    }
    if (!object || this.platform === 'baidu') requestHeaders['Cookie'] = this.cookie
    else if (!requestHeaders['Authorization']) throw new Error('host')

    const session: rcp.Session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 10000, transferMs: object ? 180000 : 25000 } },
      tracing: { httpEventsHandler: {
        onUploadProgress: (total: number, sent: number) => {
          if (this.client === session && !this.stopped && this.current() && progress && total > 0 && sent >= 0) {
            progress(Math.min(1, sent / total))
          }
        }
      } }
    } })
    this.client = session
    try {
      const request = new rcp.Request(url, method, requestHeaders, body)
      let length = 0
      const chunks: ArrayBuffer[] = []
      request.destination = (chunk: ArrayBuffer): void => {
        if (length > 1024 * 1024 || this.stopped || !chunk.byteLength) return
        length += chunk.byteLength
        if (length <= 1024 * 1024) chunks.push(chunk)
        else {
          try { session.cancel(request) } catch {}
        }
      }
      let response: rcp.Response
      try { response = await session.fetch(request) } catch {
        this.check()
        throw new Error(length > 1024 * 1024 ? 'reply' : 'network')
      }
      this.check()
      if (length > 1024 * 1024) throw new Error('reply')
      const status = response.statusCode
      if (status === 401 && !object) throw new Error('login')
      if (status >= 300 && status < 400) throw new Error('host')
      if ([408, 429, 500, 502, 503, 504].includes(status)) throw new Error('network')
      if (status < 200 || status >= 300) throw new Error('refused')
      const data = new Uint8Array(length)
      let offset = 0
      for (const part of chunks) {
        data.set(new Uint8Array(part), offset)
        offset += part.byteLength
      }
      const raw = length ? util.TextDecoder.create('utf-8').decodeToString(data) : ''
      return { raw, etag: header(response.headers, 'etag'), date: header(response.headers, 'date') }
    } finally {
      this.client = undefined
      try { session.close() } catch {}
    }
  }
}
