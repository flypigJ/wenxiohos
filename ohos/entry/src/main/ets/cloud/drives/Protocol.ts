// Personal-drive operations are adapted from lib/data/providers. A folder
// listing is the login check. No account secrets enter a DriveFile.
import { DriveFile, fileTime } from '../Files'
import { checkShare, ShareOptions } from '../ShareCapabilities'
import { thumbnailUrl } from '../ContentLinks'

export type Json = Record<string, Object>
export type Fields = Record<string, string>

export interface Login {
  platform: string
  access: string
  device: string
  subject: string
  client: string
  cookie: boolean
  verification?: string
  quotaUser?: string
}

// Issued only after a fresh listing, for one explicitly confirmed save.
// Tokens and original share paths never enter history or the download queue.
export interface RestoreDetail {
  id: string
  folder?: boolean
  path?: string
  fsId?: string
  etag?: string
  s3?: string
  storage?: string
}

export interface RestoreRequest {
  platform: string
  shareId: string
  aliyunFast?: boolean
  parent: string
  ancestors: string[]
  items: DriveFile[]
  code: string
  token: string
  owner?: string
  destinationId?: string
  details?: RestoreDetail[]
}

export interface Call {
  method: string
  path: string
  headers: Fields
  body?: string
  location?: boolean
  uploadCreate?: boolean
  tianyiCookie?: string
  // Recheck a listing after the asynchronous account confirmation and before dispatch.
  beforeSend?: () => void
}

export interface Transport {
  send(call: Call): Promise<Json>
  probeTianyi?(url: string, bytes: number): Promise<void>
  close(): void
}

export function field(row: Json, names: string[]): string {
  for (const key of names) {
    const value = row[key]
    if (typeof value === 'number' || typeof value === 'string' && value.length) return String(value)
  }
  return ''
}

export function record(value: Object | undefined): Json {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('网盘响应格式异常')
  return value as Json
}

export function dataRows(value: Object | undefined): Json[] {
  if (!Array.isArray(value) || value.length > 5000) throw new Error('网盘没有返回有效文件列表')
  return (value as Object[]).map((v: Object) => record(v))
}

export function query(args: Fields): string {
  return Object.keys(args).map((k: string) => encodeURIComponent(k) + '=' + encodeURIComponent(args[k])).join('&')
}

export function idNumber(id: string): number {
  if (!/^\d+$/.test(id) || !Number.isSafeInteger(Number(id))) throw new Error('文件标识无效')
  return Number(id)
}

export interface Capacity {
  used: number
  total: number
}

export function capacityOf(used: string, total: string, unit: number = 1, extras: string[] = []): Capacity | undefined {
  const fields = [used, total].concat(extras)
  if (fields.some((v: string) => !/^\d+(?:\.\d+)?$/.test(v))) return undefined
  const bytes = Math.round(Number(used) * unit)
  const max = Math.round((Number(total) + extras.reduce((sum: number, v: string) => sum + Number(v), 0)) * unit)
  if (!Number.isSafeInteger(bytes) || !Number.isSafeInteger(max) || max <= 0) return undefined
  // A lapsed subscription may legitimately put an account above its current quota.
  return { used: bytes, total: max }
}

function nested(row: Json, name: string): Json {
  const value = row[name]
  return value && typeof value === 'object' && !Array.isArray(value) ? value as Json : {}
}

// Only the service's small preview variants may be loaded when scrolling.
// A full download link must never be used as a thumbnail.
export function thumbnail(platform: string, row: Json): string | undefined {
  const sources: string[] = []
  switch (platform) {
    case 'pan123': {
      const url = field(row, ['DownloadUrl'])
      if (/_\d{2}_\d{2}$/.test(url.split('?')[0]) || /[?&]trade_key=123pan-thumbnail(?:&|$)/.test(url)) {
        sources.push(url)
      }
      break
    }
    case 'tianyi': {
      const icon = nested(row, 'icon')
      sources.push(field(icon, ['largeUrl']), field(icon, ['smallUrl']))
      break
    }
    case 'weiyun':
      sources.push(field(nested(row, 'ext_info'), ['thumb_url']))
      break
    case 'c139': {
      const candidates = row['thumbnailUrls']
      if (Array.isArray(candidates)) {
        for (const candidate of (candidates as Json[]).slice(0, 12)) {
          if (!candidate || typeof candidate !== 'object') continue
          const url = field(candidate, ['url'])
          if (field(candidate, ['style']).toLowerCase() === 'small') sources.unshift(url)
          else sources.push(url)
        }
      }
      sources.push(field(row, ['midthumbnailURL', 'thumbnailURL', 'bigthumbnailURL']))
      break
    }
    default:
      sources.push(field(row, ['thumbnail', 'thumbnail_link', 'thumbnailUrl', 'thumbnailURL', 'thumbUrl', 'thumb_url']))
  }
  return sources.some((url: string) => url.length > 0) ? thumbnailUrl(platform, sources) : undefined
}

export class Listing {
  files: DriveFile[] = []
  private keys: Set<string> = new Set()
  private pages: Set<string> = new Set()

  add(id: string, name: string, folder: boolean, size: string, time: string = '', thumb?: string, exact: boolean = true): void {
    const key = (folder ? 'd:' : 'f:') + id
    if (!id || id === '0' || id === '.' || id === '..' || !name.trim() || /[\/\\\x00-\x1f]/.test(name) ||
      /[\x00-\x1f]/.test(id) || this.keys.has(key) || this.files.length >= 20000) {
      throw new Error('目录过大或内容有变，请刷新后重试')
    }
    this.keys.add(key)
    const bytes = Number(size)
    const item: DriveFile = { id, name, folder, download: '', modified: fileTime(time),
      bytes: !folder && Number.isSafeInteger(bytes) && bytes > 0 ? bytes : 0 }
    if (!folder && !exact) item.exactBytes = false
    if (!folder && thumb) item.thumbnail = thumb
    this.files.push(item)
  }

  next(cursor: string): void {
    if (!cursor || this.pages.has(cursor) || this.pages.size >= 500) throw new Error('网盘分页异常，请刷新')
    this.pages.add(cursor)
  }
}

export abstract class Adapter {
  protected login: Login
  protected http: Transport
  constructor(login: Login, http: Transport) {
    this.login = login
    this.http = http
  }
  close(): void { this.http.close() }
  // Empty keeps a successful login isolated from every older account.
  async identify(): Promise<string> { return '' }
  protected shareSelection(items: DriveFile[], pass: string, days: number, options?: ShareOptions): string[] {
    if (!this.login.access) throw new Error('请登录网盘后分享')
    checkShare(this.login.platform, items, pass, days, options)
    return items.map((item: DriveFile) => item.id)
  }
  async share(_items: DriveFile[], _pass: string, _days: number, _options?: ShareOptions): Promise<string> {
    throw new Error('此网盘暂不支持创建分享')
  }
  // Ordered destination ids when the service supplies them. Even an
  // acknowledged task must still be matched against the destination.
  async restore(_request: RestoreRequest, _destination: string): Promise<string[]> {
    throw new Error('此网盘不支持转存分享')
  }
  abstract capacity(): Promise<Capacity | undefined>
  abstract list(parent: string): Promise<DriveFile[]>
  abstract writeName(parent: string, name: string, target?: DriveFile, created?: (id: string) => void): Promise<void>
  abstract change(items: DriveFile[], destination?: string): Promise<void>
  abstract direct(item: DriveFile): Promise<string>
  downloadHeaders(_url: string): Fields { return {} }
}

export function checkLink(url: string): string {
  if (!/^https:\/\/[a-z0-9.-]+(?::443)?\//i.test(url) || /[\s\\\x00-\x1f]/.test(url)) {
    throw new Error('网盘未提供可直接下载的 HTTPS 链接')
  }
  return url
}
