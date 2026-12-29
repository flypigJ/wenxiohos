// Personal-drive operations are adapted from lib/data/providers. A folder
// listing is the login check. No account secrets enter a DriveFile.
import { DriveFile, fileTime } from '../Files'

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
}

export interface Call {
  method: string
  path: string
  headers: Fields
  body?: string
  location?: boolean
}

export interface Transport {
  send(call: Call): Promise<Json>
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

export class Listing {
  files: DriveFile[] = []
  private keys: Set<string> = new Set()
  private pages: Set<string> = new Set()

  add(id: string, name: string, folder: boolean, size: string, time: string = ''): void {
    const key = (folder ? 'd:' : 'f:') + id
    if (!id || id === '0' || id === '.' || id === '..' || !name.trim() || /[\/\\\x00-\x1f]/.test(name) ||
      /[\x00-\x1f]/.test(id) || this.keys.has(key) || this.files.length >= 20000) {
      throw new Error('目录过大或内容有变，请刷新后重试')
    }
    this.keys.add(key)
    const bytes = Number(size)
    this.files.push({ id, name, folder, download: '', modified: fileTime(time),
      bytes: !folder && Number.isSafeInteger(bytes) && bytes > 0 ? bytes : 0 })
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
  abstract list(parent: string): Promise<DriveFile[]>
  abstract writeName(parent: string, name: string, target?: DriveFile): Promise<void>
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
