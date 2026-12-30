// AGPL-3.0-only. Personal-drive operations adapted from lib/data/providers/quark_uc.dart.
// The current app's ArkWeb session stays bound to a single HTTPS API origin.
import { Login, Adapter, RestoreRequest } from './drives/Protocol'
import { ReadBudget, recoverRead } from './drives/ReadRetry'
import { createAdapter } from './drives/Factory'
import { Pan123 } from './drives/Pan123'
import { WebEdit, WebDisk } from './WebDisk'
import { CookieDrive } from './CookieDrive'
import { QuarkFast } from './QuarkFast'
import { UcContent, UcMedia, UcQuality, UcVersion, ucAllowed, ucSelect, ucVideo } from './UcContent'
import { accountCookie, AccountStore, CopyBinding } from './AccountStore'
import { checkShare, shareName, ShareOptions, shareReceipt } from './ShareCapabilities'
import { rcp } from '@kit.RemoteCommunicationKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import { DriveFile, DriveSource, QuarkMetadata, contentMd5, fileTime, quarkFolder, quarkLength, ticketLength } from './Files'
import { providerContent, publicAllowed, thumbnailUrl } from './ContentLinks'
import { hostOf } from '../core/Links'

function ucTicketDigest(raw: Object | undefined): string {
  if (raw === undefined || raw === null || raw === 0) return ''
  if (typeof raw === 'string') {
    const text = raw.trim().toLowerCase()
    if (['', '0', 'null', 'none', 'undefined', '-', 'n/a', 'na'].includes(text)) return ''
    const hex = /^(?:md5\s*[:=]\s*)?["']?([0-9a-f]{32})["']?$/.exec(text)
    if (hex) return hex[1]
    const encoded = raw.trim()
    if (/^[A-Za-z0-9+/]{22}={0,2}$/.test(encoded)) {
      try {
        const bytes = new util.Base64Helper().decodeSync(encoded.padEnd(24, '='))
        if (bytes.length === 16) {
          let value = ''
          for (let i = 0; i < bytes.length; i++) value += bytes[i].toString(16).padStart(2, '0')
          return value
        }
      } catch {}
    }
  }
  throw new Error('网盘返回的文件校验值无效，请刷新后重试')
}

interface CloudRow extends QuarkMetadata {
  updated_at?: number
  mtime?: number
  fid: string
  pdir_fid?: string | number
  file_name?: string
  fname?: string
  modify_time?: number
  md5?: string
  thumbnail?: string
  thumb_url?: string
  thumbnail_url?: string
  download_url?: string
  url?: string
}
interface SaveReceipt {
  save_as_top_fids?: string[]
}
interface Result extends UcMedia {
  allow_download?: boolean
  save_as?: SaveReceipt
  uid?: string | number
  status?: number | string
  task_status?: number | string
  task_id?: string
  finished_at?: number
  finish?: boolean
  list?: CloudRow[]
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
  resolutions?: string
  supports?: string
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
  private readonly login?: Login
  private readonly binding?: CopyBinding
  private readonly bound?: () => boolean
  private readonly extra?: Adapter
  private readonly other?: CookieDrive
  private readonly disk?: WebDisk
  private workspace?: string
  private readonly quark: boolean
  private readonly base: string
  private readonly origin: string
  private readonly query: string
  private closed: boolean = false
  private client?: rcp.Session
  private waiting: Set<() => void> = new Set()
  private session: string = ''
  private fastRequest?: QuarkFast
  private ucProbes: Set<UcContent> = new Set()
  // Zero means the adapter only exposes complete directory listings.
  readonly loginPageSize: number
  name: string = ''
  used: number = 0
  total: number = 0

  constructor(platform: string, login?: Login, cookie?: string, binding?: CopyBinding) {
    this.platform = platform
    this.pinned = cookie
    this.binding = binding
    if (binding !== undefined) {
      this.bound = AccountStore.watchCopy(binding, platform, cookie)
      if (login && (cookie !== undefined || !AccountStore.valid(login, binding))) {
        throw new Error('登录状态已变更，请重新打开网盘')
      }
    }
    if (login) {
      if (!login.access || login.platform !== platform) throw new Error('登录信息不匹配')
      this.login = login
      this.extra = createAdapter(login)
    } else if (platform === 'baidu' || platform === 'pan115') this.other = new CookieDrive(platform, cookie, binding)
    else if (platform === 'lanzou' || platform === 'ctfile') this.disk = new WebDisk(platform, cookie, binding)
    else if (platform !== 'quark' && platform !== 'uc') throw new Error('未接入该网盘')
    this.quark = platform === 'quark'
    this.loginPageSize = platform === 'uc' ? 50 : (this.quark || platform === 'baidu' ? 100 : 0)
    this.base = this.quark ? 'https://drive-pc.quark.cn/1/clouddrive/' : 'https://pc-api.uc.cn/1/clouddrive/'
    this.origin = this.quark ? 'https://pan.quark.cn' : 'https://drive.uc.cn'
    this.query = this.quark ? '?pr=ucpro&fr=pc' : '?pr=UCBrowser&fr=pc'
  }

  // Use the browsing account's exact credentials, including legacy web
  // sessions. An independent adapter lets Stop cancel pagination or direct().
  forkReader(): Personal {
    if (this.closed || this.binding !== undefined ||
      (this.login ? !AccountStore.valid(this.login) : !this.pinned)) {
      throw new Error('登录状态已变更，请重新打开网盘')
    }
    const reader = new Personal(this.platform, this.login, this.pinned)
    if (this.platform === 'pan123') {
      if (!(this.extra instanceof Pan123) || !(reader.extra instanceof Pan123)) {
        reader.close()
        throw new Error('请重新打开 123 网盘')
      }
      reader.extra.inheritKinds(this.extra)
    }
    if (this.platform === 'ctfile') reader.workspace = this.readWorkspace() || this.workspace
    return reader
  }

  async downloadSelection(path: DriveFile[], selected: DriveFile[], current: () => boolean): Promise<DriveFile[]> {
    const check = (): void => {
      if (this.closed || !current()) throw new Error('已停止')
    }
    check()
    if (this.platform === 'ctfile') {
      await this.connect()
      check()
      const space = this.readWorkspace()
      if (!space || path.some((folder: DriveFile) => folder.spaceId !== space) ||
        selected.some((row: DriveFile) => row.spaceId !== space)) {
        throw new Error('存储空间已变更，请刷新目录')
      }
    }
    // Family IDs are local to a reader. Other adapters need the parent
    // listing to issue fresh download grants. Stateless IDs need no extra I/O.
    const scoped = path[0]?.space || path.some((row: DriveFile) => row.id.startsWith('@'))
    if (!scoped && !['pan123', 'weiyun', 'wopan', 'aliyun', 'ctfile'].includes(this.platform)) return selected
    const rows: Map<string, DriveFile> = new Map()
    const key = (row: DriveFile): string => (row.folder ? 'd:' : 'f:') + row.id
    const read = async (parent: string): Promise<void> => {
      check()
      const files = await this.list(parent)
      check()
      rows.clear()
      for (const file of files) {
        const id = key(file)
        if (rows.has(id)) throw new Error('目录内容重复，请刷新后重试')
        rows.set(id, file)
      }
    }
    const confirm = (before: DriveFile, target: boolean = false): DriveFile => {
      const fresh = rows.get(key(before))
      if (!fresh || !before.id || fresh.name !== before.name || fresh.downloadBlocked ||
        fresh.spaceId !== before.spaceId || !!fresh.space !== !!before.space || !!fresh.readOnly !== !!before.readOnly ||
        fresh.listedParent !== before.listedParent || (target && fresh.listedVersion !== before.listedVersion) ||
        (!before.folder && (fresh.bytes !== before.bytes || fresh.modified !== before.modified ||
          fresh.contentRevision !== before.contentRevision || fresh.md5 !== before.md5 ||
          (before.exactBytes !== false && fresh.exactBytes === false)))) {
        throw new Error('目录或文件已变化，请刷新后重试')
      }
      return fresh
    }
    await read(scoped ? '@spaces' : path.length ? path[path.length - 1].id : '0')
    if (scoped) {
      for (const folder of path) await read(confirm(folder).id)
    }
    return selected.map((row: DriveFile) => row.downloadBlocked ? row : confirm(row, true))
  }

  close(): void {
    this.extra?.close()
    this.other?.close()
    this.disk?.close()
    this.fastRequest?.close()
    this.ucProbes.forEach((probe: UcContent) => probe.cancel())
    this.closed = true
    this.session = ''
    this.waiting.forEach((resume: () => void) => resume())
    try { this.client?.cancel() } catch {}
  }

  readWorkspace(): string {
    return this.disk?.readSpace() ?? ''
  }

  uploadSpace(directory?: DriveFile): string {
    if (this.closed || this.bound && !this.bound()) return ''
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

  private agent(path: string = ''): string {
    if (this.platform === 'uc') {
      const browser = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      if (['member', 'file/sort', 'file/download'].includes(path)) {
        return browser + 'uc-cloud-drive/1.6.1 Chrome/100.0.4896.160 Electron/18.3.5.16-b62cf9c50d Safari/537.36 Channel/ucpan_other_ch'
      }
      return browser + 'Chrome/120.0.0.0 Safari/537.36'
    }
    return 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
      (this.quark ? 'Chrome/130.0.0.0 Safari/537.36 quark-cloud-drive/2.5.20' : 'Chrome/120.0.0.0 Safari/537.36')
  }

  private async send(path: string, more: string = '', body?: Mutation, budget?: ReadBudget): Promise<Result> {
    if (this.closed) throw new Error('操作已取消')
    if (this.extra || this.other || this.disk) throw new Error('此网盘不支持该操作')
    // quark_uc.dart marks only file/download as postJsonRead. No task
    // polling, sharing, fast transfer, mutation or media conversion retries.
    const read = path === 'file/sort' && !body || path === 'file/download' && body &&
      Object.keys(body).length === 1 && body.fids?.length === 1 && !!body.fids[0] ? budget : undefined
    const current = this.bound ?? AccountStore.watching(this.quark ? 'quark' : 'uc')
    const cookie = await accountCookie(this.base, this.pinned, this.binding)
    if (read && !read.current()) throw new Error('操作已取消')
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
      'User-Agent': this.agent(path), 'Content-Type': 'application/json;charset=UTF-8', 'Cookie': scoped }
    const session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.client = session
    let raw = ''
    let status = 0
    try {
      const payload = body ? JSON.stringify(body) : undefined
      const send = (): Promise<rcp.Response> =>
        session.fetch(new rcp.Request(address, body ? 'POST' : 'GET', headers, payload))
      let response: rcp.Response | undefined
      let failure: Error | undefined
      try { response = await send() }
      catch (error) {
        if (!read || !(error as BusinessError)?.code) throw error as Error
        failure = error as Error
      }
      if (read && (!response || [408, 425, 500, 502, 503, 504].includes(response.statusCode))) {
        response = await recoverRead({ budget: read, waiting: this.waiting, send,
          active: (): boolean => !this.closed && this.client === session && current() && this.session === cookie,
          confirm: async (): Promise<boolean> => cookie === await accountCookie(this.base, this.pinned, this.binding)
        }, response, failure)
      }
      if (!response) throw new Error('网盘未返回有效信息')
      status = response.statusCode
      raw = response.toString() ?? ''
    } catch {
      if (read && (this.closed || !read.current())) throw new Error('操作已取消')
      if (read && !current()) throw new Error('登录状态已变更，请重新打开')
      throw new Error('连接网盘失败，请检查操作结果后再试')
    } finally {
      if (this.client === session) this.client = undefined
      session.close()
    }
    if (this.closed || read && !read.current()) throw new Error('操作已取消')
    if (!current() || cookie !== await accountCookie(this.base, this.pinned, this.binding) || !current()) {
      throw new Error('登录状态已变更，请重新打开')
    }
    if (this.closed || read && !read.current()) throw new Error('操作已取消')
    if (status === 401) throw new Error('登录已过期，请重新登录')
    if (status === 429) throw new Error('请求过于频繁，请稍后再试')
    if (!raw || raw.length > 8 * 1024 * 1024) throw new Error('网盘未返回有效信息，请稍后重试')
    const response = JSON.parse(raw) as Envelope
    if (!response || typeof response !== 'object') throw new Error('网盘未返回有效信息')
    const state = response.status
    const code = response.code
    if (state === 429 || state === '429' || code === 429 || code === '429') throw new Error('请求过于频繁，请稍后再试')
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
    if (path === 'file/sort' && !publicAllowed(response)) response.data.allow_download = false
    if ((path === 'file/download' || path === 'file/v2/play') &&
      !(this.quark ? publicAllowed(response) : ucAllowed(response))) throw new Error('网盘不允许下载此文件')
    return response.data
  }

  // Check the authenticated profile for isolated logins and copy destinations.
  // Never derive a user ID from a cookie or display name.
  async identify(): Promise<string> {
    if (this.bound && !this.bound()) throw new Error('登录状态已变更，请重新打开网盘')
    if (this.closed) throw new Error('操作已取消')
    if (this.extra) return this.extra.identify()
    if (this.other) return this.other.identify()
    if (this.disk) return this.disk.identify()
    const info = await this.send('account/info')
    const id = info.uid
    return typeof id === 'string' || typeof id === 'number' && Number.isSafeInteger(id) ? String(id) : ''
  }

  async connect(includeQuota: boolean = false, workspace?: string): Promise<void> {
    if (this.bound && !this.bound()) throw new Error('登录状态已变更，请重新打开网盘')
    if (this.extra || (this.platform === 'baidu' && !includeQuota)) return
    const adapter = this.disk ?? this.other
    if (adapter) {
      if (this.disk) {
        if (this.platform === 'ctfile') {
          // A refreshed reader must either re-open its chosen space or
          // fail closed. A default-space change cannot redirect the job.
          const target = workspace ?? this.workspace
          await this.disk.connect(includeQuota, target)
          this.workspace = this.disk.readSpace()
        } else await this.disk.connect(includeQuota)
      } else await adapter.connect()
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
    if (this.bound && !this.bound()) throw new Error('登录状态已变更，请重新打开网盘')
    if (this.extra) return this.extra.list(parent)
    if (this.disk) {
      if (this.platform === 'ctfile' && parent === '@spaces') return this.disk.spaces()
      return this.disk.list(parent)
    }
    if (this.other) return this.other.list(parent, firstPageOnly, this.bound ?? AccountStore.watching(this.platform))
    const files: DriveFile[] = []
    const ids = new Set<string>()
    const count = this.loginPageSize
    const budget: ReadBudget = { attempts: 0, waited: 0, current: this.bound ?? AccountStore.watching(this.platform) }
    for (let page = 1; page <= 100; page++) {
      const data = await this.send('file/sort', '&pdir_fid=' + encodeURIComponent(parent || '0') +
        '&_page=' + page + '&_size=' + count + '&_fetch_total=1&_sort=file_type%3Aasc%2Cupdated_at%3Adesc',
        undefined, firstPageOnly ? undefined : budget)
      if (!Array.isArray(data.list)) throw new Error('无法读取网盘目录')
      for (const row of data.list) {
        if (row.pdir_fid !== undefined && (typeof row.pdir_fid !== 'string' && row.pdir_fid !== 0 ||
          (String(row.pdir_fid) || '0') !== (parent || '0'))) throw new Error('文件所在目录已变化，请刷新')
        if (typeof row.fid !== 'string' || !row.fid || ids.has(row.fid)) {
          throw new Error('网盘目录已变化，请刷新')
        }
        ids.add(row.fid)
        const folder = quarkFolder(row)
        const size = folder ? undefined : quarkLength(row)
        const file: DriveFile = { name: row.file_name || row.fname || '', id: row.fid,
          bytes: size ?? 0, download: '',
          modified: fileTime(row.updated_at ?? row.modify_time ?? row.mtime), folder }
        if (!folder && (size === undefined || size === 0)) file.exactBytes = size === 0
        if (!folder && size === undefined && (row.size !== undefined || row.fsize !== undefined)) file.downloadBlocked = true
        if (!publicAllowed(data) || !publicAllowed(row)) file.downloadBlocked = true
        // Quark can return an identifier that does not describe the original bytes.
        const digest = !this.quark && !folder ? contentMd5(row.md5 ?? '') : ''
        if (digest && !file.downloadBlocked) file.md5 = digest
        if (!folder) file.thumbnail = thumbnailUrl(this.quark ? 'quark' : 'uc',
          [row.thumbnail ?? '', row.thumb_url ?? '', row.thumbnail_url ?? ''])
        files.push(file)
      }
      if (firstPageOnly || data.list.length < count) return files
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

  async writeName(parent: string, name: string, target?: DriveFile, destinationId: string = '',
    created?: (id: string) => void): Promise<void> {
    name = name.trim()
    if (!name || /[\/\\\x00-\x1f]/.test(name) || name === '.' || name === '..') throw new Error('文件名无效')
    if (target?.space) throw new Error('无法重命名网盘空间')
    if (target?.readOnly) throw new Error('此空间仅供浏览')
    if (this.extra) return this.extra.writeName(parent, name, target, created)
    if (this.disk) return this.disk.writeName(parent, name, target)
    if (this.other) return this.other.writeName(parent, name, target, destinationId, created)
    if (target) {
      await this.finish(await this.send('file/rename', '', { fid: target.id, file_name: name }))
    } else {
      const result = await this.send('file', '', { pdir_fid: parent || '0', file_name: name, dir_path: '', dir_init_lock: false })
      if (typeof result.fid !== 'string' || !result.fid || result.fid === parent) throw new Error('创建结果未知，请刷新目录确认')
      created?.(result.fid)
    }
  }

  private selection(items: DriveFile[]): string[] {
    if (items.some((f: DriveFile) => f.readOnly)) throw new Error('此空间仅供浏览')
    const ids = items.map((item: DriveFile) => item.id)
    if (items.some((f: DriveFile) => f.space) || !ids.length || ids.length > 100 || new Set(ids).size !== ids.length ||
      ids.some((id: string) => !id || id === '0' || id === '/')) throw new Error('请选择 1 至 100 个不同的文件或目录')
    return ids
  }

  async moveFolders(path: DriveFile[], current: () => boolean): Promise<DriveFile[]> {
    if (this.closed || this.platform !== 'ctfile' || !this.disk) throw new Error('请重新选择城通空间')
    return this.disk.moveFolders(path, current)
  }

  async createMoveFolder(path: DriveFile[], name: string, current: () => boolean): Promise<void> {
    if (this.closed || this.platform !== 'ctfile' || !this.disk) throw new Error('请重新选择城通空间')
    await this.disk.createMoveFolder(path, name, current)
  }

  async move(items: DriveFile[], folder: string, destinationId: string = '', edit?: WebEdit): Promise<void> {
    const ids = this.selection(items)
    // CTFile checks the target against the selected workspace as well as its folder ID.
    if (!folder || (this.platform !== 'ctfile' && ids.includes(folder))) throw new Error('目标目录无效')
    if (this.extra) return this.extra.change(items, folder)
    if (this.disk) return this.disk.move(items, folder, edit)
    if (this.other) return this.other.move(items, folder, destinationId)
    await this.finish(await this.send('file/move', '', { action_type: 1, to_pdir_fid: folder,
      filelist: ids, exclude_fids: [] }))
  }

  async remove(items: DriveFile[], edit?: WebEdit): Promise<void> {
    const ids = this.selection(items)
    if (this.extra) return this.extra.change(items)
    if (this.disk) return this.disk.remove(items, edit)
    if (this.other) return this.other.remove(items)
    await this.finish(await this.send('file/delete', '', { action_type: 2, filelist: ids, exclude_fids: [] }))
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    if (this.closed || request.platform !== this.platform || !destination ||
      request.items.some((file: DriveFile) => !!file.restoreBlocked)) throw new Error('请重新打开分享')
    if (this.extra) return this.extra.restore(request, destination)
    if (this.platform === 'baidu' && this.other) return this.other.restore(request, destination)
    if (!['pan115', 'quark', 'uc'].includes(this.platform)) throw new Error('此网盘不支持转存分享')
    return this.saveBatch(request.items, request.token, request.shareId, request.parent, request.code, destination)
  }

  async saveBatch(items: DriveFile[], grant: string, share: string, parent: string, code: string = '',
    destination: string = '0'): Promise<string[]> {
    if (this.other) {
      await this.other.receive(items, share, code, destination)
      return []
    }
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
    const task = await this.finish(result)
    const ids = task.save_as?.save_as_top_fids ?? result.save_as?.save_as_top_fids
    if (ids === undefined) return []
    if (!Array.isArray(ids) || ids.length !== items.length || new Set<string>(ids).size !== ids.length ||
      ids.some((id: string) => typeof id !== 'string' || !/^[a-zA-Z0-9_-]{1,512}$/.test(id) ||
        id === '0' || id === destination)) throw new Error('未确认转存文件标识，请刷新目录核对')
    return ids
  }

  downloadHeaders(url: string): Record<string, string> {
    if (this.bound && !this.bound()) return {}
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

  // Invoked only by a download action on a verified personal-drive entry.
  // Playback, background URL renewal, and cross-drive copies must not send messages.
  async download(item: DriveFile, fast: boolean, current: () => boolean, create: boolean = true): Promise<DriveSource> {
    if (this.closed || !current()) throw new Error('下载已停止')
    if (!this.quark || !fast || this.binding || !this.pinned || item.folder || item.downloadBlocked) {
      return this.direct(item, false, current)
    }
    const valid = AccountStore.watching('quark')
    const active = (): boolean => !this.closed && valid() && current()
    const cookie = await accountCookie(this.base, this.pinned)
    if (!active() || !cookie || cookie !== this.pinned || this.session && this.session !== cookie) {
      throw new Error('登录状态已变更，请重新打开网盘')
    }
    this.session = cookie
    const request = new QuarkFast(cookie, active)
    this.fastRequest = request
    try {
      const ticket = await request.resolve(item, create)
      if (!active() || cookie !== await accountCookie(this.base, this.pinned) || !active()) {
        throw new Error('登录状态已变更，请重新打开网盘')
      }
      if (ticket) return ticket
    } finally {
      this.fastRequest = undefined
      request.close()
    }
    const source = await this.direct(item, false, current)
    source.fastReason = request.reason
    return source
  }

  private async ucSource(url: string, expected: number | undefined, video: boolean, mp4: boolean,
    active: () => boolean): Promise<DriveSource> {
    const cookie = this.session
    const check = async (): Promise<void> => {
      if (!cookie || !active() || this.closed || cookie !== await accountCookie(this.base, this.pinned, this.binding) ||
        this.closed || !active() || this.session !== cookie) throw new Error('登录状态已变更，请重新打开网盘')
    }
    await check()
    if (this.closed || !active()) throw new Error('登录状态已变更，请重新打开网盘')
    const headers = this.downloadHeaders(url)
    const content = new UcContent()
    this.ucProbes.add(content)
    try {
      const bytes = await content.probe(url, headers, expected, video, mp4)
      await check()
      return { url, headers, bytes }
    } finally { this.ucProbes.delete(content) }
  }

  private async ucTrack(file: DriveFile, quality?: UcQuality): Promise<UcVersion> {
    if (this.platform !== 'uc' || this.binding || !this.pinned || !ucVideo(file)) {
      throw new Error('请在个人网盘中选择可下载的视频')
    }
    const data = await this.send('file/v2/play', '', {
      fid: file.id, resolutions: 'low,normal,high,super,2k,4k', supports: 'fmp4_av,m3u8'
    })
    return ucSelect(data, file, quality)
  }

  // The confirmation dialog receives quality metadata, never a reusable URL.
  async ucQuality(file: DriveFile): Promise<UcQuality> {
    return (await this.ucTrack(file)).quality
  }

  async ucVersion(file: DriveFile, quality: UcQuality): Promise<DriveSource> {
    const active = AccountStore.watching('uc')
    const version = await this.ucTrack(file, quality)
    return this.ucSource(version.url, version.quality.size, true, true, active)
  }

  async direct(item: DriveFile, playback: boolean = false, current: () => boolean = () => true): Promise<DriveSource> {
    if (item.folder || item.downloadBlocked) throw new Error('请选择可下载的文件')
    if (this.other) return this.other.direct(item, '', playback && this.platform === 'baidu', current)
    const adapter = this.extra ?? this.disk
    if (adapter) {
      const url = await adapter.direct(item)
      return { url, headers: this.downloadHeaders(url) }
    }
    const valid = this.bound ?? AccountStore.watching(this.platform)
    const active = (): boolean => valid() && current()
    const data = await this.send('file/download', '&sys=win32&ve=' + (this.quark ? '3.23.2' : '1.6.1'),
      { fids: [item.id] }, { attempts: 0, waited: 0, current: active })
    const rows = (Array.isArray(data) ? data : [data]) as CloudRow[]
    const matches = rows.filter((entry: CloudRow) => entry?.fid === item.id)
    const row = matches.length === 1 ? matches[0] : rows.length === 1 &&
      (rows[0]?.fid === undefined || rows[0]?.fid === '') ? rows[0] : undefined
    const url = row?.download_url || row?.url || ''
    if (!row || !item.id || typeof url !== 'string' || !url.startsWith('https://') || !hostOf(url)) {
      throw new Error('网盘未返回匹配的 HTTPS 直链')
    }
    const bytes = ticketLength(row, item, false)
    if (!(this.quark ? publicAllowed(row) : ucAllowed(row))) throw new Error('网盘不允许下载此文件')
    if (!this.quark) {
      const digest = ucTicketDigest(row.md5)
      const expected = contentMd5(item.md5 ?? '')
      if (digest && expected && digest !== expected) throw new Error('文件校验值不匹配，请刷新后重试')
      const video = ucVideo(item)
      const length = bytes ?? (item.bytes > 0 || item.exactBytes === true ? item.bytes : undefined)
      if (length !== 0 && (video || digest || expected)) return this.ucSource(url, length, video, false, active)
    }
    return { url, headers: this.downloadHeaders(url), bytes }
  }

  async shareLink(parent: string, item: DriveFile, code: string, changePassword: boolean): Promise<string> {
    if (this.closed || this.binding || !this.disk || item.space || item.readOnly) {
      throw new Error('请选择当前账号中的可分享文件或文件夹')
    }
    return this.disk.shareLink(parent, item, code, changePassword)
  }

  async share(item: DriveFile, pass: string, days: number = 7, options?: ShareOptions): Promise<string> {
    return this.shareBatch([item], pass, days, options)
  }

  async shareBatch(items: DriveFile[], pass: string, days: number = 7, options?: ShareOptions): Promise<string> {
    if (items.some((f: DriveFile) => f.readOnly || f.space)) throw new Error('不能分享此空间')
    if (this.closed) throw new Error('操作已取消')
    if (this.extra) return this.extra.share(items, pass, days, options)
    if (this.other) return this.other.share(items, pass, days, options)
    if (this.disk) throw new Error('此网盘不支持限时加密分享')
    const platform = this.quark ? 'quark' : 'uc'
    checkShare(platform, items, pass, days, options)
    const op: Mutation = { fid_list: items.map((f: DriveFile) => f.id), title: shareName(items, options?.title),
      expired_type: days === 0 ? 1 : days === 1 ? 2 : days === 7 ? 3 : 4, url_type: options?.access === 'public' ? 1 : 2 }
    if (pass) op.passcode = pass
    if (this.quark) op.support_error_code = ['41060']
    else op.public_search = 0
    const task = await this.finish(await this.send('share', '', op))
    if (!task.share_id) throw new Error('没有返回分享编号，请在网页中核对')
    const conflict = (reply: Result): boolean =>
      (reply.expired_type !== undefined && Number(reply.expired_type) !== op.expired_type) ||
      (reply.url_type !== undefined && Number(reply.url_type) !== op.url_type) ||
      (reply.passcode !== undefined && reply.passcode !== pass)
    const failure = '分享结果未确认，请到网盘官网检查或取消分享，勿重复创建'
    if (conflict(task)) throw new Error(failure)
    const info = await this.send('share/password', '', { share_id: task.share_id })
    if (conflict(info) || (!info.share_url && !info.pwd_id)) throw new Error(failure)
    // The write returns a private task ID. The external link can have a distinct pwd_id.
    const link = info.share_url || this.origin + '/s/' + info.pwd_id
    if (!link.startsWith(this.origin + '/') || hostOf(link) !== hostOf(this.origin)) throw new Error('分享域名异常')
    return shareReceipt(platform, pass, days, { id: info.pwd_id, url: link, password: info.passcode,
      invalid: info.share_id !== undefined && info.share_id !== task.share_id }, options)
  }
}
