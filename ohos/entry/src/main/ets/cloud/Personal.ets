// AGPL-3.0-only. Personal-drive operations adapted from lib/data/providers/quark_uc.dart.
// The current app's ArkWeb session stays bound to a single HTTPS API origin.
import { Login, Adapter, RestoreRequest } from './drives/Protocol'
import { createAdapter } from './drives/Factory'
import { WebDisk } from './WebDisk'
import { CookieDrive } from './CookieDrive'
import { accountCookie, AccountStore } from './AccountStore'
import { checkShare, shareReceipt } from './ShareCapabilities'
import { rcp } from '@kit.RemoteCommunicationKit'
import { DriveFile, contentMd5, fileTime } from './Files'
import { providerContent, thumbnailUrl } from './ContentLinks'
import { hostOf } from '../core/Links'

interface CloudRow {
  updated_at?: number
  mtime?: number
  fid: string
  pdir_fid?: string | number
  file_name?: string
  fname?: string
  fsize?: number
  modify_time?: number
  md5?: string
  dir: boolean | number
  isdir: number
  size: number
  thumbnail?: string
  thumb_url?: string
  thumbnail_url?: string
  download_url?: string
  url?: string
}
interface Result {
  uid?: string | number
  status?: number | string
  task_status?: number | string
  task_id?: string
  finished_at?: number
  finish?: boolean
  list?: CloudRow[]
  fid?: string
  nickname?: string
  use_capacity?: number
  total_capacity?: number
  share_id?: string
  pwd_id?: string
  share_url?: string
  passcode?: string
  expired_type?: number
  url_type?: number
}
interface Envelope {
  status?: number | string
  code?: number | string
  success?: boolean
  data: Result
}
interface Mutation {
  fid?: string
  file_name?: string
  pdir_fid?: string
  dir_path?: string
  dir_init_lock?: boolean
  fids?: string[]
  filelist?: string[]
  exclude_fids?: string[]
  action_type?: number
  to_pdir_fid?: string
  fid_list?: string[]
  expired_type?: number
  title?: string
  url_type?: number
  public_search?: number
  support_error_code?: string[]
  share_id?: string
  passcode?: string
  pwd_id?: string
  stoken?: string
  fid_token_list?: string[]
  scene?: string
}

export class Personal {
  private readonly platform: string
  private readonly pinned?: string
  private readonly extra?: Adapter
  private readonly other?: CookieDrive
  private readonly disk?: WebDisk
  private readonly quark: boolean
  private readonly base: string
  private readonly origin: string
  private readonly query: string
  private closed: boolean = false
  private client?: rcp.Session
  private session: string = ''
  name: string = ''
  used: number = 0
  total: number = 0

  constructor(platform: string, login?: Login, cookie?: string) {
    this.platform = platform
    this.pinned = cookie
    if (login) {
      if (!login.access || login.platform !== platform) throw new Error('登录信息不匹配')
      this.extra = createAdapter(login)
    } else if (platform === 'baidu' || platform === 'pan115') this.other = new CookieDrive(platform, cookie)
    else if (platform === 'lanzou' || platform === 'ctfile') this.disk = new WebDisk(platform, cookie)
    else if (platform !== 'quark' && platform !== 'uc') throw new Error('未接入该网盘')
    this.quark = platform === 'quark'
    this.base = this.quark ? 'https://drive-pc.quark.cn/1/clouddrive/' : 'https://pc-api.uc.cn/1/clouddrive/'
    this.origin = this.quark ? 'https://pan.quark.cn' : 'https://drive.uc.cn'
    this.query = this.quark ? '?pr=ucpro&fr=pc' : '?pr=UCBrowser&fr=pc'
  }

  close(): void {
    this.extra?.close()
    this.other?.close()
    this.disk?.close()
    this.closed = true
    this.session = ''
    try { this.client?.cancel() } catch {}
  }

  uploadSpace(directory?: DriveFile): string {
    if (this.closed) return ''
    if (this.other && directory?.folder) return directory.grant ?? ''
    return this.disk?.uploadSpace() ?? ''
  }

  async verifyDestination(parent: string, destinationId: string): Promise<void> {
    if (this.closed || !this.other) throw new Error('请重新进入网盘')
    await this.other.verifyDestination(parent, destinationId)
  }

  async capacity(): Promise<void> {
    if (this.platform === 'baidu' && !this.closed) return this.connect(true)
    if (!this.extra || this.closed) return
    const q = await this.extra.capacity()
    if (q && !this.closed) {
      this.used = q.used
      this.total = q.total
    }
  }

  private agent(): string {
    return 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
      (this.quark ? 'Chrome/130.0.0.0 Safari/537.36 quark-cloud-drive/2.5.20' : 'Chrome/120.0.0.0 Safari/537.36')
  }

  private async send(path: string, more: string = '', body?: Mutation): Promise<Result> {
    if (this.closed) throw new Error('操作已取消')
    if (this.extra || this.other || this.disk) throw new Error('此网盘不支持该操作')
    const current = AccountStore.watching(this.quark ? 'quark' : 'uc')
    const cookie = await accountCookie(this.base, this.pinned)
    if (!cookie || this.closed || !current()) throw new Error('请先在该网盘的官方网页登录')
    if (this.session && this.session !== cookie) throw new Error('登录状态已变更，请重新打开网盘')
    this.session = cookie
    // The web profile is on the provider's own site. Never send the
    // clouddrive host's __puus or device identifiers there.
    const profile = path === 'account/info'
    const address = profile ? this.origin + '/account/info' : this.base + path + this.query + more
    const scoped = profile ? cookie.split(';').map((pair: string) => pair.trim())
      .find((pair: string) => /^__pus=/i.test(pair)) : cookie
    if (!scoped || (profile && (more || body))) throw new Error('身份查询无效')
    const headers: Record<string, string> = { 'Origin': this.origin, 'Referer': this.origin + '/',
      'User-Agent': this.agent(), 'Content-Type': 'application/json;charset=UTF-8', 'Cookie': scoped }
    const session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.client = session
    let raw = ''
    let status = 0
    try {
      const response = await session.fetch(new rcp.Request(address, body ? 'POST' : 'GET', headers,
        body ? JSON.stringify(body) : undefined))
      status = response.statusCode
      raw = response.toString() ?? ''
    } catch {
      throw new Error('连接网盘失败，请检查操作结果后再试')
    } finally {
      this.client = undefined
      session.close()
    }
    if (this.closed) throw new Error('操作已取消')
    if (!current() || cookie !== await accountCookie(this.base, this.pinned) || !current()) {
      throw new Error('登录状态已变更，请重新打开')
    }
    if (this.closed) throw new Error('操作已取消')
    if (status === 401) throw new Error('登录已过期，请重新登录')
    if (!raw || raw.length > 8 * 1024 * 1024) throw new Error('网盘未返回有效信息，请稍后重试')
    const response = JSON.parse(raw) as Envelope
    if (!response || typeof response !== 'object') throw new Error('网盘未返回有效信息')
    const state = response.status
    const code = response.code
    if (state === 401 || state === '401' || code === 31001 || code === '31001') {
      throw new Error('登录已过期，请重新登录')
    }
    const ok = code === 0 || code === '0'
    if (status !== 200) throw new Error('网盘未返回有效信息，请稍后重试')
    const accepted = profile ? response.success === true && (state === undefined || state === 200 || state === '200') :
      (state === 200 || state === '200' || (state === undefined && ok)) && response.success !== false
    if (!accepted || (code !== undefined && !ok)) {
      throw new Error('网盘拒绝了请求，请检查登录状态和账号权限')
    }
    if (!response.data || typeof response.data !== 'object' ||
      (Array.isArray(response.data) && path !== 'file/download')) throw new Error('网盘未返回有效操作结果')
    return response.data
  }

  // Called once for an explicit, isolated login after successfully reading
  // the native root. Never derive a user ID from a cookie or display name.
  async identify(): Promise<string> {
    if (this.closed) throw new Error('操作已取消')
    if (this.extra) return this.extra.identify()
    if (this.other) return this.other.identify()
    if (this.disk) return this.disk.identify()
    const info = await this.send('account/info')
    const id = info.uid
    return typeof id === 'string' || typeof id === 'number' && Number.isSafeInteger(id) ? String(id) : ''
  }

  async connect(includeQuota: boolean = false): Promise<void> {
    if (this.extra || (this.platform === 'baidu' && !includeQuota)) return
    const adapter = this.disk ?? this.other
    if (adapter) {
      if (this.disk) await this.disk.connect(includeQuota)
      else await adapter.connect()
      this.name = adapter.name
      this.used = adapter.used
      this.total = adapter.total
      return
    }
    const member = await this.send('member', '&fetch_subscribe=true&_ch=home')
    this.name = member.nickname ?? ''
    this.used = Number(member.use_capacity) || 0
    this.total = Number(member.total_capacity) || 0
  }

  async list(parent: string, firstPageOnly: boolean = false): Promise<DriveFile[]> {
    if (this.extra) return this.extra.list(parent)
    if (this.disk) return this.disk.list(parent)
    if (this.other) return this.other.list(parent, firstPageOnly)
    const files: DriveFile[] = []
    const ids = new Set<string>()
    const count = this.quark ? 100 : 50
    for (let page = 1; page <= 100; page++) {
      const data = await this.send('file/sort', '&pdir_fid=' + encodeURIComponent(parent || '0') +
        '&_page=' + page + '&_size=' + count + '&_fetch_total=1&_sort=file_type%3Aasc%2Cupdated_at%3Adesc')
      if (!Array.isArray(data.list)) throw new Error('无法读取网盘目录')
      for (const row of data.list) {
        if (row.pdir_fid !== undefined && (typeof row.pdir_fid !== 'string' && row.pdir_fid !== 0 ||
          (String(row.pdir_fid) || '0') !== (parent || '0'))) throw new Error('文件所在目录已变化，请刷新')
        if (typeof row.fid !== 'string' || !row.fid || ids.has(row.fid)) {
          throw new Error('网盘目录已变化，请刷新')
        }
        ids.add(row.fid)
        const folder = row.dir === true || row.dir === 1 || row.isdir === 1
        const size = Number(row.size ?? row.fsize)
        const file: DriveFile = { name: row.file_name || row.fname || '', id: row.fid,
          bytes: Number.isSafeInteger(size) && size > 0 ? size : 0, download: '',
          modified: fileTime(row.updated_at ?? row.modify_time ?? row.mtime), folder }
        // Quark can return an identifier that does not describe the original bytes.
        const digest = !this.quark && !folder ? contentMd5(row.md5 ?? '') : ''
        if (digest && (row.fsize === undefined || Number(row.fsize) === size)) file.md5 = digest
        if (!folder) file.thumbnail = thumbnailUrl(this.quark ? 'quark' : 'uc',
          [row.thumbnail ?? '', row.thumb_url ?? '', row.thumbnail_url ?? ''])
        files.push(file)
      }
      if (data.list.length < count) return files
    }
    throw new Error('目录文件数超限，请使用网页')
  }

  private async finish(result: Result): Promise<Result> {
    let info = result
    const id = result.task_id
    for (let i = 0; i <= 20; i++) {
      const state = String(info.status)
      const task = String(info.task_status)
      if (info.task_id && info.task_id !== id) throw new Error('网盘返回了其他任务的结果')
      if (['3', '4'].includes(state) || ['3', '4'].includes(task)) throw new Error('网盘操作失败')
      if (info.finish === true || !id || state === '2' || task === '2' || (info.finished_at ?? 0) > 0) return info
      if (i === 20) break
      await new Promise<void>((resolve) => setTimeout(resolve, 750))
      info = await this.send('task', '&task_id=' + encodeURIComponent(id) + '&retry_index=0')
    }
    throw new Error('网盘仍在处理，请稍后刷新，勿重复提交')
  }

  async writeName(parent: string, name: string, target?: DriveFile, destinationId: string = ''): Promise<void> {
    name = name.trim()
    if (!name || /[\/\\\x00-\x1f]/.test(name) || name === '.' || name === '..') throw new Error('文件名无效')
    if (target?.space) throw new Error('无法重命名网盘空间')
    if (target?.readOnly) throw new Error('此空间仅供浏览')
    if (this.extra) return this.extra.writeName(parent, name, target)
    if (this.disk) return this.disk.writeName(parent, name, target)
    if (this.other) return this.other.writeName(parent, name, target, destinationId)
    if (target) {
      await this.finish(await this.send('file/rename', '', { fid: target.id, file_name: name }))
    } else {
      const result = await this.send('file', '', { pdir_fid: parent || '0', file_name: name, dir_path: '', dir_init_lock: false })
      if (!result.fid) throw new Error('创建结果未知，请刷新目录确认')
    }
  }

  private selection(items: DriveFile[]): string[] {
    if (items.some((f: DriveFile) => f.readOnly)) throw new Error('此空间仅供浏览')
    const ids = items.map((item: DriveFile) => item.id)
    if (items.some((f: DriveFile) => f.space) || !ids.length || ids.length > 100 || new Set(ids).size !== ids.length ||
      ids.some((id: string) => !id || id === '0' || id === '/')) throw new Error('请选择 1 至 100 个不同的文件或目录')
    return ids
  }

  async move(items: DriveFile[], folder: string, destinationId: string = ''): Promise<void> {
    const ids = this.selection(items)
    if (!folder || ids.includes(folder)) throw new Error('目标目录无效')
    if (this.extra) return this.extra.change(items, folder)
    if (this.disk) return this.disk.move(items, folder)
    if (this.other) return this.other.move(items, folder, destinationId)
    await this.finish(await this.send('file/move', '', { action_type: 1, to_pdir_fid: folder,
      filelist: ids, exclude_fids: [] }))
  }

  async remove(items: DriveFile[]): Promise<void> {
    const ids = this.selection(items)
    if (this.extra) return this.extra.change(items)
    if (this.disk) return this.disk.remove(items)
    if (this.other) return this.other.remove(items)
    await this.finish(await this.send('file/delete', '', { action_type: 2, filelist: ids, exclude_fids: [] }))
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    if (this.closed || request.platform !== this.platform || !destination ||
      request.items.some((file: DriveFile) => !!file.restoreBlocked)) throw new Error('请重新打开分享')
    if (this.extra) return this.extra.restore(request, destination)
    if (this.platform === 'baidu' && this.other) return this.other.restore(request, destination)
    if (!['pan115', 'quark', 'uc'].includes(this.platform)) throw new Error('此网盘不支持转存分享')
    await this.saveBatch(request.items, request.token, request.shareId, request.parent, request.code, destination)
    return []
  }

  async saveBatch(items: DriveFile[], grant: string, share: string, parent: string, code: string = '',
    destination: string = '0'): Promise<void> {
    if (this.other) return this.other.receive(items, share, code, destination)
    if (!items.length || items.length > 100 || new Set(items.map((f: DriveFile) => f.id)).size !== items.length) {
      throw new Error('请选择 1 至 100 个不同的文件或目录')
    }
    if (!grant || !share || items.some((f: DriveFile) => !f.id || !f.grant)) {
      throw new Error('转存凭据缺失，请重新打开分享')
    }
    const result = await this.send('share/sharepage/save', '', { pwd_id: share, stoken: grant, pdir_fid: parent,
      to_pdir_fid: destination, fid_list: items.map((f: DriveFile) => f.id),
      fid_token_list: items.map((f: DriveFile) => f.grant!), scene: 'link' })
    if (!result.task_id) throw new Error('未收到任务号，请回到网盘核对')
    await this.finish(result)
  }

  downloadHeaders(url: string): Record<string, string> {
    if (this.closed) return {}
    if (this.other) return this.other.downloadHeaders(url)
    if (this.extra) return this.extra.downloadHeaders(url)
    if (this.disk) return this.disk.downloadHeaders(url)
    if (!this.session || !providerContent(url, [this.quark ? 'quark.cn' : 'uc.cn'])) return {}
    const headers: Record<string, string> = { 'User-Agent': this.agent(), 'Origin': this.origin, 'Referer': this.origin + '/' }
    const cookies = this.session.split(';').map((pair: string) => pair.trim())
      .filter((pair: string) => /^__(?:pus|puus|pugs)=[!-~]+$/.test(pair)).join('; ')
    if (cookies) headers['Cookie'] = cookies
    return headers
  }

  async transferMd5(item: DriveFile): Promise<string> {
    if (this.other && this.platform === 'baidu') return this.other.transferMd5(item)
    return contentMd5(item.md5 ?? '')
  }

  async direct(item: DriveFile): Promise<string> {
    if (item.folder) throw new Error('请选择文件')
    if (this.extra) return this.extra.direct(item)
    if (this.disk) return this.disk.direct(item)
    if (this.other) return this.other.direct(item)
    const data = await this.send('file/download', '&sys=win32&ve=' + (this.quark ? '3.23.2' : '1.6.1'), { fids: [item.id] })
    const rows = (Array.isArray(data) ? data : [data]) as CloudRow[]
    const row = rows.find((entry: CloudRow) => entry.fid === item.id) ?? (rows.length === 1 && !rows[0].fid ? rows[0] : undefined)
    const url = row?.download_url || row?.url || ''
    if (!url.startsWith('https://') || !hostOf(url) || (row?.size !== undefined && item.bytes > 0 &&
      Number(row.size) !== item.bytes)) throw new Error('网盘未返回匹配的 HTTPS 直链')
    return url
  }

  async share(item: DriveFile, pass: string, days: number = 7): Promise<string> {
    return this.shareBatch([item], pass, days)
  }

  async shareBatch(items: DriveFile[], pass: string, days: number = 7): Promise<string> {
    if (items.some((f: DriveFile) => f.readOnly || f.space)) throw new Error('不能分享此空间')
    if (this.closed) throw new Error('操作已取消')
    if (this.extra) return this.extra.share(items, pass, days)
    if (this.other) return this.other.share(items, pass, days)
    if (this.disk) throw new Error('此网盘不支持限时加密分享')
    const platform = this.quark ? 'quark' : 'uc'
    checkShare(platform, items, pass, days)
    const op: Mutation = { fid_list: items.map((f: DriveFile) => f.id), title: items[0].name,
      expired_type: days === 1 ? 2 : days === 7 ? 3 : 4, url_type: 2, passcode: pass }
    if (this.quark) op.support_error_code = ['41060']
    else op.public_search = 0
    const task = await this.finish(await this.send('share', '', op))
    if (!task.share_id) throw new Error('没有返回分享编号，请在网页中核对')
    const conflict = (reply: Result): boolean =>
      (reply.expired_type !== undefined && Number(reply.expired_type) !== op.expired_type) ||
      (reply.url_type !== undefined && Number(reply.url_type) !== 2) ||
      (reply.passcode !== undefined && reply.passcode !== pass)
    const failure = '分享结果未确认，请到网盘官网检查或取消分享，勿重复创建'
    if (conflict(task)) throw new Error(failure)
    const info = await this.send('share/password', '', { share_id: task.share_id })
    if (conflict(info) || (!info.share_url && !info.pwd_id)) throw new Error(failure)
    // The write returns a private task ID. The external link can have a distinct pwd_id.
    const link = info.share_url || this.origin + '/s/' + info.pwd_id
    if (!link.startsWith(this.origin + '/') || hostOf(link) !== hostOf(this.origin)) throw new Error('分享域名异常')
    return shareReceipt(platform, pass, days, { id: info.pwd_id, url: link, password: info.passcode,
      invalid: info.share_id !== undefined && info.share_id !== task.share_id })
  }
}
