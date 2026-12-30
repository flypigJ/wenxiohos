// Personal file operations from ctfile_web.dart, ctfile.dart and uploads/lanzou_upload.dart.
// The session belongs to one provider and one account for the lifetime of a directory tree.
import { rcp } from '@kit.RemoteCommunicationKit'
import { accountCookie, AccountStore, CopyBinding } from './AccountStore'
import { DriveFile, exactLength, fileTime } from './Files'
import { independentContent, lanzouHost, providerContent, thumbnailUrl } from './ContentLinks'
import { LanzouContent, LanzouTicket } from './LanzouContent'
import { hostOf } from '../core/Links'

type Fields = Record<string, Object>

// A single confirmation covers one selection. CTFile submits the whole batch
// once, whereas Lanzou submits one item at a time and stops on a lost reply.
export interface WebEdit {
  source: DriveFile[]
  destination: DriveFile[]
  current: () => boolean
  submitted: number
  confirmed: number
  consumed?: boolean
  cancelled?: boolean
  progress?: (confirmed: number, total: number) => void
}

function field(row: Fields, key: string): string {
  const v = row[key]
  return typeof v === 'number' || typeof v === 'string' ? String(v) : ''
}

function folderId(id: string, ct: boolean): string {
  if (id === '0') return ct ? 'd0' : '-1'
  if (ct ? !/^d[1-9]\d*$/.test(id) : !/^d:\d{1,24}$/.test(id)) throw new Error('目录标识异常')
  return ct ? id : id.slice(2)
}

function fileId(item: DriveFile, ct: boolean): string {
  if (item.folder) return folderId(item.id, ct)
  if (ct ? !/^f[1-9]\d*$/.test(item.id) : !/^f:\d{1,24}$/.test(item.id)) throw new Error('文件标识异常')
  return ct ? item.id : item.id.slice(2)
}

function sizeOf(size: string): number {
  const m = /^([\d.]+)\s*([KMGT]?)/i.exec(size.trim())
  if (!m) return 0
  const n = Math.round(Number(m[1]) * Math.pow(1024, ' KMGT'.indexOf(m[2].toUpperCase())))
  return Number.isSafeInteger(n) ? n : 0
}

const SHARE_STALE = '文件或目录已变化，请刷新后重新选择'
const SHARE_INVALID = '分享信息未确认，请到网盘官网核对'
const SHARE_SPACE = '仅可在本人可写的城通空间中分享'
const SHARE_ACCOUNT = '登录状态已变更，请重新打开网盘'

function webReply(row: Fields, listing: boolean = false): boolean {
  if (!row || typeof row !== 'object' || Array.isArray(row) || row['error'] ||
    (row['errors'] && (!Array.isArray(row['errors']) || (row['errors'] as Object[]).length))) return false
  for (const key of ['success', 'ok', 'state']) {
    if (row[key] !== undefined && row[key] !== true && field(row, key) !== '1') return false
  }
  for (const key of ['errno', 'error_code', 'failed_count']) {
    if (row[key] !== undefined && field(row, key) !== '0') return false
  }
  if (['error', 'failed', 'failure', 'rejected', 'cancelled', 'canceled'].includes(field(row, 'status').toLowerCase())) return false
  return (row['code'] === undefined || ['200', '0'].includes(field(row, 'code'))) &&
    (row['zt'] === undefined || field(row, 'zt') === '1' || (listing && field(row, 'zt') === '2'))
}

function checkCtPacket(data: Fields, content?: Fields): void {
  if (field(data, 'code') !== '200' || !webReply(data)) throw new Error(SHARE_INVALID)
  if (!content) return
  if (!webReply(content) || (data['share_links'] !== undefined && content['share_links'] !== undefined)) {
    throw new Error(SHARE_INVALID)
  }
  for (const key of ['passcode', 'workspace_id', 'id', 'fid', 'ids', 'folder_id', 'target_workspace_id',
    'target_folder_id', 'job_id', 'operation_status', 'background']) {
    if (data[key] !== undefined && content[key] !== undefined && field(data, key) !== field(content, key)) {
      throw new Error(SHARE_INVALID)
    }
  }
}

function ctFlag(value: Object, expected: boolean): boolean {
  return value === expected || value === (expected ? 1 : 0) || value === (expected ? '1' : '0') || value === String(expected)
}

function ctAllowsWrite(row: Fields): boolean {
  return (row['read_only'] === undefined || ctFlag(row['read_only'], false)) &&
    (row['can_write'] === undefined || ctFlag(row['can_write'], true))
}

function ctWritable(row: Fields, user: string): boolean {
  return !!user && field(row, 'owner_id') === user && ctAllowsWrite(row)
}

function ctCanMove(row: Fields, user: string): boolean {
  return ctAllowsWrite(row) && (row['owner_id'] === undefined || field(row, 'owner_id') === user) &&
    (row['can_move'] === undefined || ctFlag(row['can_move'], true))
}

function ctSnapshot(item: DriveFile): DriveFile {
  if (!item.name || !item.id || !item.spaceId || item.readOnly || typeof item.folder !== 'boolean') {
    throw new Error(SHARE_STALE)
  }
  return { id: item.id, folder: item.folder, name: item.name, bytes: item.bytes, exactBytes: item.exactBytes,
    modified: item.modified, space: item.space, spaceId: item.spaceId, download: '' }
}

function ctMatch(item: DriveFile, actual: DriveFile | undefined, space: string, ancestor: boolean = false): void {
  if (!actual || actual.spaceId !== space || actual.readOnly || actual.space || item.space ||
    actual.id !== item.id || actual.folder !== item.folder || actual.name !== item.name ||
    (!ancestor && (actual.bytes !== item.bytes || actual.modified !== item.modified ||
      actual.exactBytes !== item.exactBytes))) throw new Error(SHARE_STALE)
}

function ctMoveName(name: string): string {
  return name.normalize('NFC').toLowerCase()
}

function ctDirectory(path: DriveFile[], space: string): string {
  if (path.length > 128) throw new Error(SHARE_STALE)
  const seen = new Set<string>()
  for (const folder of path) {
    if (!folder.folder || folder.id === '0' || folder.space || folder.spaceId !== space || seen.has(folder.id)) {
      throw new Error(SHARE_STALE)
    }
    folderId(folder.id, true)
    seen.add(folder.id)
  }
  return path.length ? path[path.length - 1].id : '0'
}

function ctCheckMoveReply(reply: Fields, body: Fields, job: string): void {
  for (const key of ['workspace_id', 'target_workspace_id', 'target_folder_id', 'ids']) {
    if (reply[key] !== undefined && field(reply, key) !== body[key]) throw new Error(SHARE_STALE)
  }
  if (reply['job_id'] !== undefined && (job || (reply['job_id'] !== '' && reply['job_id'] !== null)) &&
    (!/^[a-zA-Z0-9_.:-]{1,256}$/.test(job) || job === '0' ||
    field(reply, 'job_id') !== job)) throw new Error(SHARE_STALE)
  if (reply['operation'] !== undefined && field(reply, 'operation') !== 'move') throw new Error(SHARE_STALE)
  const state = field(reply, 'operation_status') || field(reply, 'status')
  if (state && !['completed', 'success', '200', '0'].includes(state) &&
    !(job && ['queued', 'running', 'processing'].includes(state))) throw new Error(SHARE_STALE)
}

function ctSpaceName(row: Fields): string {
  return field(row, 'name') || (ctFlag(row['is_private'], true) ? '私有空间' : '公开空间')
}

function ctSpaceOrder(row: Fields): number {
  return (ctFlag(row['is_default'], true) ? 0 : 2) + (ctFlag(row['is_private'], true) ? 1 : 0)
}

function shareCode(values: Object[]): string {
  let pass = ''
  for (const value of values) {
    if (value === undefined || value === '') continue
    if ((typeof value !== 'string' && typeof value !== 'number') || !/^[a-zA-Z0-9]{1,12}$/.test(String(value)) ||
      (pass && pass !== String(value))) throw new Error(SHARE_INVALID)
    pass = String(value)
  }
  return pass
}

function webShareText(url: string, pass: string): string {
  return pass ? url + ' 提取码：' + pass : url
}

function ctShareText(data: Fields, id: string, workspace: string): string {
  const links = data['share_links'] as Fields[]
  if (!Array.isArray(links) || links.length !== 1) throw new Error(SHARE_INVALID)
  const row = links[0]
  if (!webReply(row) || field(row, 'id') !== id) throw new Error(SHARE_INVALID)
  for (const source of [data, row]) {
    if ((source['workspace_id'] !== undefined && field(source, 'workspace_id') !== workspace) ||
      (source['ids'] !== undefined && field(source, 'ids') !== id) ||
      (source['fid'] !== undefined && field(source, 'fid') !== id)) throw new Error(SHARE_INVALID)
  }
  let url = field(row, 'url')
  if (url.length > 768 || /[\s\\\x00-\x1f\x7f]/.test(url)) throw new Error(SHARE_INVALID)
  const suffix = /(?:\?(?:p|code|pwd|pass|password|passcode|pass_code|accessCode)=|#)([a-zA-Z0-9]{1,12})$/.exec(url)
  if (suffix) url = url.slice(0, suffix.index)
  const route = /^https:\/\/([a-z0-9.-]+)\/(?:#\/)?(f|file|d|dir|s)\/([a-zA-Z0-9]+(?:[-_][a-zA-Z0-9]+)*)\/?$/.exec(url)
  if (!route || !providerContent('https://' + route[1] + '/', ['ctfile.com', 'ctfile.cn', '400gb.com', '545c.com', 'pipipan.com']) ||
    route[3].length > 512 || (route[2] !== 's' && route[2][0] !== id[0])) throw new Error(SHARE_INVALID)
  // For CTFile's numeric file/dir routes the second segment is the object
  // number. An opaque share slug is bound by the single id in the receipt.
  const parts = route[3].split('-')
  const number = parts[1] || parts[0]
  if (route[2] !== 's' && /^\d+$/.test(number) && number !== id.slice(1)) throw new Error(SHARE_INVALID)
  const pass = shareCode([row['passcode'], data['passcode'], suffix ? suffix[1] : ''])
  return webShareText(url, pass)
}

function lanAddress(info: Fields, folder: boolean): string {
  const raw = field(info, folder ? 'new_url' : 'f_id')
  if (!raw) throw new Error('蓝奏未返回文件访问链接')
  if (/^https?:\/\//.test(raw)) return raw
  let base = field(info, 'is_newd') || 'https://pan.lanzoui.com'
  if (!base.includes('://')) base = 'https://' + base
  return base.replace(/\/$/, '') + '/' + raw.replace(/^\//, '')
}

function lanReceipt(data: Fields, folder: boolean, id: string): Fields {
  const info: Fields = data['info'] && typeof data['info'] === 'object' ? data['info'] as Fields : {}
  for (const row of [data, info]) {
    if (!webReply(row)) throw new Error(SHARE_INVALID)
    for (const key of (folder ? ['folder_id', 'fol_id', 'id'] : ['file_id', 'id'])) {
      if (row[key] !== undefined && field(row, key) !== id) throw new Error(SHARE_INVALID)
    }
  }
  return info
}

function lanItemId(item: DriveFile): string {
  if (item.space || item.readOnly || !item.name || typeof item.folder !== 'boolean' ||
    !(item.folder ? /^d:[1-9]\d{0,23}$/ : /^f:[1-9]\d{0,23}$/).test(item.id)) throw new Error(SHARE_STALE)
  return fileId(item, false)
}

function lanMatch(rows: Map<string, DriveFile>, item: DriveFile): DriveFile {
  lanItemId(item)
  const live = rows.get(item.id)
  if (!live || live.name !== item.name || live.folder !== item.folder || live.readOnly || live.space ||
    (!live.folder && (live.bytes !== item.bytes || live.modified !== item.modified ||
      live.exactBytes !== item.exactBytes))) throw new Error(SHARE_STALE)
  return live
}

function lanIndex(rows: DriveFile[]): Map<string, DriveFile> {
  const entries = new Map<string, DriveFile>()
  for (const row of rows) entries.set(row.id, row)
  return entries
}

export class WebDisk {
  private readonly pinned?: string
  private readonly binding?: CopyBinding
  private readonly bound?: () => boolean
  private ct: boolean
  private endpoint: string
  private cookie: string = ''
  private token: string = ''
  private workspace: string = ''
  private available: Fields[] = []
  private connection: number = 0
  private ownsWorkspace: boolean = false
  private user: string = ''
  private closed: boolean = false
  private client?: rcp.Session
  private lanContent?: LanzouContent
  private issued?: LanzouTicket
  private sharing: boolean = false
  private editing: boolean = false
  name: string
  used: number = 0
  total: number = 0

  constructor(id: string, cookie?: string, binding?: CopyBinding) {
    this.pinned = cookie
    this.binding = binding
    if (id !== 'lanzou' && id !== 'ctfile') throw new Error('未接入该网盘')
    if (binding !== undefined) this.bound = AccountStore.watchCopy(binding, id, cookie)
    this.ct = id === 'ctfile'
    this.name = this.ct ? '城通网盘' : '蓝奏云'
    this.endpoint = this.ct ? 'https://api.ctfile.com/v4/' : 'https://pc.woozooo.com/'
  }

  close(): void {
    this.closed = true
    this.lanContent?.cancel()
    this.issued = undefined
    this.token = ''
    this.user = ''
    this.available = []
    this.cookie = ''
    try { this.client?.cancel() } catch {}
  }

  private ensureActive(): void {
    if (this.closed) throw new Error('操作已取消')
    if (this.bound && !this.bound()) throw new Error('登录状态已变更，请重新打开网盘')
  }

  private async call(path: string, fields: Fields, before?: () => void, moveSpace?: string): Promise<Fields> {
    const connection = this.connection
    const cookie = await accountCookie(this.endpoint, this.pinned, this.binding)
    this.ensureActive()
    if (connection !== this.connection) throw new Error('存储空间已变更，请刷新目录')
    if (this.cookie && this.cookie !== cookie) throw new Error('登录状态已变更，请重新打开网盘')
    if (!cookie) throw new Error('请先登录网盘')
    this.cookie = cookie
    const headers: Record<string, string> = { 'Accept': 'application/json', 'Accept-Language': 'zh-CN',
      'Referer': this.ct ? 'https://my.ctfile.com/' : this.endpoint + 'mydisk.php?item=files&action=index',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36' }
    let body: string
    if (this.ct) {
      headers['Content-Type'] = 'application/json'
      if (path === 'user/auth/exchange-token') headers['Cookie'] = cookie
      else {
        if (!this.token) throw new Error('请先登录城通网盘')
        headers['Authorization'] = 'Bearer ' + this.token
        if (path.startsWith('file/') && path !== 'file/bulk/status') {
          if (!this.workspace) throw new Error('未选择存储空间')
          if (!path.startsWith('file/browse/') && !this.uploadSpace()) throw new Error('此空间仅供浏览')
          // Never switch the source session. Only guarded target browsing
          // and explicit folder creation can address a second owned space.
          if (moveSpace !== undefined && (!before || !this.uploadSpace() ||
            !['file/browse/list', 'file/manage/create-folder'].includes(path) ||
            !this.available.some((row: Fields) => field(row, 'id') === moveSpace && ctWritable(row, this.user)))) {
            throw new Error(SHARE_STALE)
          }
          fields['workspace_id'] = moveSpace ?? this.workspace
        }
      }
      body = JSON.stringify(fields)
    } else {
      const uid = /(?:^|;\s*)ylogin=(\d{1,20})(?:;|$)/.exec(cookie)?.[1]
      if (!uid) throw new Error('请先登录蓝奏云')
      headers['Content-Type'] = 'application/x-www-form-urlencoded; charset=utf-8'
      headers['Cookie'] = cookie
      path = 'doupload.php?uid=' + uid
      body = Object.keys(fields).map((k: string) => k + '=' + encodeURIComponent(String(fields[k]))).join('&')
    }
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.client = client
    try {
      const request = new rcp.Request(this.endpoint + path, 'POST', headers, body)
      if (before) before()
      const reply = await client.fetch(request)
      this.ensureActive()
      if (connection !== this.connection) throw new Error('存储空间已变更，请刷新目录')
      if (reply.statusCode === 401) throw new Error('登录已过期，请重新登录')
      if (reply.statusCode !== 200) throw new Error('请求未完成，请回到官网核对')
      const text = reply.toString() ?? ''
      if (text.length > 8 * 1024 * 1024) throw new Error('目录响应过大')
      const data = JSON.parse(text.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Fields
      if (this.ct) {
        if (Number(data['code']) === 401) throw new Error('登录已过期，请重新登录')
        if (Number(data['code']) !== 200) throw new Error('城通请求失败，请检查登录与空间权限')
        const content = data['data'] as Fields
        if (before) checkCtPacket(data, content)
        else if (path === 'workspace/manage/list' && (!webReply(data) || (content && !webReply(content)))) {
          throw new Error('城通存储空间列表异常')
        }
        if (content) for (const k of Object.keys(content)) data[k] = content[k]
        if (data['success'] === false) throw new Error('城通操作失败，请刷新文件列表')
      } else if (data['zt'] === 9 || data['zt'] === '9') {
        throw new Error('登录已过期，请重新登录')
      } else if (Number(data['zt']) !== 1 &&
        !(Number(data['zt']) === 2 && (fields['task'] === 5 || fields['task'] === 47))) {
        throw new Error('蓝奏请求未完成，请在官网核对')
      }
      return data
    } finally {
      if (this.client === client) this.client = undefined
      client.close()
    }
  }

  async identify(): Promise<string> {
    this.ensureActive()
    if (this.ct) return this.readSpace() ? this.user : ''
    const cookie = await accountCookie(this.endpoint, this.pinned, this.binding)
    this.ensureActive()
    if (!this.cookie || this.cookie !== cookie || this.closed) throw new Error('登录状态已变更')
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 4000, transferMs: 6500 } }
    } })
    this.client = client
    try {
      const response = await client.fetch(new rcp.Request(this.endpoint + 'mydisk.php?item=files&action=index', 'GET',
        { 'Cookie': cookie, 'Referer': this.endpoint + 'mydisk.php', 'Origin': 'https://pc.woozooo.com' }))
      if (this.closed || this.cookie !== cookie || await accountCookie(this.endpoint, this.pinned, this.binding) !== cookie) {
        throw new Error('登录状态已变更，请重新打开网盘')
      }
      this.ensureActive()
      if (response.statusCode === 401) throw new Error('登录已过期，请重新登录')
      if (response.statusCode !== 200) return ''
      const html = response.toString() ?? ''
      if (html.length > 2 * 1024 * 1024) return ''
      // Only the dashboard's own upload configuration is an identity
      // source. Never execute the page, read links/filenames, or fall back
      // to ylogin when the server asks for interactive verification.
      const scripts = /<script(?:\s[^>]*)?>([\s\S]*?)<\/script\s*>/ig
      const ids = new Set<string>()
      let block = scripts.exec(html)
      while (block) {
        const script = block[1]
        if (/\b(?:var|let|const)\s+(?:uploadVei|vei)\s*=\s*['"][\w-]{1,128}['"]/.test(script)) {
          const route = /(?:\b(?:var|let|const)\s+api\s*=|\burl\s*:)\s*['"]\/?doupload\.php\?uid=([1-9]\d{0,19})['"]/g
          let found = route.exec(script)
          while (found) { ids.add(found[1]); found = route.exec(script) }
        }
        block = scripts.exec(html)
      }
      return ids.size === 1 ? Array.from(ids)[0] : ''
    } finally {
      this.client = undefined
      client.close()
    }
  }

  async connect(checkPresence: boolean = false, workspace?: string): Promise<void> {
    this.ensureActive()
    if (!this.ct) {
      // Opening a drive already verifies its root. A background status
      // check only needs the official dashboard's own identity metadata.
      if (!checkPresence) return
      const cookie = await accountCookie(this.endpoint, this.pinned, this.binding)
      if (this.closed || (this.cookie && this.cookie !== cookie)) throw new Error('登录状态已变更')
      const expected = /(?:^|;\s*)ylogin=([1-9]\d{0,19})(?:;|$)/.exec(cookie)?.[1]
      if (!expected) throw new Error('暂时无法确认蓝奏云登录状态')
      this.cookie = cookie
      // A cookie is only a consistency check, never a substitute for the
      // authenticated ID. Challenges and template changes remain pending.
      if (await this.identify() !== expected) throw new Error('暂时无法确认蓝奏云登录状态')
      return
    }
    // Clear the previous selection before any await. A failed reopen must
    // never leave a stale workspace available as a write destination.
    const connection = ++this.connection
    this.issued = undefined
    this.workspace = ''
    this.available = []
    this.ownsWorkspace = false
    this.token = ''
    this.used = 0
    this.total = 0
    this.name = '城通网盘'
    if (workspace !== undefined && !/^[1-9]\d{0,31}$/.test(workspace)) throw new Error('城通空间标识无效')
    const auth = await this.call('user/auth/exchange-token', { 'rotate_token': false })
    this.ensureActive()
    if (connection !== this.connection) throw new Error('存储空间已变更，请刷新目录')
    const token = field(auth, 'token')
    const top = field(auth, 'userid')
    const nested = field((auth['user'] as Fields) ?? {}, 'userid')
    const user = top || nested
    if (!/^[!-~]+$/.test(token) || !user) throw new Error('未能确认城通身份')
    if ((top && nested && top !== nested) || (this.user && this.user !== user)) throw new Error('城通账号已变更')
    this.token = token
    const spaces = await this.workspaces()
    this.ensureActive()
    if (connection !== this.connection) throw new Error('存储空间已变更，请刷新目录')
    const selected = workspace === undefined ? spaces[0] : spaces.find((row: Fields) => field(row, 'id') === workspace)
    if (!selected) throw new Error('城通存储空间不可用，请重新选择')
    this.user = user
    this.available = spaces
    this.workspace = field(selected, 'id')
    this.name = ctSpaceName(selected)
    this.ownsWorkspace = ctWritable(selected, user)
    const owned = spaces.filter((space: Fields) => field(space, 'owner_id') === user)
    if (owned.length && owned.every((space: Fields) =>
      /^\d+$/.test(field(space, 'space_used')) && /^\d+$/.test(field(space, 'space_quota')))) {
      this.used = owned.reduce((sum: number, space: Fields) => sum + Number(space['space_used']), 0)
      this.total = owned.reduce((sum: number, space: Fields) => sum + Number(space['space_quota']), 0)
    }
  }

  async spaces(moving: boolean = false): Promise<DriveFile[]> {
    this.ensureActive()
    if (!this.ct) return []
    const connection = this.connection
    const cookie = await accountCookie(this.endpoint, this.pinned, this.binding)
    this.ensureActive()
    if (!cookie || this.cookie !== cookie) throw new Error(SHARE_ACCOUNT)
    if (connection !== this.connection || !this.readSpace()) throw new Error('请重新选择城通存储空间')
    return this.available.map((row: Fields): DriveFile => {
      const id = field(row, 'id')
      return { id: '@ctfile:' + id, spaceId: id, space: true, folder: true, bytes: 0, download: '',
        name: ctSpaceName(row), readOnly: !ctWritable(row, this.user) || (moving && !ctCanMove(row, this.user)) }
    })
  }

  readSpace(): string {
    return !this.closed && (!this.bound || this.bound()) && this.ct && this.user && this.token ? this.workspace : ''
  }

  uploadSpace(): string {
    return this.ownsWorkspace ? this.readSpace() : ''
  }

  async prepareUpload(space: string, parent: string, name: string, size: number, checksum: string): Promise<Fields> {
    if (!space || this.uploadSpace() !== space) throw new Error('space')
    if (!Number.isSafeInteger(size) || size <= 0 || !/^[a-f0-9]{32}$/.test(checksum) ||
      !name || /[\/\\\x00-\x1f]/.test(name)) throw new Error('reply')
    const id = folderId(parent, true)
    const data = await this.call('file/manage/upload', {
      'folder_id': id, 'path': name, 'size': size, 'checksum': checksum, 'carrier': 0
    })
    if (this.uploadSpace() !== space || (data['workspace_id'] && field(data, 'workspace_id') !== space) ||
      (data['folder_id'] && field(data, 'folder_id') !== id) ||
      (data['file_name'] && data['file_name'] !== name)) throw new Error('receipt')
    const url = field(data, 'uploadUrl')
    if (url && (url.includes(this.token) || decodeURIComponent(url).includes(this.token))) throw new Error('host')
    return data
  }

  async list(parent: string): Promise<DriveFile[]> {
    return this.readList(parent)
  }

  private async readList(parent: string, before?: () => void, moveSpace?: string): Promise<DriveFile[]> {
    const folder = folderId(parent, this.ct)
    const space = moveSpace ?? this.workspace
    const connection = this.connection
    const rows: DriveFile[] = []
    const seen = new Set<string>()
    let expectedTotal: number | undefined
    for (let page = this.ct ? 1 : 0; page <= 100; page++) {
      const result = this.ct ? await this.call('file/browse/list', {
        'folder_id': folder, 'start': rows.length, 'pagesize': 100, 'orderby': 'old'
      }, before, moveSpace) : page === 0 ? await this.call('', { 'task': 47, 'folder_id': folder }, before) :
        await this.call('', { 'task': 5, 'folder_id': folder, 'pg': page }, before)
      if (connection !== this.connection) throw new Error(SHARE_STALE)
      if (this.ct && result['workspace_id'] !== undefined && field(result, 'workspace_id') !== space) {
        throw new Error(SHARE_STALE)
      }
      if (moveSpace && !ctCanMove(result, this.user)) throw new Error('此目录仅供浏览')
      if (before) {
        before()
        if ((result['folder_id'] !== undefined && field(result, 'folder_id') !== folder) ||
          (!this.ct && (result['zt'] === undefined || !webReply(result, true)))) throw new Error(SHARE_STALE)
      }
      const entries = result[this.ct ? 'results' : 'text'] as Fields[]
      if (!Array.isArray(entries)) {
        if (!this.ct && Number(result['zt']) === 2) {
          if (page === 0) continue
          return rows
        }
        throw new Error('网盘未返回有效目录')
      }
      for (const row of entries) {
        const id = this.ct ? field(row, 'fid') || field(row, 'key') :
          (page === 0 ? 'd:' + (field(row, 'fol_id') || field(row, 'id')) : 'f:' + field(row, 'id'))
        if (this.ct && ((before && row['key'] !== undefined && field(row, 'key') !== id) ||
          (row['workspace_id'] !== undefined && field(row, 'workspace_id') !== space))) throw new Error(SHARE_STALE)
        if (moveSpace && row['parent_id'] !== undefined && ![folder, folder.slice(1)].includes(field(row, 'parent_id'))) {
          throw new Error(SHARE_STALE)
        }
        const name = (!this.ct && page > 0 ? field(row, 'name_all') : '') || field(row, 'name')
        const item: DriveFile = { id, name, folder: id.startsWith('d'), download: '', bytes: sizeOf(field(row, 'size')),
          modified: fileTime(field(row, 'mtime') || field(row, 'time') || (this.ct ? field(row, 'date') : '')) }
        if (this.ct) {
          item.spaceId = space
          if (!this.ownsWorkspace || (moveSpace && !ctCanMove(row, this.user))) item.readOnly = true
        }
        if (!item.folder && (!this.ct || !/^\d+$/.test(field(row, 'size')))) item.exactBytes = false
        if (!item.folder) item.thumbnail = thumbnailUrl(this.ct ? 'ctfile' : 'lanzou',
          [field(row, 'imgsrc'), field(row, 'thumbnail'), field(row, 'thumb_url'), field(row, 'thumb')])
        fileId(item, this.ct)
        if (!name || seen.has(id) || /[\/\\\x00-\x1f]/.test(name)) throw new Error('网盘目录异常，请刷新')
        seen.add(id)
        rows.push(item)
      }
      const total = Number(result['totalNum'])
      if (before && this.ct && result['totalNum'] !== undefined &&
        (!Number.isSafeInteger(total) || total < rows.length)) throw new Error(SHARE_STALE)
      if (moveSpace) {
        if (result['totalNum'] !== undefined && exactLength(result['totalNum']) === undefined) throw new Error(SHARE_STALE)
        if (expectedTotal !== undefined && expectedTotal !== total) throw new Error(SHARE_STALE)
        if (total >= 0) expectedTotal = total
        if (result['has_more'] !== undefined) {
          if (ctFlag(result['has_more'], false) && (expectedTotal === undefined || rows.length === total)) return rows
          if (!ctFlag(result['has_more'], true) || !entries.length || rows.length === total) throw new Error(SHARE_STALE)
        }
      }
      if (this.ct && total >= 0 && rows.length >= total) return rows
      if (page > 0 && entries.length === 0) {
        if (this.ct && rows.length < total) throw new Error('目录分页中断')
        return rows
      }
    }
    throw new Error('目录过大，请分目录浏览')
  }

  private writableId(item: DriveFile): string {
    if (!this.uploadSpace() || item.readOnly) throw new Error('此空间仅供浏览')
    if (item.space || item.id === '0' || item.spaceId !== this.workspace) throw new Error(SHARE_STALE)
    return fileId(item, true)
  }

  private async change(op: string, body: Fields, dispatch?: () => void, guard?: () => void): Promise<void> {
    const connection = this.connection
    const reply = await this.call('file/manage/' + op, body, dispatch)
    const job = field(reply, 'job_id')
    if (guard) {
      guard()
      ctCheckMoveReply(reply, body, job)
    }
    if (!job) {
      if (reply['background'] && !ctFlag(reply['background'], false)) throw new Error('城通未返回任务标识，请在官网核对')
      return
    }
    for (let i = 0; i < 24; i++) {
      if (connection !== this.connection) throw new Error(SHARE_STALE)
      const status = await this.call('file/bulk/status', { 'job_id': job }, guard)
      if (guard) {
        guard()
        ctCheckMoveReply(status, body, job)
      }
      const state = field(status, 'operation_status') || field(status, 'status')
      if (state === 'completed' && (!status['errors'] ||
        (Array.isArray(status['errors']) && (status['errors'] as Object[]).length === 0))) return
      if (!['queued', 'running', 'processing'].includes(state)) throw new Error('城通操作未成功，请刷新核对')
      await new Promise<void>((resolve) => setTimeout(resolve, 750))
    }
    throw new Error('任务仍在处理中，请稍后刷新')
  }

  async createFolder(parent: string, name: string): Promise<string> {
    if (this.ct && !this.uploadSpace()) throw new Error(this.binding ? 'space' : '此空间仅供浏览')
    const id = folderId(parent, this.ct)
    const data = this.ct ? await this.call('file/manage/create-folder', { 'folder_id': id, 'name': name }) :
      await this.call('', { 'task': 2, 'parent_id': id, 'folder_name': name, 'folder_description': '' })
    const created = field(data, this.ct ? 'folder_id' : 'text')
    if (!/^d?[1-9]\d*$/.test(created)) throw new Error('请刷新核对创建结果')
    return (this.ct ? 'd' : 'd:') + created.replace(/^d/, '')
  }

  async writeName(parent: string, name: string, item?: DriveFile): Promise<void> {
    if (!item) {
      await this.createFolder(parent, name)
      return
    }
    if (this.ct) return this.change('rename', { 'id': this.writableId(item), 'name': name, 'is_rename': 1 })
    const id = fileId(item, false)
    if (item.folder) {
      const info = await this.call('', { 'task': 18, 'folder_id': id })
      await this.call('', { 'task': 4, 'folder_id': id, 'folder_name': name, 'folder_description': field(info['info'] as Fields, 'des') })
    } else await this.call('', { 'task': 46, 'file_id': id, 'file_name': name, 'type': 2 })
  }

  async move(items: DriveFile[], parent: string, edit?: WebEdit): Promise<void> {
    folderId(parent, this.ct)
    if (this.ct) return this.ctMove(items, parent, edit)
    await this.lanChange(items, edit, parent)
  }

  async remove(items: DriveFile[], edit?: WebEdit): Promise<void> {
    if (this.ct) return this.change('delete', { 'ids': items.map((item: DriveFile) => this.writableId(item)).join(',') })
    await this.lanChange(items, edit)
  }

  private moveGuard(current: () => boolean): () => void {
    const connection = this.connection
    const source = this.uploadSpace()
    const user = this.user
    if (this.binding || !source || !user) throw new Error('仅可在本人可写的城通空间中移动')
    const active = AccountStore.watching('ctfile')
    return (): void => {
      this.ensureActive()
      if (!current() || !active() || connection !== this.connection || user !== this.user ||
        source !== this.uploadSpace()) throw new Error(SHARE_ACCOUNT)
    }
  }

  private async checkMoveSpaces(guard: () => void, target?: DriveFile): Promise<void> {
    guard()
    const rows = await this.workspaces(guard)
    guard()
    const source = rows.find((row: Fields) => field(row, 'id') === this.workspace)
    this.available = rows
    if (!source || !ctWritable(source, this.user)) {
      this.ownsWorkspace = false
      if (!source) this.workspace = ''
      throw new Error('来源空间不可写，请重新选择')
    }
    if (!ctCanMove(source, this.user) || ctSpaceName(source) !== this.name) throw new Error(SHARE_STALE)
    if (!target) return
    const chosen = rows.find((row: Fields) => field(row, 'id') === target.spaceId)
    if (!target.folder || !target.space || target.id !== '@ctfile:' + target.spaceId ||
      !chosen || !ctWritable(chosen, this.user) || !ctCanMove(chosen, this.user) || ctSpaceName(chosen) !== target.name) {
      throw new Error('目标空间已变更或不可写，请重新选择')
    }
  }

  async moveFolders(path: DriveFile[], current: () => boolean): Promise<DriveFile[]> {
    const guard = this.moveGuard(current)
    const chosen = path.map(ctSnapshot)
    await this.checkMoveSpaces(guard, chosen[0])
    guard()
    if (!chosen.length) {
      const spaces = await this.spaces(true)
      guard()
      return spaces.filter((row: DriveFile) => !row.readOnly)
    }
    const space = chosen[0].spaceId ?? ''
    const parent = ctDirectory(chosen.slice(1), space)
    return this.readList(parent, guard, space)
  }

  private async movePath(path: DriveFile[], space: string, guard: () => void): Promise<DriveFile[]> {
    let rows = await this.readList('0', guard, space)
    for (const folder of path) {
      guard()
      ctMatch(folder, rows.find((row: DriveFile) => row.id === folder.id), space, true)
      rows = await this.readList(folder.id, guard, space)
    }
    guard()
    return rows
  }

  async createMoveFolder(path: DriveFile[], name: string, current: () => boolean): Promise<void> {
    const guard = this.moveGuard(current)
    name = name.trim()
    if (!path.length || this.sharing || this.editing || !name || /[\/\\\x00-\x1f]/.test(name) ||
      name === '.' || name === '..') throw new Error(SHARE_STALE)
    const chosen = path.map(ctSnapshot)
    const space = chosen[0].spaceId ?? ''
    const folders = chosen.slice(1)
    const parent = ctDirectory(folders, space)
    this.editing = true
    try {
      await this.checkMoveSpaces(guard, chosen[0])
      const rows = await this.movePath(folders, space, guard)
      if (rows.some((row: DriveFile) => ctMoveName(row.name) === ctMoveName(name))) throw new Error('目标目录已有同名项目')
      await this.checkMoveSpaces(guard, chosen[0])
      const reply = await this.call('file/manage/create-folder', {
        'folder_id': folderId(parent, true), 'name': name
      }, guard, space)
      guard()
      if ((reply['workspace_id'] !== undefined && field(reply, 'workspace_id') !== space) ||
        !/^d?[1-9]\d*$/.test(field(reply, 'folder_id'))) throw new Error(SHARE_STALE)
    } finally { this.editing = false }
  }

  private async ctMove(items: DriveFile[], parent: string, edit?: WebEdit): Promise<void> {
    if (!edit || edit.consumed || edit.submitted || edit.confirmed || !edit.destination.length ||
      this.editing || this.sharing || !items.length || items.length > 100) throw new Error(SHARE_STALE)
    edit.consumed = true
    const guard = this.moveGuard((): boolean => {
      if (edit.cancelled && !edit.submitted) throw new Error('已停止操作')
      return edit.current()
    })
    const source = edit.source.map(ctSnapshot)
    const chosen = edit.destination.map(ctSnapshot)
    const destination = chosen.slice(1)
    const origin = this.workspace
    const target = chosen[0].spaceId ?? ''
    const from = ctDirectory(source, origin)
    const selection = items.map(ctSnapshot)
    const ids = selection.map((file: DriveFile) => this.writableId(file))
    const same = target === origin
    if (new Set(ids).size !== ids.length || source.some((folder: DriveFile) => ids.includes(folder.id)) ||
      parent !== ctDirectory(destination, target) || (same && (parent === from ||
      destination.some((folder: DriveFile) => ids.includes(folder.id))))) throw new Error('请重新选择目标目录')
    this.editing = true
    try {
      await this.checkMoveSpaces(guard, chosen[0])
      const live = await this.movePath(source, origin, guard)
      for (const file of selection) ctMatch(file, live.find((row: DriveFile) => row.id === file.id), origin)
      const before = await this.movePath(destination, target, guard)
      const names = new Set<string>(before.map((row: DriveFile) => ctMoveName(row.name)))
      for (const file of selection) {
        if (names.has(ctMoveName(file.name))) throw new Error('目标目录已有同名项目')
        names.add(ctMoveName(file.name))
      }
      await this.checkMoveSpaces(guard, chosen[0])
      await this.change('move', {
        'ids': ids.join(','), 'target_workspace_id': target, 'target_folder_id': folderId(parent, true)
      }, () => {
        guard()
        if (edit.submitted) throw new Error(SHARE_STALE)
        edit.submitted = selection.length
      }, guard)
      // Even a completed job may be partial. Confirm the batch only when every
      // original disappeared and arrived with the same identity in the target.
      await this.checkMoveSpaces(guard, chosen[0])
      const remaining = await this.readList(from, guard, origin)
      const results = await this.readList(parent, guard, target)
      guard()
      const pending = new Set<string>(remaining.map((row: DriveFile) => row.id))
      const moved = new Map<string, DriveFile>()
      const selected = new Set<string>(selection.map((file: DriveFile) => ctMoveName(file.name)))
      for (const row of results) {
        const name = ctMoveName(row.name)
        if (!selected.has(name)) continue
        if (moved.has(name)) throw new Error(SHARE_STALE)
        moved.set(name, row)
      }
      for (const file of selection) {
        if (pending.has(file.id)) throw new Error(SHARE_STALE)
        ctMatch(file, moved.get(ctMoveName(file.name)), target)
      }
      edit.confirmed = selection.length
      edit.progress?.(edit.confirmed, selection.length)
    } catch (error) {
      if (edit.submitted) throw new Error('城通移动结果未确认，请核对两端目录，勿重复提交')
      throw error as Error
    } finally { this.editing = false }
  }

  private async lanPath(root: DriveFile[], path: DriveFile[], guard: () => void): Promise<DriveFile[]> {
    const seen = new Set<string>()
    let rows = root
    for (const folder of path) {
      guard()
      if (!folder.folder || seen.has(folder.id) || seen.size >= 128) throw new Error(SHARE_STALE)
      seen.add(folder.id)
      lanMatch(lanIndex(rows), folder)
      rows = await this.readList(folder.id, guard)
    }
    return rows
  }

  // Build the complete postorder plan first. A failed page, shared child
  // or cycle anywhere in the selection must leave all selected roots intact.
  private async lanCollect(items: DriveFile[], depth: number, seen: Set<string>, ordered: DriveFile[],
    guard: () => void): Promise<void> {
    for (const item of items) {
      guard()
      lanItemId(item)
      if (seen.has(item.id)) throw new Error('蓝奏目录重复或包含已选子项，请重新选择')
      if (depth >= 128 || seen.size >= 10000) throw new Error('所选目录过大，请分批删除')
      seen.add(item.id)
      if (item.folder) {
        const children = await this.readList(item.id, guard)
        await this.lanCollect(children, depth + 1, seen, ordered, guard)
      }
      ordered.push(item)
    }
  }

  private async lanChange(items: DriveFile[], edit?: WebEdit, target?: string): Promise<void> {
    if (!edit || this.binding || this.editing || this.sharing || edit.consumed || edit.submitted || edit.confirmed ||
      !items.length || items.length > 100 || new Set(items.map((file: DriveFile) => file.id)).size !== items.length) {
      throw new Error(SHARE_STALE)
    }
    edit.consumed = true
    const source = edit.source.slice()
    const destination = edit.destination.slice()
    const parent = source.length ? source[source.length - 1].id : '0'
    if (target !== undefined && (target === parent || target !== (destination.length ?
      destination[destination.length - 1].id : '0') || items.some((row: DriveFile) => row.folder))) {
      throw new Error('请选择文件并移动到其他文件夹')
    }
    const current = AccountStore.watching('lanzou')
    const guard = (): void => {
      this.ensureActive()
      if (!current() || !edit.current()) throw new Error(SHARE_ACCOUNT)
      // Let a dispatched write finish its receipt check before stopping.
      if (edit.cancelled && edit.submitted === edit.confirmed) throw new Error('已停止操作')
    }
    this.editing = true
    try {
      guard()
      const root = await this.readList('0', guard)
      const user = await this.identify()
      guard()
      if (!user || user !== /(?:^|;\s*)ylogin=([1-9]\d{0,19})(?:;|$)/.exec(this.cookie)?.[1]) {
        throw new Error('无法确认蓝奏登录账号，请重新打开网盘')
      }
      const rows = lanIndex(await this.lanPath(root, source, guard))
      const selection = items.map((item: DriveFile) => lanMatch(rows, item))
      const ordered: DriveFile[] = []
      if (target === undefined) {
        const ancestors = new Set<string>(source.map((row: DriveFile) => row.id))
        await this.lanCollect(selection, 0, ancestors, ordered, guard)
      } else {
        const entries = await this.lanPath(root, destination, guard)
        const names = new Set<string>(entries.map((row: DriveFile) => row.name.normalize('NFC').toLowerCase()))
        const ids = new Set<string>(entries.map((row: DriveFile) => row.id))
        for (const file of selection) {
          const name = file.name.normalize('NFC').toLowerCase()
          if (ids.has(file.id) || names.has(name)) throw new Error('存在同名项目，请重新选择')
          names.add(name)
          ordered.push(file)
        }
      }
      edit.progress?.(0, ordered.length)
      for (const item of ordered) {
        guard()
        const id = lanItemId(item)
        if (item.folder && (await this.readList(item.id, guard)).length) {
          throw new Error('文件夹仍有内容，请刷新后核对')
        }
        const body: Fields = target !== undefined ? { 'task': 20, 'file_id': id, 'folder_id': folderId(target, false) } :
          item.folder ? { 'task': 3, 'folder_id': id } : { 'task': 6, 'file_id': id }
        const result = await this.call('', body, () => {
          guard()
          edit.submitted++
        })
        guard()
        const info = lanReceipt(result, item.folder, id)
        if (target !== undefined && [result, info].some((row: Fields) =>
          row['folder_id'] !== undefined && field(row, 'folder_id') !== body['folder_id'])) throw new Error(SHARE_STALE)
        const cookie = await accountCookie(this.endpoint, this.pinned)
        guard()
        if (!cookie || cookie !== this.cookie) throw new Error(SHARE_ACCOUNT)
        edit.confirmed++
        edit.progress?.(edit.confirmed, ordered.length)
      }
    } finally { this.editing = false }
  }

  private async workspaces(guard?: () => void): Promise<Fields[]> {
    const connection = this.connection
    const rows: Fields[] = []
    const seen = new Set<string>()
    let start = 0
    for (let page = 0; page < 1000; page++) {
      const data = await this.call('workspace/manage/list', { 'start': start, 'pagesize': 100 }, guard)
      if (guard) guard()
      if (connection !== this.connection) throw new Error(SHARE_STALE)
      const spaces = data['workspaces'] as Fields[]
      if (!Array.isArray(spaces) || spaces.length > 100) throw new Error('城通存储空间列表异常')
      for (const row of spaces) {
        if (!row || typeof row !== 'object' || Array.isArray(row)) throw new Error('城通存储空间列表异常')
        const id = field(row, 'id')
        if (!/^[1-9]\d{0,31}$/.test(id) || seen.has(id)) throw new Error('城通存储空间列表异常')
        seen.add(id)
        rows.push(row)
      }
      if (data['has_more'] === undefined || ctFlag(data['has_more'], false)) {
        return rows.sort((a: Fields, b: Fields) => ctSpaceOrder(a) - ctSpaceOrder(b))
      }
      const next = data['next_start'] === undefined ? start + spaces.length : exactLength(data['next_start'])
      if (!ctFlag(data['has_more'], true) || !spaces.length || next === undefined || next <= start) {
        throw new Error('城通存储空间分页未前进')
      }
      start = next
    }
    throw new Error('城通存储空间过多，请稍后重试')
  }

  private async checkShareSpace(space: string, guard: () => void): Promise<void> {
    const rows = await this.workspaces(guard)
    guard()
    const selected = rows.find((row: Fields) => field(row, 'id') === space)
    if (!selected || !ctWritable(selected, this.user)) {
      // A live denial also invalidates the cached write grant for later actions.
      this.ownsWorkspace = false
      this.available = rows
      if (!selected) this.workspace = ''
      throw new Error(SHARE_SPACE)
    }
  }

  // Unlike fixed-expiry sharing, CTFile creates one link with the user's
  // defaults. Lanzou normally reads an existing link, even for a folder.
  async shareLink(parent: string, item: DriveFile, code: string, changePassword: boolean): Promise<string> {
    this.ensureActive()
    if (this.sharing || this.editing) throw new Error('正在核对分享，请勿重复操作')
    if (this.ct && (code !== '' || changePassword !== false)) throw new Error('城通分享使用账号默认设置')
    if (!this.ct && (changePassword === true ? typeof code !== 'string' || !/^[A-Za-z0-9]{2,12}$/.test(code) :
      changePassword !== false || code !== '')) throw new Error('蓝奏提取码需为 2 至 12 位字母或数字')
    if (this.binding || item.space || item.readOnly || item.id === '0' || item.id === parent ||
      typeof item.folder !== 'boolean' || !item.name || !Number.isSafeInteger(item.bytes) || item.bytes < 0) {
      throw new Error(SHARE_STALE)
    }
    folderId(parent, this.ct)
    const id = fileId(item, this.ct)
    const folder = item.folder
    const key = item.id
    const name = item.name
    const bytes = item.bytes
    const exact = item.exactBytes
    const modified = item.modified
    const space = item.spaceId || ''
    const user = this.user
    const connection = this.connection
    if (this.ct ? !space || this.uploadSpace() !== space : !!space || !/^[1-9]\d{0,23}$/.test(id)) {
      throw new Error(this.ct ? SHARE_SPACE : SHARE_STALE)
    }
    const current = AccountStore.watching(this.ct ? 'ctfile' : 'lanzou')
    const guard = (): void => {
      this.ensureActive()
      if (!current() || connection !== this.connection ||
        (this.ct && (this.uploadSpace() !== space || this.user !== user))) throw new Error(SHARE_ACCOUNT)
    }
    // Record dispatch only after the last cookie and account checks. Once
    // submitted, no response, parse or identity failure may replay a write.
    let submitted = false
    const dispatch = (): void => {
      guard()
      if (submitted) throw new Error(SHARE_INVALID)
      submitted = true
    }
    this.sharing = true
    try {
      guard()
      if (this.ct) await this.checkShareSpace(space, guard)
      const rows = await this.readList(parent, guard)
      guard()
      const live = rows.find((row: DriveFile) => row.id === key)
      if (!live || live.name !== name || live.folder !== folder || live.bytes !== bytes || live.readOnly || live.space ||
        (live.spaceId || '') !== space || (modified !== undefined && live.modified !== modified) ||
        (!folder && (live.exactBytes === false) !== (exact === false))) throw new Error(SHARE_STALE)
      let text: string
      if (this.ct) {
        const receipt = await this.call('file/share/create-individual-links', { 'ids': id }, dispatch)
        guard()
        text = ctShareText(receipt, id, space)
        if (text.includes(this.token)) throw new Error(SHARE_INVALID)
      } else {
        const ref = folder ? 'folder_id' : 'file_id'
        if (changePassword) {
          const owner = await this.identify()
          guard()
          if (!owner || owner !== /(?:^|;\s*)ylogin=([1-9]\d{0,19})(?:;|$)/.exec(this.cookie)?.[1]) {
            throw new Error('无法确认蓝奏登录账号，请重新打开网盘')
          }
          const update: Fields = { 'task': folder ? 16 : 23, 'shows': 1, 'shownames': code }
          update[ref] = id
          const ack = await this.call('', update, dispatch)
          guard()
          const saved = lanReceipt(ack, folder, id)
          const echoed = shareCode([ack['pwd'], saved['pwd'], ack['shownames'], saved['shownames']])
          if (echoed && echoed !== code) throw new Error(SHARE_INVALID)
        }
        const query: Fields = { 'task': folder ? 18 : 22 }
        query[ref] = id
        const reply = await this.call('', query, guard)
        guard()
        const info = lanReceipt(reply, folder, id)
        const url = lanAddress(info, folder)
        const path = /^https:\/\/([a-z0-9.-]{1,253})\/([a-zA-Z0-9_-]{2,128})\/?$/.exec(url)
        const password = shareCode([info['pwd']])
        if (!path || !lanzouHost(path[1]) || /^(?:login|auth|account|admin|help|redirect|download|verify|api)$/i.test(path[2]) ||
          (changePassword && password !== code)) throw new Error(SHARE_INVALID)
        text = webShareText(url, password)
      }
      const cookie = await accountCookie(this.endpoint, this.pinned)
      guard()
      if (!cookie || cookie !== this.cookie) throw new Error(SHARE_ACCOUNT)
      return text
    } catch (error) {
      if (submitted) throw new Error(this.ct ? '城通分享结果未确认，请到官网核对，勿重复提交' :
        '蓝奏提取码设置结果未确认，请到官网核对，勿重复提交')
      const reason = (error as Error).message
      if ([SHARE_ACCOUNT, SHARE_STALE, SHARE_SPACE, '登录已过期，请重新登录', '请先登录网盘', '操作已取消',
        '无法确认蓝奏登录账号，请重新打开网盘'].includes(reason)) throw new Error(reason)
      throw new Error(SHARE_INVALID)
    } finally { this.sharing = false }
  }

  downloadHeaders(url: string): Record<string, string> {
    const ticket = this.issued
    return !this.closed && (!this.bound || this.bound()) && ticket && ticket.url === url ? ticket.headers : {}
  }

  // Task 22 reads the file's existing link. No share is created or changed.
  private async lanzouDownload(item: DriveFile): Promise<string> {
    const data = await this.call('', { 'task': 22, 'file_id': fileId(item, false) })
    const info = (data['info'] as Fields) ?? {}
    const url = lanAddress(info, false)
    const lan = new LanzouContent()
    this.lanContent = lan
    try {
      const issued = await lan.direct(url, field(info, 'pwd'), item.name)
      const cookie = await accountCookie(this.endpoint, this.pinned, this.binding)
      this.ensureActive()
      if (this.closed || this.cookie !== cookie) throw new Error('登录状态已变更，请重新打开网盘')
      this.issued = issued
      return issued.url
    } finally { this.lanContent = undefined }
  }

  async direct(item: DriveFile): Promise<string> {
    if (this.closed || item.folder) throw new Error('请选择文件')
    if (!this.ct) return this.lanzouDownload(item)
    if (!item.spaceId || item.spaceId !== this.readSpace()) throw new Error('存储空间已变更，请刷新目录')
    const response = await this.call('file/browse/fetch-url', { 'file_id': fileId(item, true) })
    const current = await accountCookie(this.endpoint, this.pinned, this.binding)
    this.ensureActive()
    if (!current || current !== this.cookie || item.spaceId !== this.readSpace()) {
      throw new Error('登录状态已变更，请重新打开网盘')
    }
    const url = independentContent(field(response, 'download_url') || field(response, 'downurl'), this.token)
    if (!url || !hostOf(url)) throw new Error('未获得有效下载地址')
    this.issued = { url, headers: { 'Referer': 'https://www.ctfile.com/',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36' } }
    return url
  }
}
