// Browse anonymously. A download tap can use the provider's current ArkWeb session.
import { XunleiShare } from './shares/XunleiShare'
import { ShareContent } from './shares/ShareContent'
import { WopanShare } from './shares/WopanShare'
import { ExtraShares, canList } from './ExtraShares'
import { accountCookie, CopyBinding } from './AccountStore'
import { rcp } from '@kit.RemoteCommunicationKit'
import { http } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { Link, hostOf, AliyunShareRoute, aliyunShareRoute, aliyunFastError } from '../core/Links'
import { Pan115Content } from './Pan115Content'
import { Pan123Content, pan123Headers } from './Pan123Content'
import { LanzouContent } from './LanzouContent'
import { BaiduContent } from './BaiduContent'
import { RestoreRequest } from './drives/Protocol'
import { shareRestore } from './Capabilities'
import { baiduMedia, publicAllowed, publicContent, restoreAllowed, thumbnailUrl } from './ContentLinks'
import { DriveFile, DriveSource, QuarkMetadata, contentMd5, fileTime, quarkFolder, quarkLength, ticketLength } from './Files'

interface QuarkOrigin { folder: string, name: string, bytes: number, blocked: boolean, revision?: string, modified?: number }
interface QuarkFile extends QuarkMetadata {
  md5?: string
  thumbnail?: string
  thumb_url?: string
  thumbnail_url?: string
  updated_at?: number
  mtime?: number
  share_fid_token?: string
  fid: string
  file_name: string
  fname: string
}
interface QuarkList { list: QuarkFile[] }
interface QuarkData {
  stoken: string
  first_fid: string
  list: QuarkFile[]
  detail_info?: QuarkList
}
interface QuarkEnvelope { code?: number | string, status?: number | string, success?: boolean | number | string }
interface QuarkResponse extends QuarkEnvelope { data: QuarkData }

function providerNumber(value: number | string | undefined, fallback: number): number {
  if (value === undefined) return fallback
  if (typeof value === 'number' && Number.isSafeInteger(value)) return value
  if (typeof value === 'string' && /^\d{1,9}$/.test(value)) return Number(value)
  throw new Error('网盘返回的状态无效')
}

// A challenge can authorize a different operation in ShareDownload. A
// contradictory payload must not be converted to an automatic private save.
function challengeOnly(reply: QuarkEnvelope): boolean {
  const data = (reply as Record<string, Object>)['data']
  return data === undefined || data === null || (typeof data === 'object' && Object.keys(data).length === 0)
}
interface AliPermissions {
  can_download?: boolean
  downloadable?: boolean
  disable_download?: boolean
}
function aliOriginal(permissions: AliPermissions): boolean {
  return (permissions.can_download ?? true) === true && (permissions.downloadable ?? true) === true && !permissions.disable_download
}
interface AliFile extends AliPermissions {
  thumbnail?: string
  updated_at?: string
  file_id: string
  name: string
  size: number
  type: string
  download_url?: string
}
interface AliList extends AliPermissions {
  items: AliFile[]
  next_marker: string
  share_token: string
}
interface AliRequest {
  share_id: string
  share_pwd?: string
  parent_file_id?: string
  limit?: number
  order_by?: string
  order_direction?: string
  marker?: string
  fields?: string
  url_expire_sec?: number
}

interface AliFastPreview {
  file: DriveFile
  version: string
}

const FAST_INVALID = '阿里快传未返回有效文件信息，请刷新链接后重试'
const FAST_ONLY = '阿里快传仅支持整包转存，请重新打开快传链接'

// Compare only stable, visible metadata. Neither preview URLs nor any share
// credentials are included in this in-memory version or sent to the UI.
function aliFastVersion(data: Record<string, Object>, fields: string[]): string {
  const values: string[] = []
  for (const key of fields) {
    const value = data[key]
    if (value === undefined || value === null) values.push('')
    else if ((typeof value === 'string' && value.length <= 512 && !/[\x00-\x1f\x7f]|:\/\//.test(value)) ||
      (typeof value === 'number' && Number.isSafeInteger(value))) values.push(String(value))
    else throw new Error(FAST_INVALID)
  }
  return JSON.stringify(values)
}

function checkAliFast(data: Record<string, Object>): void {
  if (!data || typeof data !== 'object' || Array.isArray(data)) throw new Error(FAST_INVALID)
  const code = data['code']
  if (typeof code === 'string') {
    const message = aliyunFastError(code)
    if (message) throw new Error(message)
  }
  for (const key of ['code', 'errorCode', 'errno']) {
    const value = data[key]
    if (value !== undefined && value !== 0 && value !== '0') throw new Error(FAST_INVALID)
  }
  for (const key of ['success', 'ok']) {
    const value = data[key]
    if (value !== undefined && value !== true && value !== 1 && value !== 'true' && value !== '1') throw new Error(FAST_INVALID)
  }
  for (const key of ['deleted', 'is_deleted', 'expired', 'is_expired', 'cancelled', 'canceled']) {
    const value = data[key]
    if (value !== undefined && value !== false && value !== 0 && value !== 'false' && value !== '0') throw new Error(FAST_INVALID)
  }
  const status = data['status']
  if (data['error'] || (typeof status === 'string' &&
    /^(failed|error|cancell?ed|deleted|expired|rejected|disabled|forbidden)$/i.test(status))) throw new Error(FAST_INVALID)
}

function aliFastPackage(id: string, status: number, data: Record<string, Object>): AliFastPreview {
  checkAliFast(data)
  const rows = data['preview_file_list'] as Record<string, Object>[]
  if (status !== 200 || data['share_id'] !== id || !Array.isArray(rows) ||
    !rows.length || rows.length > 1000) throw new Error(FAST_INVALID)
  const raw = data['name'] ?? ''
  if (typeof raw !== 'string' || /[\\\/\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/.test(raw)) throw new Error(FAST_INVALID)
  const name = raw.trim() || '阿里云盘快传'
  if (name.length > 255 || name === '.' || name === '..') throw new Error(FAST_INVALID)
  const file: DriveFile = { id: 'aliyun-fast-transfer:' + id, name, folder: false, bytes: 0, download: '', downloadBlocked: true }
  if (!restoreAllowed(data)) file.restoreBlocked = true
  const ids = new Set<string>()
  const parts: string[] = []
  for (const row of rows) {
    checkAliFast(row)
    const key = row['file_id']
    const title = row['name']
    const size = row['size']
    if (typeof key !== 'string' || !/^[A-Za-z0-9_-]{1,256}$/.test(key) || ids.has(key) ||
      (row['share_id'] !== undefined && row['share_id'] !== id) ||
      (row['type'] !== undefined && row['type'] !== 'file' && row['type'] !== 'folder') ||
      (title !== undefined && (typeof title !== 'string' || !title.trim())) ||
      (size !== undefined && (typeof size === 'number' ? !Number.isSafeInteger(size) || size < 0 :
        typeof size !== 'string' || !/^\d{1,20}$/.test(size)))) throw new Error(FAST_INVALID)
    ids.add(key)
    if (!restoreAllowed(row)) file.restoreBlocked = true
    parts.push(aliFastVersion(row, ['file_id', 'parent_file_id', 'type', 'name', 'size', 'version', 'version_id',
      'revision_id', 'updated_at', 'content_hash']))
  }
  parts.sort()
  parts.unshift(aliFastVersion(data, ['share_id', 'name', 'expiration', 'updated_at', 'revision_id', 'version', 'file_count']))
  return { file, version: JSON.stringify(parts) }
}

interface PublicReceipt {
  parent: string
  name: string
  size: number
  url: string
}
interface GuestRequest {
  fids: string[]
  fids_token: string[]
  pwd_id: string
  stoken: string
  speedup_session?: string
  token?: string
}
interface GuestFile extends QuarkMetadata { fid: string, download_url: string, md5?: string }
interface GuestResponse extends QuarkEnvelope { data: GuestFile[] }

interface QuarkRequest {
  pwd_id: string
  passcode: string
  support_visit_limit_private_share?: boolean
  share_for_transfer?: boolean
}

export class ShareSession {
  private xunlei?: XunleiShare
  private content?: ShareContent
  private unicom?: WopanShare
  private extra?: ExtraShares
  private baiduContent?: BaiduContent
  private panContent?: Pan115Content
  private pan123Content?: Pan123Content
  private lanContent?: LanzouContent
  private link: Link
  private aliRoute?: AliyunShareRoute
  private fastVersion: string = ''
  private token: string = ''
  private identity: string = ''
  loginRequired: boolean = false
  private shareClient?: rcp.Session
  private sessionCookies: Map<string, string> = new Map<string, string>()
  shareId: string = ""
  parent: string = ""
  private restoreDenied: boolean = false
  grant(): string { return this.token }
  usesAccount(): boolean {
    return !!this.identity || !!this.xunlei?.usesAccount() || !!this.content?.usesAccount() ||
      this.link.platform === 'tianyi' && !!this.extra?.skyAuthenticated() ||
      this.link.platform === 'c139' && !!this.shareId
  }

  async listAfterLogin(folder: string, path: DriveFile[] = []): Promise<DriveFile[]> {
    if (this.link.platform === 'quark' || this.link.platform === 'uc') {
      const login = await this.loginPair()
      this.identity = login
      const parts = login.split(';')
      this.sessionCookies.set('__pus', parts[0])
      this.sessionCookies.set('__puus', parts[1])
    }
    return this.list(folder, path)
  }
  private home: string = ''
  private parents: Map<string, QuarkOrigin> = new Map()
  private deniedFolders: Set<string> = new Set()
  private downloadDenied: boolean = false
  private receipts: Map<string, PublicReceipt> = new Map<string, PublicReceipt>()
  private request?: http.HttpRequest
  private disposed: boolean = false
  private readonly restoreBinding?: CopyBinding

  constructor(link: Link, restoreBinding?: CopyBinding) {
    this.link = link
    if (link.platform === 'ctfile') {
      this.link = { platform: link.platform, url: link.url, name: link.name, label: link.label, code: link.code }
    }
    // A manual save may target a second account without changing the active
    // drive. Its share grants must be minted by that same account.
    this.restoreBinding = restoreBinding
    if (link.platform === 'aliyun') {
      const route = aliyunShareRoute(link.url)
      if (route && !(route.fast && link.code) && !(route.code && link.code && route.code !== link.code)) {
        this.aliRoute = route
      }
      this.link = { platform: link.platform, url: link.url, name: link.name, label: link.label, code: link.code || route?.code || '' }
    }
    if (link.platform === 'xunlei') {
      this.xunlei = new XunleiShare(link)
      this.shareId = this.xunlei.shareId
    }
  }
  // Directory scans must not change the parent used for a later save.
  fork(): ShareSession {
    if (this.restoreBinding) throw new Error('请重新打开分享')
    const copy = new ShareSession(this.link)
    copy.fastVersion = this.fastVersion
    if (this.xunlei) copy.xunlei = this.xunlei.fork()
    if (this.link.platform === 'baidu' && this.extra) copy.extra = this.extra.forkBaidu()
    if (this.link.platform === 'ctfile' && this.extra) copy.extra = this.extra.forkCtfile()
    if (this.link.platform === 'c139' && this.shareId && this.extra) copy.extra = this.extra.forkMobile()
    copy.token = this.token
    copy.restoreDenied = this.restoreDenied
    copy.identity = this.identity
    copy.parent = this.parent
    copy.downloadDenied = this.downloadDenied
    this.deniedFolders.forEach((id: string) => { copy.deniedFolders.add(id) })
    this.parents.forEach((value: QuarkOrigin, key: string) => copy.parents.set(key, value))
    this.sessionCookies.forEach((v: string, k: string) => copy.sessionCookies.set(k, v))
    this.receipts.forEach((value: PublicReceipt, key: string) => copy.receipts.set(key, value))
    copy.shareId = this.shareId
    copy.home = this.home
    copy.unicom = this.unicom?.fork()
    return copy
  }
  cancel(): void {
    this.xunlei?.cancel()
    this.content?.cancel()
    this.extra?.cancel()
    this.unicom?.cancel()
    this.unicom = undefined
    this.baiduContent?.cancel()
    this.panContent?.cancel()
    this.pan123Content?.cancel()
    this.lanContent?.cancel()
    this.disposed = true
    this.fastVersion = ''
    this.receipts.clear()
    this.parents.clear()
    this.deniedFolders.clear()
    this.sessionCookies.clear()
    this.identity = ''
    try { this.shareClient?.cancel() } catch {}
    this.request?.destroy()
    this.request = undefined
  }
  private cookieHeader(): string {
    const parts: string[] = []
    this.sessionCookies.forEach((value: string, key: string) => { parts.push(key + '=' + value) })
    return parts.join('; ')
  }

  // Resolve only for a user-selected share file or directory.
  // Start with fresh share grants and recheck the original selection before enqueue.
  private async loginPair(optional: boolean = false): Promise<string> {
    if (this.link.platform !== 'quark' && this.link.platform !== 'uc') throw new Error('该网盘不支持账号直下')
    const base = this.link.platform === 'quark' ? 'https://drive-pc.quark.cn/' : 'https://pc-api.uc.cn/'
    const raw = await accountCookie(base + '1/clouddrive/', undefined, this.restoreBinding)
    if (this.disposed) throw new Error('已停止')
    const pus = /(?:^|;\s*)__pus=([^;\s]+)/.exec(raw)?.[1] ?? ''
    const puus = /(?:^|;\s*)__puus=([^;\s]+)/.exec(raw)?.[1] ?? ''
    if (optional && (!pus || !puus)) return ''
    if (!pus || !puus) throw new Error('请先在网盘官网登录后再试')
    return pus + ';' + puus
  }

  private contentError(message: string, afterLogin: boolean = false): Error {
    if (!afterLogin && (message === '请先登录网盘' || message === '登录已过期，请重新登录')) this.loginRequired = true
    return new Error(message)
  }

  // A fresh Feijipan leaf listing only knows the root and its immediate
  // parent. Rebuild membership from the root, one real directory at a time.
  private async preparePlane(content: ShareContent, parent: string, selected: DriveFile[], path: DriveFile[]): Promise<DriveFile[]> {
    const changed = '分享内容已变化，请刷新目录后重新选择'
    if (!selected.length || path.length > 64 || (path.length ? path[path.length - 1].id : '') !== parent) {
      throw new Error(changed)
    }
    const snapshot = (file: DriveFile): DriveFile => ({ id: file.id, folder: file.folder, name: file.name,
      bytes: file.bytes, modified: file.modified, download: '' })
    const route = path.map(snapshot)
    const targets = selected.map(snapshot)
    const seen = new Set<string>()
    for (const folder of route) {
      if (!folder.folder || !/^\d{1,32}$/.test(folder.id) || seen.has(folder.id)) throw new Error(changed)
      seen.add(folder.id)
    }
    if (targets.some((file: DriveFile) => file.folder && seen.has(file.id))) throw new Error(changed)
    let rows = await this.list('')
    for (const dir of route) {
      const next = this.reselect([dir], rows)
      await content.checkPlaneSelection(next)
      rows = await this.list(next[0].id)
    }
    const fresh = this.reselect(targets, rows)
    await content.checkPlaneSelection(fresh)
    if (this.disposed || this.content !== content) throw new Error('已停止')
    return fresh
  }

  private async baiduPath(parent: string, path: DriveFile[], selecting: boolean): Promise<DriveFile[]> {
    if (path.length > 64 || (path.length ? path[path.length - 1].id : '') !== parent) {
      throw new Error('分享内容已变化，请刷新目录后重新选择')
    }
    const seen = new Set<string>()
    let rows = await this.list('')
    for (const step of path) {
      if (!step.folder || !step.id || seen.has(step.id)) throw new Error('分享目录已变化，请重新打开')
      seen.add(step.id)
      const current = this.reselect([step], rows)[0]
      if (step.grant && step.grant !== current.grant) throw new Error('分享目录已变化，请重新打开')
      if (selecting && current.downloadBlocked) throw new Error('该分享不允许下载')
      rows = await this.list(current.id)
    }
    return rows
  }

  async prepareDownload(parent: string, selected: DriveFile[], afterLogin: boolean, path: DriveFile[] = [],
    guestOnly: boolean = false): Promise<DriveFile[]> {
    if (this.restoreBinding) throw new Error('请重新打开分享')
    if (this.disposed) throw new Error('已停止')
    if (this.link.platform === 'aliyun' && !this.aliRoute) throw new Error(FAST_INVALID)
    if (this.aliRoute?.fast) throw new Error(FAST_ONLY)
    if (this.xunlei) {
      try { return await this.xunlei.prepareDownload(parent, selected, afterLogin, path) }
      finally { this.loginRequired = this.xunlei.loginRequired }
    }
    if (['ctfile', 'guangya', 'tianyi', 'wopan', 'feijipan'].includes(this.link.platform)) {
      this.loginRequired = false
      this.content?.cancel()
      try {
        this.content = new ShareContent(this.link)
        if (this.link.platform === 'feijipan') {
          const selection = this.content
          try { return await this.preparePlane(selection, parent, selected, path) }
          catch (error) {
            selection.cancel()
            if (this.content === selection) this.extra?.cancel()
            throw new Error((error as Error).message)
          }
        }
        if (this.link.platform === 'ctfile') {
          // Keep the original directory scope while resolving fresh per-file tickets.
          if (!this.extra && !/^https?:\/\/[a-z0-9.-]+\/(?:#\/)?(?:file|f)\//i.test(this.link.url)) {
            await this.list(parent, path)
          }
          if (this.disposed) throw new Error('已停止')
          if (!this.extra) this.extra = new ExtraShares(this.link)
          this.extra.prepareCtfile(this.content, parent, path, selected)
          return selected
        }
        if (this.link.platform === 'guangya') {
          this.extra?.cancel()
          this.extra = new ExtraShares(this.link, '', this.content)
          return selected
        }
        return this.reselect(selected, await this.list(parent))
      } catch (error) { throw this.contentError((error as Error).message, afterLogin) }
    }
    if (this.link.platform === 'pan115') {
      if (!selected.length || selected.some((file: DriveFile) => !!file.downloadBlocked)) throw new Error('该分享不允许下载')
      const cookie = await accountCookie('https://webapi.115.com/')
      if (this.disposed) throw new Error('已停止')
      if (!cookie) {
        this.loginRequired = !afterLogin
        throw new Error('请先登录网盘')
      }
      this.identity = cookie
      return selected
    }
    if (this.link.platform === 'baidu') {
      this.loginRequired = false
      if (!selected.length || selected.some((f: DriveFile) => !!f.downloadBlocked)) throw new Error('该分享不允许下载')
      const session = await accountCookie('https://pan.baidu.com/api/')
      if (this.disposed) throw new Error('已停止')
      if (this.identity && session !== this.identity) throw new Error('登录状态已变更，请重新打开分享')
      if (/(?:^|;\s*)BDUSS=[^;\s]+/.test(session)) this.identity = session
      else if (!afterLogin && !parent && !path.length && !this.link.code &&
        selected.every((f: DriveFile) => this.extra?.publicBaidu(f) === true)) return selected
      else if (selected.some((f: DriveFile) => !f.folder && !baiduMedia(f.download))) {
        this.loginRequired = !afterLogin
        throw new Error('请先登录百度网盘')
      }
      try {
        this.extra?.cancel()
        this.extra = undefined
        const rows = await this.baiduPath(parent, path, true)
        const fresh = this.reselect(selected, rows)
        if (fresh.some((file: DriveFile, index: number) =>
          file.folder && !!selected[index].grant && selected[index].grant !== file.grant)) {
          throw new Error('分享目录已变化，请重新打开')
        }
        if (fresh.some((f: DriveFile) => !!f.downloadBlocked)) throw new Error('该分享不允许下载')
        return fresh
      } catch (error) {
        const message = (error as Error).message
        this.loginRequired = !afterLogin && message === '登录已过期，请重新登录'
        throw new Error(message)
      }
    }
    if (this.link.platform !== 'quark' && this.link.platform !== 'uc') return selected
    if (guestOnly) {
      if (this.identity) throw new Error('登录状态已变更')
      this.loginRequired = false
      // A fork of the displayed public listing already owns these grants.
      // Opening a fresh session must not consult a browser login.
      return this.token ? selected : this.guestSelection(selected, path, (): boolean => !this.disposed)
    }
    const current = await this.loginPair(!afterLogin)
    if (this.identity && current !== this.identity) throw new Error('登录状态已变更，请重新打开分享')
    if (!current) return selected
    // A guest token and its per-file grants cannot be reused as account grants.
    this.parents.clear()
    this.token = ''
    this.sessionCookies.clear()
    return this.reloadForAccount(parent, selected, current)
  }

  private async reloadForAccount(parent: string, selected: DriveFile[], current: string): Promise<DriveFile[]> {
    if (this.token || (this.identity && this.identity !== current) || this.disposed) throw new Error('请重新打开分享')
    this.identity = current
    const pair = this.identity.split(';')
    this.sessionCookies.set('__pus', pair[0])
    this.sessionCookies.set('__puus', pair[1])
    return this.reselect(selected, await this.list(parent))
  }

  private reselect(selected: DriveFile[], refreshed: DriveFile[]): DriveFile[] {
    return selected.map((original: DriveFile) => {
      const found = refreshed.filter((f: DriveFile) => f.id === original.id && f.folder === original.folder)
      if (found.length !== 1 || found[0].bytes !== original.bytes || found[0].name !== original.name ||
        (['wopan', 'tianyi'].includes(this.link.platform) && !!original.grant && original.grant !== found[0].grant) ||
        (['ilanzou', 'feijipan', 'quark', 'uc'].includes(this.link.platform) && original.modified !== undefined &&
          original.modified !== found[0].modified) || (original.contentRevision && original.contentRevision !== found[0].contentRevision)) {
        throw new Error('分享内容已变化，请刷新目录后重新选择')
      }
      return found[0]
    })
  }

  async guestOriginal(selected: DriveFile, path: DriveFile[], current: () => boolean): Promise<DriveFile> {
    if (selected.folder) throw new Error('请重新打开分享')
    return (await this.guestSelection([selected], path, current))[0]
  }

  private async guestSelection(selected: DriveFile[], path: DriveFile[], current: () => boolean): Promise<DriveFile[]> {
    const allowed = (): boolean => current() && !this.disposed && !this.identity && !this.restoreBinding
    if (!['quark', 'uc'].includes(this.link.platform) || !allowed() || selected.some((item: DriveFile) => !!item.downloadBlocked) ||
      path.length > 64 || this.token || this.sessionCookies.size) throw new Error('请重新打开分享')
    let rows = await this.list('')
    for (const old of path) {
      const next = this.reselect([old], rows)[0]
      if (!allowed() || !next.folder || next.downloadBlocked || old.downloadBlocked) throw new Error('该分享不允许下载')
      rows = await this.list(next.id)
    }
    const files = this.reselect(selected, rows)
    if (!allowed() || files.some((item: DriveFile) => !!item.downloadBlocked)) throw new Error('该分享不允许下载')
    return files
  }

  // Files in a shared folder must be relisted in the same account before
  // walking them. No remote mutation is allowed during this scan.
  async temporarySelection(selected: DriveFile[], path: DriveFile[], current: () => boolean): Promise<DriveFile[]> {
    if (this.restoreBinding) throw new Error('请重新打开分享')
    if (this.aliRoute?.fast || this.disposed || !current() || path.length > 64) throw new Error('请重新打开分享')
    if (!selected.some((row: DriveFile) => row.folder)) return selected.slice()
    if (this.link.platform === 'baidu') {
      this.identity = await accountCookie('https://pan.baidu.com/api/')
      if (!current() || this.disposed) throw new Error('已停止')
      if (!/(?:^|;\s*)BDUSS=[^;\s]+/.test(this.identity)) throw new Error('请先登录百度网盘')
    }
    let rows = await this.listAfterLogin('')
    for (const dir of path) {
      if (!current() || this.disposed) throw new Error('已停止')
      const next = this.reselect([dir], rows)[0]
      if (!next.folder || next.downloadBlocked || next.restoreBlocked || dir.downloadBlocked || dir.restoreBlocked ||
        (this.link.platform === 'baidu' && dir.grant && next.grant !== dir.grant)) throw new Error('此目录不允许转存下载')
      rows = await this.list(next.id)
    }
    if (!current() || this.disposed) throw new Error('已停止')
    const fresh = this.reselect(selected, rows)
    for (let i = 0; i < fresh.length; i++) {
      if (selected[i].downloadBlocked || fresh[i].restoreBlocked || selected[i].restoreBlocked) fresh[i].downloadBlocked = true
      if (this.link.platform === 'baidu' && selected[i].grant && selected[i].grant !== fresh[i].grant) {
        throw new Error('分享内容已变化，请刷新后重新选择')
      }
    }
    return fresh
  }

  // Used by manual saves and the selected temporary-download route.
  // Rebuild the path in a new session. Never authorize a write from a
  // cached directory, download URL, preview or a shared folder's owner id.
  async prepareRestore(selected: DriveFile[], path: DriveFile[], current: () => boolean,
    forDownload: boolean = false): Promise<RestoreRequest> {
    const platform = this.link.platform
    const binding = this.restoreBinding
    if (binding && (forDownload || binding.platform !== platform || !binding.valid())) throw new Error('请重新选择转存账号')
    const changed = '分享内容已变化，请刷新后重新选择'
    if (forDownload && (this.aliRoute?.fast || selected.length !== 1 || selected[0].folder ||
      selected.concat(path).some((row: DriveFile) => row.downloadBlocked))) throw new Error('此项目不允许下载')
    if (!shareRestore(platform) || !selected.length || selected.length > 100 || path.length > 64 ||
      this.disposed || !current()) throw new Error(changed)
    const verify = (): void => {
      if (this.disposed || !current() || (binding && !binding.valid())) throw new Error('账号已变更，请重新选择')
    }
    if (this.aliRoute?.fast) {
      const id = this.aliRoute.id
      const version = this.fastVersion
      const item = selected[0]
      const name = item.name
      if (!version || this.shareId !== id || this.restoreDenied || this.token || this.link.code || this.parent ||
        selected.length !== 1 || path.length || item.id !== 'aliyun-fast-transfer:' + id ||
        item.folder !== false || item.bytes !== 0 || item.download !== '' || item.downloadBlocked !== true ||
        item.grant || item.thumbnail || item.restoreBlocked || item.space || item.readOnly) throw new Error(FAST_ONLY)
      const fresh = await this.fastPreview(id)
      verify()
      if (fresh.file.restoreBlocked) throw new Error('此分享不允许转存')
      if (version !== this.fastVersion || fresh.version !== version || name !== fresh.file.name) throw new Error(changed)
      return { platform, shareId: id, items: [fresh.file], parent: '', ancestors: [], code: '', token: '', aliyunFast: true }
    }
    const snapshot = (file: DriveFile): DriveFile => ({ id: file.id, name: file.name, bytes: file.bytes,
      folder: file.folder, modified: file.modified, grant: platform === 'baidu' ? file.grant : undefined,
      restoreBlocked: file.restoreBlocked, contentRevision: file.contentRevision, download: '' })
    const targets = selected.map(snapshot)
    const route = path.map(snapshot)
    const select = (items: DriveFile[], rows: DriveFile[]): DriveFile[] => {
      const matches = this.reselect(items, rows)
      for (let i = 0; i < matches.length; i++) {
        const old = items[i]
        const fresh = matches[i]
        if (forDownload && fresh.downloadBlocked) throw new Error('此项目不允许下载')
        if (old.restoreBlocked || fresh.restoreBlocked) throw new Error('此分享不允许转存')
        if (!old.id || (old.modified !== undefined && old.modified !== fresh.modified) ||
          (old.grant && old.grant !== fresh.grant)) throw new Error(changed)
      }
      return matches
    }
    if (platform === 'baidu') {
      this.identity = await accountCookie('https://pan.baidu.com/api/', undefined, binding)
      verify()
      if (!/(?:^|;\s*)BDUSS=[^;\s]+/.test(this.identity)) throw new Error('请先登录百度网盘')
    }
    let rows = await this.listAfterLogin('')
    verify()
    const ancestors: string[] = []
    const exactId = (id: string): string => platform === 'pikpak' ? id.slice(id.lastIndexOf('/') + 1) : id
    for (const dir of route) {
      const fresh = select([dir], rows)[0]
      const id = exactId(fresh.id)
      if (!fresh.folder || !id || ancestors.includes(id)) throw new Error(changed)
      ancestors.push(id)
      rows = await this.list(fresh.id)
      verify()
    }
    const items = select(targets, rows)
    if (items.some((item: DriveFile) => item.folder && ancestors.includes(exactId(item.id)))) throw new Error(changed)
    const request: RestoreRequest = { platform, items, ancestors, code: this.link.code,
      shareId: this.shareId, token: this.grant(), parent: ancestors.length ? ancestors[ancestors.length - 1] : '' }
    if (this.extra) this.extra.restore(request)
    else if (this.xunlei) request.token = this.xunlei.restoreToken()
    else if (platform === 'quark' || platform === 'uc') request.parent = this.parent
    if (platform === 'pikpak') {
      request.items = items.map((file: DriveFile): DriveFile => ({ id: exactId(file.id), name: file.name,
        folder: file.folder, bytes: file.bytes, modified: file.modified, contentRevision: file.contentRevision, download: '' }))
    }
    verify()
    if (!request.shareId || this.restoreDenied) throw new Error('分享已失效或不允许转存')
    return request
  }

  private async checkLogin(): Promise<void> {
    if (this.identity && (this.link.platform === 'baidu' || this.link.platform === 'pan115')) {
      const base = this.link.platform === 'baidu' ? 'https://pan.baidu.com/api/' : 'https://webapi.115.com/'
      if (this.identity !== await accountCookie(base, undefined, this.restoreBinding)) throw new Error('登录状态已变更，请重新打开分享')
      return
    }
    if (this.identity && await this.loginPair() !== this.identity) throw new Error('登录状态已变更，请重新打开分享')
  }

  // Requests with share credentials must never be redirected.
  private async shareRequest(url: string, headers: Record<string, string>, body: string): Promise<string> {
    const base = this.link.platform === 'quark' ? 'https://drive-pc.quark.cn/' : 'https://pc-api.uc.cn/'
    if (!url.startsWith(base)) throw new Error('网盘服务地址不匹配')
    await this.checkLogin()
    if (this.disposed) throw new Error('已停止')
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 9000, transferMs: 18000 } }
    } })
    this.shareClient = client
    try {
      const sent: Record<string, string> = {}
      for (const key of Object.keys(headers)) sent[key] = headers[key]
      if (this.sessionCookies.size) sent['Cookie'] = this.cookieHeader()
      const req = new rcp.Request(url, body ? 'POST' : 'GET', sent, body || undefined)
      const response = await client.fetch(req)
      if (this.disposed) throw new Error('已停止')
      if (response.statusCode === 401 || response.statusCode === 403) {
        if (!this.identity) {
          const text = (response.toString() ?? '').trim()
          let reply: QuarkEnvelope = {}
          if (text.length > 8 * 1024 * 1024) throw new Error('目录响应过大')
          if (text) {
            try { reply = JSON.parse(text) as QuarkEnvelope }
            catch { throw new Error('网盘返回的状态无效') }
          }
          this.checkReply(reply, response.statusCode)
        }
        this.loginRequired = response.statusCode === 401
        throw new Error(this.loginRequired ? '登录已过期，请重新登录' : '当前账号没有下载权限，请核对登录或在原网页下载')
      }
      if (response.statusCode === 429) throw new Error('请求过于频繁，请稍后重试')
      if (response.statusCode !== 200) throw new Error('网盘拒绝请求，状态码 ' + response.statusCode)
      for (const cookie of response.cookies ?? []) {
        if (['__pus', '__puus', '__pugs'].includes(cookie.name)) {
          if (!cookie.value || cookie.maxAge === 0) this.sessionCookies.delete(cookie.name)
          else if (/^[!-~]{1,4096}$/.test(cookie.value) && !cookie.value.includes(';')) {
            this.sessionCookies.set(cookie.name, cookie.value)
          }
        }
      }
      const text = response.toString() ?? ''
      if (text.length > 8 * 1024 * 1024) throw new Error('目录响应过大')
      return text
    } finally {
      this.shareClient = undefined
      client.close()
    }
  }

  private async read(url: string, headers: Record<string, string>, body: string = ''): Promise<string> {
    if (this.disposed) throw new Error('已停止')
    if (this.link.platform === 'quark' || this.link.platform === 'uc') return this.shareRequest(url, headers, body)
    const client = http.createHttp()
    this.request = client
    try {
      const result = await client.request(url, {
        method: body.length > 0 ? http.RequestMethod.POST : http.RequestMethod.GET, header: headers,
        extraData: body.length > 0 ? body : undefined, expectDataType: http.HttpDataType.STRING,
        usingCache: false, connectTimeout: 9000, readTimeout: 18000, maxLimit: 8 * 1024 * 1024
      })
      if (result.responseCode !== 200) throw new Error('服务返回 HTTP ' + result.responseCode)
      return result.result as string
    } finally {
      if (this.request === client) {
        this.request = undefined
        client.destroy()
      }
    }
  }
  private register(parent: string, files: DriveFile[]): DriveFile[] {
    if (this.disposed) throw new Error('已停止')
    // A Feijipan browse link cannot authorize a download. Only its checked
    // selection in ShareContent may return a URL, including a public one.
    if (!['aliyun', 'pan123', 'pikpak', 'weiyun', 'ilanzou'].includes(this.link.platform)) return files
    // A recursive scan may visit children before enqueueing their siblings.
    // Refreshing one folder revokes only that folder's previous grants.
    this.receipts.forEach((value: PublicReceipt, key: string) => {
      if (value.parent === parent) this.receipts.delete(key)
    })
    for (const file of files) {
      if (file.folder || !file.download) continue
      this.receipts.set(file.id, { parent, name: file.name, size: file.bytes, url: file.download })
    }
    return files
  }

  publicDownload(file: DriveFile): DriveSource {
    if (this.disposed) throw new Error('已停止')
    if (this.aliRoute?.fast) throw new Error(FAST_ONLY)
    if (file.folder || !file.download || !file.download.startsWith('https://') || !hostOf(file.download)) {
      throw new Error('网盘没有返回可用的文件地址')
    }
    const headers: Record<string, string> = {}
    const receipt = this.receipts.get(file.id)
    if (!receipt || receipt.name !== file.name || receipt.size !== file.bytes || receipt.url !== file.download) {
      throw new Error('分享内容已变化，请刷新目录后重新选择')
    }
    if (this.link.platform === 'pan123') return { url: receipt.url, headers: pan123Headers() }
    if (this.link.platform === 'ilanzou') {
      headers['Origin'] = 'https://www.ilanzou.com'
      headers['Referer'] = 'https://www.ilanzou.com/'
      headers['Accept-Language'] = 'zh-CN'
      headers['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
        '(KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36'
    }
    if (this.link.platform === 'aliyun') {
      headers['Referer'] = 'https://www.aliyundrive.com/'
      headers['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
        '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    }
    return { url: receipt.url, headers }
  }

  async pan123Download(file: DriveFile): Promise<DriveSource> {
    if (this.link.platform !== 'pan123' || this.pan123Content) throw new Error('请重新选择 123 分享文件')
    const ticket = this.publicDownload(file)
    const content = new Pan123Content()
    this.pan123Content = content
    try {
      const url = await content.resolve(ticket.url, file)
      this.publicDownload(file)
      return { url, headers: ticket.headers }
    } finally { this.pan123Content = undefined }
  }

  // Browsing is opt-in. A fork or a fresh full listing must never inherit a
  // partially consumed form from another directory.
  async firstLanzouPage(folder: string, current: () => boolean): Promise<DriveFile[]> {
    if (this.disposed || this.restoreBinding || this.link.platform !== 'lanzou' || !current()) {
      throw new Error('请重新打开分享')
    }
    this.extra?.cancel()
    const listing = new ExtraShares(this.link)
    this.extra = listing
    const files = await listing.firstLanzouPage(folder, current)
    if (this.disposed || this.extra !== listing || !current()) throw new Error('蓝奏分页已失效，请刷新目录')
    return files
  }

  hasMoreLanzou(): boolean {
    return !this.disposed && this.link.platform === 'lanzou' && this.extra?.hasMoreLanzou() === true
  }

  async nextLanzouPage(): Promise<DriveFile[]> {
    const listing = this.extra
    if (!listing || !this.hasMoreLanzou()) throw new Error('蓝奏分页已失效，请刷新目录')
    const files = await listing.nextLanzouPage()
    if (this.disposed || this.extra !== listing) throw new Error('蓝奏分页已失效，请刷新目录')
    return files
  }

  private async ctDirectory(folder: string, path: DriveFile[]): Promise<DriveFile[]> {
    if (folder && !this.extra) {
      // Reopening a nested view requires an unbroken, freshly listed path.
      if (!path.length || path.length > 64 || path[path.length - 1].id !== folder) throw new Error('请重新打开分享目录')
      const seen = new Set<string>()
      for (const step of path) {
        if (!step.folder || !/^[1-9]\d{0,31}$/.test(step.id) || seen.has(step.id)) throw new Error('请重新打开分享目录')
        seen.add(step.id)
      }
      let rows = await this.list('')
      for (const step of path) {
        const current = this.reselect([step], rows)[0]
        rows = await this.list(current.id)
      }
      return rows
    }
    if (!this.extra) this.extra = new ExtraShares(this.link, '', this.content)
    this.extra.checkCtPath(folder, path)
    return this.extra.list(folder)
  }

  async list(folder: string, path: DriveFile[] = []): Promise<DriveFile[]> {
    if (this.disposed) throw new Error('已停止')
    if (this.link.platform === 'aliyun') {
      const route = this.aliRoute
      if (!route) throw new Error('请检查阿里云盘分享链接')
      if (!route.fast) return this.register(folder, await this.ali(route.id, folder))
      if (folder || path.length) throw new Error(FAST_ONLY)
      this.fastVersion = ''
      const preview = await this.fastPreview(route.id)
      if (this.disposed) throw new Error('已停止')
      this.shareId = route.id
      this.fastVersion = preview.version
      this.restoreDenied = !!preview.file.restoreBlocked
      return [preview.file]
    }
    if (this.xunlei) {
      try { return await this.xunlei.list(folder, path) }
      finally { this.loginRequired = this.xunlei.loginRequired }
    }
    if (canList(this.link.platform)) {
      if (this.link.platform === 'ctfile') return this.ctDirectory(folder, path)
      if (this.link.platform === 'c139' && /[?&]linkCode=/.test(this.link.url)) {
        if (this.disposed) throw new Error('已停止')
        if (!this.extra) this.extra = new ExtraShares(this.link, '', undefined, this.restoreBinding)
        try {
          const rows = await this.extra.list(folder)
          if (this.disposed) throw new Error('已停止')
          this.shareId = this.extra.mobileId()
          return rows
        } catch (err) { throw this.contentError((err as Error).message) }
      }
      if (this.link.platform === 'pan115') {
        this.shareId = /\/s\/([a-z0-9]+)(?:[/?#]|$)/i.exec(this.link.url)?.[1] ?? ''
      }
      if (this.link.platform === 'baidu') {
        await this.checkLogin()
        if (this.disposed) throw new Error('已停止')
        if (folder && path.length && !this.extra?.knowsBaidu(folder)) return this.baiduPath(folder, path, false)
        if (!this.extra) this.extra = new ExtraShares(this.link, this.identity, undefined, this.restoreBinding)
        const rows = await this.extra.list(folder)
        await this.checkLogin()
        if (this.disposed) throw new Error('已停止')
        return rows
      }
      if (this.disposed) throw new Error('已停止')
      if (this.link.platform === 'wopan') {
        // Keep the same resolved share when browsing children or creating
        // a fresh download session. A short link must not change its target.
        this.unicom = this.unicom?.fork() ?? new WopanShare(this.link.url, this.link.code)
      }
      this.extra?.cancel()
      try {
        if (this.link.platform === 'wopan' && folder && !this.content) this.content = new ShareContent(this.link)
        if (this.link.platform === 'tianyi') this.loginRequired = false
        this.extra = new ExtraShares(this.link, '', this.content, this.restoreBinding, this.unicom)
        return this.register(folder, await this.extra.list(folder))
      } catch (error) {
        const message = (error as Error).message
        if (this.link.platform === 'wopan' || this.link.platform === 'tianyi') throw this.contentError(message)
        throw new Error(message)
      }
    }
    const share = /\/s\/([a-z0-9_-]+)/i.exec(this.link.url)
    if (!share) throw new Error('此地址需在网盘网页中打开')
    if (this.link.platform === 'quark' || this.link.platform === 'uc') return this.quark(share[1], folder)
    throw new Error('请使用网盘网页打开')
  }
  // Resolving a download never calls a save API.
  private async baiduDownload(file: DriveFile): Promise<DriveSource> {
    if (file.folder || !/^\d{1,32}$/.test(file.id)) throw new Error('请选择百度分享的文件')
    if (file.downloadBlocked) throw new Error('该分享不允许下载')
    const extra = this.extra
    if (!extra) throw new Error('分享内容已变化，请刷新目录后重新选择')
    if (!this.identity && !baiduMedia(file.download)) {
      this.loginRequired = true
      throw new Error('请先登录百度网盘')
    }
    const content = new BaiduContent()
    this.baiduContent = content
    try {
      await this.checkLogin()
      if (this.disposed) throw new Error('已停止')
      const original = await extra.baiduOwned(file)
      if (original) {
        await this.checkLogin()
        if (this.disposed || this.extra !== extra) throw new Error('已停止')
        return original
      }
      const address = await extra.baiduDownload(file)
      await this.checkLogin()
      if (this.disposed || this.extra !== extra) throw new Error('已停止')
      const headers = extra.baiduTransferHeaders(file)
      const url = await content.resolve(address, file.bytes, headers, file.name, () => this.checkLogin())
      await this.checkLogin()
      if (this.disposed) throw new Error('已停止')
      return { url, headers }
    } catch (error) {
      const message = (error as Error).message
      this.loginRequired = message === '登录已过期，请重新登录' || (!this.identity && message === '百度未允许直接读取该文件')
      throw new Error(message)
    } finally { this.baiduContent = undefined }
  }

  async direct(file: DriveFile): Promise<DriveSource> {
    if (this.restoreBinding) throw new Error('请重新打开分享')
    if (this.disposed) throw new Error('已停止')
    if (this.aliRoute?.fast) throw new Error(FAST_ONLY)
    if (this.xunlei) {
      try { return await this.xunlei.direct(file) }
      finally { this.loginRequired = this.xunlei.loginRequired }
    }
    if (this.content && this.extra) {
      try {
        const ticket = await this.extra.direct(file)
        if (this.disposed) throw new Error('已停止')
        return ticket
      } catch (error) { throw this.contentError((error as Error).message) }
    }
    if (this.link.platform === 'lanzou') {
      if (file.folder || !/^[a-zA-Z0-9_-]{2,128}$/.test(file.id)) throw new Error('请选择蓝奏分享中的文件')
      const lan = new LanzouContent()
      this.lanContent = lan
      try {
        return await lan.direct('https://' + hostOf(this.link.url) + '/' + file.id, this.link.code, file.name)
      } finally { this.lanContent = undefined }
    }
    if (this.link.platform === 'baidu') return this.baiduDownload(file)
    if (this.link.platform === 'pan115') {
      if (!this.identity || !this.shareId) throw new Error('请重新打开分享')
      const pan = new Pan115Content()
      this.panContent = pan
      try {
        await this.checkLogin()
        const ticket = await pan.direct(file, this.identity, this.shareId, this.link.code)
        await this.checkLogin()
        if (this.disposed) throw new Error('已停止')
        return ticket
      } catch (error) {
        const message = (error as Error).message
        this.loginRequired = message === '登录已过期，请重新登录'
        throw new Error(message)
      } finally { this.panContent = undefined }
    }
    return this.cookieDownload(file, false)
  }

  private checkReply(reply: QuarkEnvelope, httpStatus: number = 200): void {
    if (!reply || typeof reply !== 'object' || Array.isArray(reply)) throw new Error('网盘返回的状态无效')
    const code = providerNumber(reply.code, 0)
    const status = providerNumber(reply.status, 200)
    if (code === 429 || status === 429) throw new Error('请求过于频繁，请稍后重试')
    if (code === 14001 || code === 41020) throw new Error('分享凭据已失效，请刷新目录')
    if (code === 23018 && this.identity) throw new Error('当前账号没有直接下载权限')
    const loginCode = code === 401 || code === 31001 || code === 23018 || (!this.identity && code === 403)
    const loginStatus = status === 401 || (!this.identity && status === 403)
    if ((loginCode || loginStatus || httpStatus !== 200) && (loginCode || code === 0) && (loginStatus || status === 200)) {
      if (!this.identity) {
        if (!publicAllowed(reply) || !restoreAllowed(reply) || this.downloadDenied || this.restoreDenied) {
          throw new Error('网盘未批准请求，请核对分享和文件权限')
        }
        if (!challengeOnly(reply)) {
          // The user can still log in explicitly, but this is not a clean
          // guest limitation and must not trigger an automatic restore.
          this.loginRequired = httpStatus === 200
          throw new Error('网盘登录状态未确认，请刷新目录')
        }
      }
      this.loginRequired = true
      if (httpStatus !== 200) throw new Error('游客无法直接下载此文件，请登录后直下')
      throw new Error(this.identity ? '登录已过期，请重新登录' : '请先登录网盘')
    }
    if (code !== 0 || status !== 200 || httpStatus !== 200 ||
      (reply.success !== undefined && !['true', '1'].includes(String(reply.success).toLowerCase()))) {
      throw new Error('网盘未批准请求，请核对分享和文件权限')
    }
  }

  private async renewGrant(file: DriveFile, origin: QuarkOrigin): Promise<DriveSource> {
    // A recursive scan may have moved on to another directory. Re-read the
    // issuing parent once, under the same account, without saving a copy.
    await this.checkLogin()
    if (this.disposed || this.parents.get(file.id) !== origin) throw new Error('请重新打开分享')
    this.token = ''
    const fresh = this.reselect([file], await this.quark(this.shareId, origin.folder))[0]
    return this.cookieDownload(fresh, true)
  }

  private async cookieDownload(file: DriveFile, renewed: boolean): Promise<DriveSource> {
    const q = this.link.platform === 'quark'
    const issued = this.parents.get(file.id)
    if ((!q && this.link.platform !== 'uc') || file.folder || !file.id || !this.shareId || !issued ||
      issued.bytes !== file.bytes || issued.name !== file.name || issued.revision !== file.contentRevision ||
      issued.modified !== file.modified) throw new Error('缺少分享凭据，请刷新目录')
    if (file.downloadBlocked || issued.blocked || this.downloadDenied || this.deniedFolders.has(issued.folder)) {
      throw new Error('该分享不允许下载')
    }
    if (!file.grant || !this.token) {
      if (renewed) throw new Error('缺少分享凭据，请刷新目录')
      return this.renewGrant(file, issued)
    }
    const host = q ? 'drive-pc.quark.cn' : 'pc-api.uc.cn'
    const origin = q ? 'https://pan.quark.cn' : 'https://drive.uc.cn'
    const query = q ? 'pr=ucpro&fr=pc&sys=win32&ve=6.9.7.761' : 'pr=UCBrowser&fr=pc&sys=win32&ve=1.8.8'
    const body: GuestRequest = { fids: [file.id], fids_token: [file.grant], pwd_id: this.shareId, stoken: this.token }
    if (q) {
      body.speedup_session = ''
      body.token = ''
    }
    const agent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
      (q ? 'Chrome/130.0.0.0 Safari/537.36 QuarkPC/6.9.7.761 QuarkCloudDrivePC/6.9.7.761 quark-cloud-drive/2.5.40' :
        'uc-cloud-drive/1.8.8 Chrome/100.0.4896.160 Electron/18.3.5.16-b62cf9c50d Safari/537.36 Channel/ucpan_other_ch')
    const headers: Record<string, string> = { 'User-Agent': agent, 'Referer': origin + '/' }
    if (!q) headers['Sec-Ch-Ua'] = '"Not=A?Brand";v="99", "Chromium";v="100", "Google Chrome";v="100"'
    const requestHeaders: Record<string, string> = { 'Content-Type': 'application/json;charset=UTF-8', 'Origin': origin }
    for (const key of Object.keys(headers)) requestHeaders[key] = headers[key]
    const raw = await this.read('https://' + host + '/1/clouddrive/file/download?' + query, requestHeaders, JSON.stringify(body))
    const reply = JSON.parse(raw) as GuestResponse
    const code = providerNumber(reply.code, 0)
    if (!publicAllowed(reply)) throw new Error('该分享不允许下载')
    const mismatch = '下载地址或文件信息不匹配，请刷新后重试'
    if (Array.isArray(reply.data) && reply.data.length) {
      if (reply.data.length !== 1 || reply.data[0]?.fid !== file.id) throw new Error(mismatch)
      if (!publicAllowed(reply.data[0])) throw new Error('该分享不允许下载')
    }
    if (!renewed && providerNumber(reply.status, 200) === 200 && (code === 14001 || code === 41020)) {
      return this.renewGrant(file, issued)
    }
    this.checkReply(reply)
    if (!Array.isArray(reply.data)) throw new Error(mismatch)
    if (!reply.data.length) {
      if (!restoreAllowed(reply)) this.restoreDenied = true
      if (!renewed) return this.renewGrant(file, issued)
      if (!this.identity && (this.restoreDenied ||
        reply.code === undefined && reply.status === undefined && reply.success === undefined)) throw new Error(mismatch)
      throw new Error(this.identity ? '当前账号未获得下载地址' : '网盘未提供游客直链')
    }
    const row = reply.data[0]
    const url = row?.download_url || ''
    if (typeof url !== 'string' ||
      (file.contentRevision && row.md5 !== undefined && contentMd5(row.md5) !== file.contentRevision) ||
      !/^https:\/\/[a-z0-9.-]+(?::443)?\//i.test(url) || !hostOf(url).endsWith(q ? '.quark.cn' : '.uc.cn')) {
      throw new Error(mismatch)
    }
    const bytes = ticketLength(row, file, true)
    await this.checkLogin()
    if (this.sessionCookies.size) headers['Cookie'] = this.cookieHeader()
    return { url, headers, bytes }
  }

  private async quark(id: string, folder: string): Promise<DriveFile[]> {
    const q = this.link.platform === 'quark'
    const base = (q ? 'https://drive-pc.quark.cn' : 'https://pc-api.uc.cn') + '/1/clouddrive/'
    const query = '?pr=' + (q ? 'ucpro' : 'UCBrowser') + '&fr=pc'
    const origin = q ? 'https://pan.quark.cn' : 'https://drive.uc.cn'
    const headers: Record<string, string> = { 'Content-Type': 'application/json;charset=UTF-8',
      'Origin': origin, 'Referer': origin + '/', 'User-Agent': 'Mozilla/5.0 AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36' }
    if (!this.token) {
      const req: QuarkRequest = { pwd_id: id, passcode: this.link.code }
      if (q) req.support_visit_limit_private_share = true
      else req.share_for_transfer = true
      const raw = await this.read(base + 'share/sharepage/token' + query, headers, JSON.stringify(req))
      const token = JSON.parse(raw) as QuarkResponse
      this.checkReply(token)
      const auth = token.data
      if (!auth?.stoken) throw new Error('分享不可用或需要登录，请核对提取码')
      if (!restoreAllowed(auth) || !restoreAllowed(token)) this.restoreDenied = true
      if (!publicAllowed(auth) || !publicAllowed(token)) this.downloadDenied = true
      this.token = auth.stoken
      this.home = auth.first_fid || (q ? '' : '0')
    }
    if (!q) {
      headers['Origin'] = 'https://fast.uc.cn'
      headers['Referer'] = 'https://fast.uc.cn/'
    }
    this.shareId = id
    this.parent = folder || this.home
    const limit = q ? 100 : 50
    const url = base + (q ? 'share/sharepage/detail' : 'transfer_share/detail') + query +
      '&pwd_id=' + id + '&stoken=' + encodeURIComponent(this.token) + '&pdir_fid=' + encodeURIComponent(folder || this.home) +
      (q ? '&ver=2&_sort=file_type%3Aasc%2Cfile_name%3Aasc' : '&entry=ft&fetch_file_list=1&passcode=&_fetch_task=1&_fetch_share=1') +
      '&_fetch_total=1&_size=' + limit + '&_page='
    const out: DriveFile[] = []
    const seen = new Set<string>()
    let denied = this.downloadDenied || this.deniedFolders.has(folder)
    for (let page = 1; page <= 100; page++) {
      const reply = JSON.parse(await this.read(url + page, headers)) as QuarkResponse
      this.checkReply(reply)
      const data = reply.data
      if (!restoreAllowed(reply) || (data && !restoreAllowed(data)) ||
        (data?.detail_info && !restoreAllowed(data.detail_info))) this.restoreDenied = true
      if (!publicAllowed(reply) || (data && !publicAllowed(data)) ||
        (data?.detail_info && !publicAllowed(data.detail_info))) denied = true
      const entries = data?.list ?? data?.detail_info?.list
      if (!Array.isArray(entries)) throw new Error('网盘未返回目录，请通过网页核对分享状态')
      for (const f of entries) {
        if (typeof f?.fid !== 'string' || !f.fid.trim() || seen.has(f.fid)) {
          throw new Error('分享目录已变化，请刷新后重试')
        }
        seen.add(f.fid)
        const folder = quarkFolder(f)
        const size = folder ? undefined : quarkLength(f)
        if (!folder && size === undefined && (f.size !== undefined || f.fsize !== undefined)) {
          throw new Error('分享文件大小不匹配，请刷新后重试')
        }
        const file: DriveFile = { id: f.fid, name: f.file_name || f.fname, bytes: size ?? 0,
          modified: fileTime(f.updated_at ?? f.mtime), grant: f.share_fid_token, folder, download: '' }
        if (this.restoreDenied || !restoreAllowed(f)) file.restoreBlocked = true
        if (!publicAllowed(f)) file.downloadBlocked = true
        if (!folder) {
          if (size === undefined || size === 0) file.exactBytes = size === 0
          // Only UC publishes the original digest. Quark may use file IDs here.
          if (!q && f.md5 && contentMd5(f.md5)) file.contentRevision = contentMd5(f.md5)
          file.thumbnail = thumbnailUrl(this.link.platform, [f.thumbnail ?? '', f.thumb_url ?? '', f.thumbnail_url ?? ''])
        }
        out.push(file)
      }
      if (entries.length < limit) {
        for (const row of out) {
          if (denied) row.downloadBlocked = true
          if (this.restoreDenied) row.restoreBlocked = true
          if (row.folder) {
            if (row.downloadBlocked) this.deniedFolders.add(row.id)
          } else {
            this.parents.set(row.id, { folder, name: row.name, bytes: row.bytes, blocked: !!row.downloadBlocked,
              revision: row.contentRevision, modified: row.modified })
          }
        }
        return out
      }
    }
    throw new Error('目录过大，请在网页中继续')
  }
  // This endpoint is public even when a logged-in user confirms a save.
  // Use a fresh client without any session cookies or redirect handling.
  private async fastPreview(id: string): Promise<AliFastPreview> {
    if (this.disposed || this.shareClient) throw new Error('请稍后重新打开阿里快传')
    const request: AliRequest = { share_id: id }
    const headers: Record<string, string> = {
      'Content-Type': 'application/json', 'Referer': 'https://www.alipan.com/', 'Origin': 'https://www.alipan.com',
      'X-Canary': 'client=web,app=adrive,version=v0.0.1', 'X-Request-Id': util.generateRandomUUID(true),
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    }
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 9000, transferMs: 18000 } }
    } })
    this.shareClient = client
    let status = 0
    let data: Record<string, Object> = {}
    try {
      const url = 'https://api.aliyundrive.com/adrive/v1/share/getByAnonymous'
      const req = new rcp.Request(url, 'POST', headers, JSON.stringify(request))
      const buffer = new Uint8Array(1024 * 1024)
      let size = 0
      let exceeded = false
      req.destination = (chunk: ArrayBuffer) => {
        if (exceeded || this.disposed) return
        if (chunk.byteLength > buffer.length - size) {
          exceeded = true
          client.cancel()
          return
        }
        buffer.set(new Uint8Array(chunk), size)
        size += chunk.byteLength
      }
      status = (await client.fetch(req)).statusCode
      if (!this.disposed && !exceeded && (status === 200 || (status >= 400 && status < 500 && status !== 429))) {
        const raw = util.TextDecoder.create('utf-8').decodeToString(buffer.subarray(0, size))
        data = JSON.parse(raw) as Record<string, Object>
      }
    } catch {
      throw new Error(this.disposed ? '已停止' : FAST_INVALID)
    } finally {
      this.shareClient = undefined
      client.close()
    }
    if (this.disposed) throw new Error('已停止')
    if (status === 429) throw new Error('请求过于频繁，请稍后重试')
    return aliFastPackage(id, status, data)
  }

  private async ali(id: string, folder: string): Promise<DriveFile[]> {
    this.shareId = id
    const base = 'https://api.aliyundrive.com/'
    const headers: Record<string, string> = { 'Content-Type': 'application/json', 'Referer': 'https://www.alipan.com/' }
    if (!this.token) {
      const req: AliRequest = { share_id: id, share_pwd: this.link.code }
      const raw = await this.read(base + 'v2/share_link/get_share_token', headers, JSON.stringify(req))
      const grant = JSON.parse(raw) as AliList
      if (!restoreAllowed(grant)) this.restoreDenied = true
      this.token = grant.share_token
      if (!this.token) throw new Error('请核对分享链接和提取码')
    }
    headers['x-share-token'] = this.token
    const out: DriveFile[] = []
    const ids = new Set<string>()
    let permitted = true
    const seen = new Set<string>()
    let marker = ''
    for (let page = 0; page < 100; page++) {
      const req: AliRequest = { share_id: id, parent_file_id: folder || 'root', limit: 200,
        marker, fields: '*', url_expire_sec: 14400, order_by: 'name', order_direction: 'ASC' }
      const raw = await this.read(base + 'adrive/v2/file/list_by_share', headers, JSON.stringify(req))
      const result = JSON.parse(raw) as AliList
      if (!restoreAllowed(result)) this.restoreDenied = true
      if (!Array.isArray(result.items)) throw new Error('目录不可用，请在网页中打开')
      if (permitted && !aliOriginal(result)) {
        permitted = false
        for (const file of out) file.download = ''
      }
      for (const f of result.items) {
        if (!f.file_id || !f.name || ids.has(f.file_id) || !['file', 'folder'].includes(f.type)) {
          throw new Error('分享目录数据无效，请刷新后重试')
        }
        ids.add(f.file_id)
        // The generic url on a listing can point to a preview instead of the original.
        const url = f.type === 'file' && permitted && aliOriginal(f) ?
          publicContent('aliyun', f.download_url ?? '') : ''
        out.push({ id: f.file_id, name: f.name, folder: f.type === 'folder', bytes: f.size || 0,
          thumbnail: f.type === 'folder' ? undefined : thumbnailUrl('aliyun', [f.thumbnail ?? '']),
          modified: fileTime(f.updated_at), download: url })
        if (this.restoreDenied || !restoreAllowed(f)) out[out.length - 1].restoreBlocked = true
      }
      marker = result.next_marker
      if (!marker) return out
      if (seen.has(marker)) break
      seen.add(marker)
    }
    throw new Error('分页异常，请在网页中继续')
  }
}
