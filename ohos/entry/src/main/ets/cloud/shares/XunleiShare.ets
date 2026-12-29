// Read-only share routes from xunlei.dart and resource_link_probe.dart.
// Personal file IDs and the owner's parent_id are not share capabilities.
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { Link } from '../../core/Links'
import { AccountStore } from '../AccountStore'
import { publicAllowed, publicContent, restoreAllowed } from '../ContentLinks'
import { DriveFile } from '../Files'
import { dataRows, field, Fields, Json, Listing, Login, query, record, thumbnail } from '../drives/Protocol'
import { DriveTransport } from '../drives/Transport'

const SHARE = '/drive/v1/share'
const MISMATCH = '迅雷分享内容已变化，请刷新目录后重试'
const EXPIRED = '登录已过期，请重新登录'
const RATE_LIMIT = '请求过于频繁，请稍后再试'
const DENIED = '迅雷拒绝访问，请在官网核对权限'
const UNAVAILABLE = '无法读取迅雷分享，请稍后重试'
const VERIFY = '请在迅雷官网完成安全验证后重试'

export interface XunleiDownload {
  url: string
  headers: Fields
}

interface OfferedFile {
  parent: string
  name: string
  bytes: number
  folder: boolean
  url: string
  blocked: boolean
  restoreBlocked: boolean
}

function fileId(id: string): boolean {
  return /^[A-Za-z0-9_-]{1,256}$/.test(id) && id !== '0'
}

function shareField(data: Json, key: string): string {
  const value = data[key]
  if (value === undefined || value === null) return ''
  if (typeof value !== 'string' || value.length > 4096 || /[\x00-\x1f\x7f]/.test(value)) {
    throw new Error('迅雷分享凭据格式错误')
  }
  return value
}

function originalAllowed(row: Json): boolean {
  if (!publicAllowed(row)) return false
  const links = row['links'] ? record(row['links']) : undefined
  const binary = links?.['application/octet-stream']
  return (!links || publicAllowed(links)) && (!binary || publicAllowed(record(binary)))
}

function offeredLink(row: Json): string {
  const links = row['links'] ? record(row['links']) : undefined
  const binary = links?.['application/octet-stream']
  const choices = [binary ? field(record(binary), ['url']) : '', field(row, ['web_content_link'])]
  for (const value of choices) {
    if (!publicContent('xunlei', value)) continue
    try {
      const decoded = decodeURIComponent(value).replace(/%[0-7][0-9a-f]/gi, (code: string) => decodeURIComponent(code))
      if (/[\x00-\x1f\x7f\\]|[?&](?:authorization|cookie|access_token|refresh_token|pass_?code(?:_token)?|password|share_token|pwd|preview|thumbnail|captcha|resize)=/i.test(decoded) ||
        /^https:\/\/(?:thumb(?:nail)?|preview|captcha)\./i.test(decoded) ||
        /\/(?:s|share|preview|thumb(?:nail)?|captcha|verify|login)(?:[/?]|$)/i.test(decoded.split('?')[0])) continue
      return value
    } catch {}
  }
  return ''
}

export class XunleiShare {
  readonly shareId: string
  loginRequired: boolean = false
  private link: Link
  private code: string
  private stopped: boolean = false
  private bound: boolean = false
  private login?: Login
  private port?: DriveTransport
  private guest?: rcp.Session
  private token: string = ''
  private opened: boolean = false
  private files: Map<string, OfferedFile> = new Map()

  constructor(link: Link) {
    this.link = link
    const match = /^https?:\/\/(?:pan\.)?xunlei\.com\/s\/([a-z0-9_-]{1,128})\/?(?:[?#][^\s\\]*)?$/i.exec(link.url)
    this.shareId = link.platform === 'xunlei' && match ? match[1] : ''
    this.code = link.code || /[?&#](?:pwd|pass_code|passcode)=([^&#]*)/i.exec(link.url)?.[1] || ''
  }

  fork(): XunleiShare {
    const copy = new XunleiShare(this.link)
    copy.stopped = this.stopped
    copy.login = this.login
    copy.bound = this.bound
    copy.token = this.token
    copy.opened = this.opened
    this.files.forEach((entry: OfferedFile, id: string) => {
      if (entry.folder) copy.files.set(id, entry)
    })
    return copy
  }

  usesAccount(): boolean { return !!this.login }

  restoreToken(): string {
    this.current()
    if (!this.login || !this.opened || (this.code && !this.token)) throw new Error('请登录后重新打开迅雷分享')
    return this.token
  }

  cancel(): void {
    this.stopped = true
    this.port?.close()
    this.login = undefined
    this.token = ''
    this.files.clear()
    try { this.guest?.cancel() } catch {}
  }

  private current(): void {
    if (this.stopped) throw new Error('已停止')
    if (this.login && !AccountStore.valid(this.login)) throw new Error('登录状态已变更，请重新打开分享')
  }

  private requireLogin(): void {
    this.loginRequired = true
    throw new Error(this.login ? EXPIRED : '请先登录迅雷网盘')
  }

  private async publicPage(path: string): Promise<Json> {
    const session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 9000, transferMs: 18000 } }
    } })
    this.guest = session
    try {
      const req = new rcp.Request('https://api-pan.xunlei.com' + path, 'GET', {
        'Origin': 'https://pan.xunlei.com', 'Referer': 'https://pan.xunlei.com/', 'Accept': 'application/json'
      })
      const bytes = new Uint8Array(4 * 1024 * 1024)
      let length = 0
      let overflow = false
      req.destination = (part: ArrayBuffer): void => {
        if (overflow || this.stopped) return
        if (length + part.byteLength > bytes.length) {
          overflow = true
          session.cancel()
          return
        }
        bytes.set(new Uint8Array(part), length)
        length += part.byteLength
      }
      let result: rcp.Response
      try {
        result = await session.fetch(req)
      } catch {
        this.current()
        throw new Error(UNAVAILABLE)
      }
      this.current()
      if (result.statusCode === 401) this.requireLogin()
      if (result.statusCode === 429) throw new Error(RATE_LIMIT)
      if (result.statusCode === 403) throw new Error(DENIED)
      if (result.statusCode !== 200 || overflow) throw new Error('无法读取迅雷分享')
      try {
        const raw = util.TextDecoder.create('utf-8').decodeToString(bytes.subarray(0, length))
        return record(JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
          (v: string) => /^\d{16,}$/.test(v) ? '"' + v + '"' : v)) as Object)
      } catch {
        throw new Error(UNAVAILABLE)
      }
    } finally {
      this.guest = undefined
      session.close()
    }
  }

  private async page(parent: string, cursor: string): Promise<Json> {
    this.current()
    if (!this.bound) {
      this.login = AccountStore.active('xunlei')
      this.bound = true
    }
    const args: Fields = { 'share_id': this.shareId, 'limit': '100', 'page_token': cursor, 'thumbnail_size': 'SIZE_LARGE' }
    if (parent) {
      args['parent_id'] = parent
      args['pass_code_token'] = this.token
    } else args['pass_code'] = this.code
    const path = SHARE + (parent ? '/detail?' : '?') + query(args)
    let reply: Json
    if (this.login) {
      const auth = this.login
      if (auth.cookie || auth.platform !== 'xunlei' || !auth.access) throw new Error('登录信息不匹配')
      if (!this.port) this.port = new DriveTransport(auth)
      const headers: Fields = { 'Authorization': 'Bearer ' + auth.access, 'X-Device-Id': auth.device,
        'X-Client-Id': auth.client, 'X-Client-Version': '1.93.9', 'Content-Type': 'application/json' }
      if (auth.verification) headers['X-Captcha-Token'] = auth.verification
      try {
        reply = await this.port.send({ method: 'GET', path, headers })
      } catch (err) {
        this.current()
        const reason = (err as Error).message
        if (reason === EXPIRED) this.requireLogin()
        if (reason === RATE_LIMIT) throw new Error(RATE_LIMIT)
        if (reason === '网盘拒绝访问，请确认文件权限或完成验证') throw new Error(DENIED)
        throw new Error(UNAVAILABLE)
      }
    } else reply = await this.publicPage(path)
    this.current()
    this.check(reply)
    if (!reply['data']) return reply
    const data = record(reply['data'])
    this.check(data)
    if (!publicAllowed(reply)) data['can_download'] = false
    if (!restoreAllowed(reply)) data['can_restore'] = false
    return data
  }

  private check(data: Json): void {
    const status = field(data, ['share_status'])
    const error = field(data, ['error'])
    const code = field(data, ['error_code'])
    if (status === 'PASS_CODE_ERROR') throw new Error('迅雷分享提取码错误')
    if (['PASS_CODE_EMPTY', 'PASS_CODE_NEED'].includes(status) || code === '1004') throw new Error('请填写迅雷分享提取码')
    if (error === 'unauthenticated') this.requireLogin()
    if (error === 'captcha_required' || error === 'captcha_invalid') throw new Error(VERIFY)
    if (status && status !== 'OK') throw new Error('迅雷分享已失效或暂不可用')
    if (error || (code && code !== '0') || data['success'] === false) throw new Error('迅雷分享未授权访问')
    if (data['share_id'] !== undefined && field(data, ['share_id']) !== this.shareId) throw new Error(MISMATCH)
  }

  async list(folder: string, path: DriveFile[] = []): Promise<DriveFile[]> {
    this.current()
    if (!fileId(this.shareId) || !/^[A-Za-z0-9]{0,12}$/.test(this.code) || (folder && !fileId(folder))) {
      throw new Error('请核对迅雷分享地址和提取码')
    }
    // A folder must be a current child of this share. The server also returns
    // owner-only parent IDs, which do not authorize access to that directory.
    if (folder && !this.files.get(folder)?.folder && path.length) {
      if (path.length > 64 || path[path.length - 1].id !== folder) throw new Error(MISMATCH)
      await this.verifyPath(path, false)
    }
    if (folder && !this.opened) await this.list('')
    const parent = this.files.get(folder)
    if (folder && !parent?.folder) throw new Error(MISMATCH)
    let blocked = !!parent?.blocked
    let restoreBlocked = !!parent?.restoreBlocked
    if (!folder) {
      this.files.clear()
      this.opened = false
      this.token = ''
    } else {
      const stale: string[] = []
      this.files.forEach((entry: OfferedFile, id: string) => {
        let cursor = entry.parent
        for (let depth = 0; cursor && depth < 65; depth++) {
          if (cursor === folder) { stale.push(id); break }
          cursor = this.files.get(cursor)?.parent ?? ''
        }
      })
      stale.forEach((id: string) => { this.files.delete(id) })
    }
    const listing = new Listing()
    const pageFiles = new Map<string, OfferedFile>()
    let cursor = ''
    for (let i = 0; i < 100; i++) {
      const data = await this.page(folder, cursor)
      if (!folder && !cursor) {
        this.token = shareField(data, 'pass_code_token')
      }
      if (!publicAllowed(data)) blocked = true
      if (!restoreAllowed(data)) restoreBlocked = true
      const rows = dataRows(data['files'])
      if (rows.length > 100) throw new Error('迅雷目录分页异常')
      for (const row of rows) {
        const id = field(row, ['id'])
        const kind = field(row, ['kind'])
        const name = field(row, ['name'])
        const size = field(row, ['size'])
        const directory = kind === 'drive#folder'
        if ((row['share_id'] !== undefined && field(row, ['share_id']) !== this.shareId) ||
          !fileId(id) || id === folder || (!directory && kind !== 'drive#file') ||
          name === '.' || name === '..' || name.length > 4096 || row['trashed'] === true ||
          (!directory && size && (!/^\d+$/.test(size) || !Number.isSafeInteger(Number(size))))) throw new Error(MISMATCH)
        const previous = pageFiles.get(id)
        const bytes = directory ? 0 : Number(size) || 0
        if (previous) {
          if (previous.name !== name || previous.bytes !== bytes || previous.folder !== directory) throw new Error(MISMATCH)
          if (!originalAllowed(row)) previous.blocked = true
          if (!restoreAllowed(row)) previous.restoreBlocked = true
          continue
        }
        listing.add(id, name, directory, size, field(row, ['modified_time']), thumbnail('xunlei', row))
        const url = directory ? '' : offeredLink(row)
        pageFiles.set(id, { parent: folder, name, bytes, folder: directory, url, blocked: !originalAllowed(row), restoreBlocked: !restoreAllowed(row) })
      }
      cursor = shareField(data, 'next_page_token')
      if (!cursor) {
        this.current()
        for (const file of listing.files) {
          const entry = pageFiles.get(file.id)
          if (!entry || this.files.has(file.id)) throw new Error(MISMATCH)
          if (restoreBlocked || entry.restoreBlocked) {
            entry.restoreBlocked = true
            file.restoreBlocked = true
          }
          if (blocked || entry.blocked) {
            entry.blocked = true
            entry.url = ''
            file.downloadBlocked = true
          }
          file.download = entry.url
        }
        pageFiles.forEach((entry: OfferedFile, id: string) => { this.files.set(id, entry) })
        this.opened = true
        return listing.files
      }
      listing.next(cursor)
    }
    throw new Error('迅雷目录文件过多，请缩小范围后重试')
  }

  private async verifyPath(path: DriveFile[], selecting: boolean): Promise<void> {
    const seen = new Set<string>()
    let previous = ''
    for (const step of path) {
      if (!step.folder || !fileId(step.id) || seen.has(step.id)) throw new Error(MISMATCH)
      seen.add(step.id)
      const rows = await this.list(previous)
      const folder = rows.find((row: DriveFile) => row.id === step.id && row.folder && row.name === step.name)
      if (!folder) throw new Error(MISMATCH)
      if (selecting && folder.downloadBlocked) throw new Error(DENIED)
      previous = folder.id
    }
  }

  async prepareDownload(parent: string, selected: DriveFile[], afterLogin: boolean, path: DriveFile[] = []): Promise<DriveFile[]> {
    this.current()
    if (!selected.length || path.length > 64 ||
      (path.length && path[path.length - 1].id !== parent)) throw new Error(MISMATCH)
    if (selected.some((f: DriveFile) => !!f.downloadBlocked)) throw new Error(DENIED)
    if (afterLogin) {
      this.files.clear()
      this.port?.close()
      this.port = undefined
      this.bound = false
      this.login = undefined
      this.opened = false
      this.token = ''
      this.loginRequired = false
    }
    if (path.length) await this.verifyPath(path, true)
    const refreshed = await this.list(parent)
    return selected.map((old: DriveFile) => {
      const match = refreshed.find((f: DriveFile) => f.id === old.id)
      if (!match || match.name !== old.name || match.folder !== old.folder || match.bytes !== old.bytes) throw new Error(MISMATCH)
      if (match.downloadBlocked) throw new Error(DENIED)
      return match
    })
  }

  async direct(file: DriveFile): Promise<XunleiDownload> {
    this.current()
    const offered = this.files.get(file.id)
    if (!offered || offered.folder || file.folder || offered.name !== file.name ||
      offered.bytes !== file.bytes || offered.url !== file.download) throw new Error(MISMATCH)
    if (offered.blocked) throw new Error(DENIED)
    if (!offered.url) {
      if (!this.login) this.requireLogin()
      throw new Error('迅雷未提供直链，请在原网页核对下载或转存权限')
    }
    // Only a provider-issued URL goes to the transfer queue or player. Do not
    // attach the user's bearer credential, device data or share token to it.
    return { url: offered.url, headers: { 'Referer': 'https://pan.xunlei.com/' } }
  }
}
