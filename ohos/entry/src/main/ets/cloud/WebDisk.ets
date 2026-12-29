// Personal file operations from ctfile_web.dart, ctfile.dart and uploads/lanzou_upload.dart.
// The session belongs to one provider and one account for the lifetime of a directory tree.
import { rcp } from '@kit.RemoteCommunicationKit'
import { accountCookie, AccountStore, CopyBinding } from './AccountStore'
import { DriveFile, fileTime } from './Files'
import { thumbnailUrl } from './ContentLinks'
import { LanzouContent, LanzouTicket } from './LanzouContent'
import { hostOf } from '../core/Links'

type Fields = Record<string, Object>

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

export class WebDisk {
  private readonly pinned?: string
  private readonly binding?: CopyBinding
  private readonly bound?: () => boolean
  private ct: boolean
  private endpoint: string
  private cookie: string = ''
  private token: string = ''
  private workspace: string = ''
  private ownsWorkspace: boolean = false
  private user: string = ''
  private closed: boolean = false
  private client?: rcp.Session
  private lanContent?: LanzouContent
  private issued?: LanzouTicket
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
    this.cookie = ''
    try { this.client?.cancel() } catch {}
  }

  private ensureActive(): void {
    if (this.closed) throw new Error('操作已取消')
    if (this.bound && !this.bound()) throw new Error('登录状态已变更，请重新打开网盘')
  }

  private async call(path: string, fields: Fields): Promise<Fields> {
    const cookie = await accountCookie(this.endpoint, this.pinned, this.binding)
    this.ensureActive()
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
          fields['workspace_id'] = this.workspace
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
      const reply = await client.fetch(new rcp.Request(this.endpoint + path, 'POST', headers, body))
      this.ensureActive()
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
      this.client = undefined
      client.close()
    }
  }

  async identify(): Promise<string> {
    this.ensureActive()
    if (this.ct) return this.user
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

  async connect(checkPresence: boolean = false): Promise<void> {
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
    const auth = await this.call('user/auth/exchange-token', { 'rotate_token': false })
    this.token = field(auth, 'token')
    if (!/^[!-~]+$/.test(this.token) || !(field(auth, 'userid') || field((auth['user'] as Fields) ?? {}, 'userid'))) {
      throw new Error('未能确认城通身份')
    }
    const data = await this.call('workspace/manage/list', { 'start': 0, 'pagesize': 100 })
    const spaces = data['workspaces'] as Fields[]
    if (!Array.isArray(spaces) || !spaces.length) throw new Error('未找到可用存储空间')
    const selected = spaces.find((s: Fields) => s['is_default'] === true || Number(s['is_default']) === 1) ?? spaces[0]
    this.ownsWorkspace = false
    this.workspace = field(selected, 'id')
    if (!/^[1-9]\d{0,31}$/.test(this.workspace)) throw new Error('城通空间标识无效')
    this.name = field(selected, 'name') || '城通网盘'
    const top = field(auth, 'userid')
    const nested = field((auth['user'] as Fields) ?? {}, 'userid')
    if (top && nested && top !== nested) throw new Error('城通账号已变更')
    const user = top || nested
    this.user = user
    this.ownsWorkspace = field(selected, 'owner_id') === user &&
      !['1', 'true'].includes(String(selected['read_only'])) && !['0', 'false'].includes(String(selected['can_write']))
    const owned = spaces.filter((space: Fields) => field(space, 'owner_id') === user)
    if (!data['has_more'] && owned.length && owned.every((space: Fields) =>
      /^\d+$/.test(field(space, 'space_used')) && /^\d+$/.test(field(space, 'space_quota')))) {
      this.used = owned.reduce((sum: number, space: Fields) => sum + Number(space['space_used']), 0)
      this.total = owned.reduce((sum: number, space: Fields) => sum + Number(space['space_quota']), 0)
    }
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
    const folder = folderId(parent, this.ct)
    const rows: DriveFile[] = []
    const seen = new Set<string>()
    for (let page = this.ct ? 1 : 0; page <= 100; page++) {
      const result = this.ct ? await this.call('file/browse/list', {
        'folder_id': folder, 'start': rows.length, 'pagesize': 100, 'orderby': 'old'
      }) : page === 0 ? await this.call('', { 'task': 47, 'folder_id': folder }) :
        await this.call('', { 'task': 5, 'folder_id': folder, 'pg': page })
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
        const name = (!this.ct && page > 0 ? field(row, 'name_all') : '') || field(row, 'name')
        const item: DriveFile = { id, name, folder: id.startsWith('d'), download: '', bytes: sizeOf(field(row, 'size')),
          modified: fileTime(field(row, 'mtime') || field(row, 'time')) }
        if (this.ct) item.spaceId = this.workspace
        if (!item.folder && (!this.ct || !/^\d+$/.test(field(row, 'size')))) item.exactBytes = false
        if (!item.folder) item.thumbnail = thumbnailUrl(this.ct ? 'ctfile' : 'lanzou',
          [field(row, 'imgsrc'), field(row, 'thumbnail'), field(row, 'thumb_url'), field(row, 'thumb')])
        fileId(item, this.ct)
        if (!name || seen.has(id) || /[\/\\\x00-\x1f]/.test(name)) throw new Error('网盘目录异常，请刷新')
        seen.add(id)
        rows.push(item)
      }
      const total = Number(result['totalNum'])
      if (this.ct && total >= 0 && rows.length >= total) return rows
      if (page > 0 && entries.length === 0) {
        if (this.ct && rows.length < total) throw new Error('目录分页中断')
        return rows
      }
    }
    throw new Error('目录过大，请分目录浏览')
  }

  private async change(op: string, body: Fields): Promise<void> {
    const reply = await this.call('file/manage/' + op, body)
    const job = field(reply, 'job_id')
    if (!job) {
      if (reply['background']) throw new Error('城通未返回任务标识，请在官网核对')
      return
    }
    for (let i = 0; i < 24; i++) {
      const status = await this.call('file/bulk/status', { 'job_id': job })
      const state = field(status, 'operation_status') || field(status, 'status')
      if (state === 'completed' && (!status['errors'] ||
        (Array.isArray(status['errors']) && (status['errors'] as Object[]).length === 0))) return
      if (!['queued', 'running', 'processing'].includes(state)) throw new Error('城通操作未成功，请刷新核对')
      await new Promise<void>((resolve) => setTimeout(resolve, 750))
    }
    throw new Error('任务仍在处理中，请稍后刷新')
  }

  async createFolder(parent: string, name: string): Promise<string> {
    if (this.ct && this.binding && !this.uploadSpace()) throw new Error('space')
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
    const id = fileId(item, this.ct)
    if (this.ct) return this.change('rename', { 'id': id, 'name': name, 'is_rename': 1 })
    if (item.folder) {
      const info = await this.call('', { 'task': 18, 'folder_id': id })
      await this.call('', { 'task': 4, 'folder_id': id, 'folder_name': name, 'folder_description': field(info['info'] as Fields, 'des') })
    } else await this.call('', { 'task': 46, 'file_id': id, 'file_name': name, 'type': 2 })
  }

  async move(items: DriveFile[], parent: string): Promise<void> {
    const dest = folderId(parent, this.ct)
    if (this.ct) {
      const ids = items.map((item: DriveFile) => fileId(item, true)).join(',')
      return this.change('move', { 'ids': ids, 'target_folder_id': dest })
    }
    if (items.length !== 1 || items[0].folder) throw new Error('蓝奏云仅支持逐个移动文件')
    await this.call('', { 'task': 20, 'file_id': fileId(items[0], false), 'folder_id': dest })
  }

  async remove(items: DriveFile[]): Promise<void> {
    if (this.ct) return this.change('delete', { 'ids': items.map((item: DriveFile) => fileId(item, true)).join(',') })
    if (items.length !== 1) throw new Error('蓝奏云仅支持逐项删除')
    const item = items[0]
    const id = fileId(item, false)
    if (item.folder) {
      if ((await this.list(item.id)).length) throw new Error('请先清空蓝奏文件夹')
      await this.call('', { 'task': 3, 'folder_id': id })
    } else await this.call('', { 'task': 6, 'file_id': id })
  }

  downloadHeaders(url: string): Record<string, string> {
    const ticket = this.issued
    return !this.closed && (!this.bound || this.bound()) && ticket && ticket.url === url ? ticket.headers : {}
  }

  // Task 22 reads the file's existing link. No share is created or changed.
  private async lanzouDownload(item: DriveFile): Promise<string> {
    const data = await this.call('', { 'task': 22, 'file_id': fileId(item, false) })
    const info = (data['info'] as Fields) ?? {}
    const raw = field(info, 'f_id')
    if (!raw) throw new Error('蓝奏未返回文件访问链接')
    let base = field(info, 'is_newd') || 'https://pan.lanzoui.com'
    if (!base.includes('://')) base = 'https://' + base
    const url = /^https?:\/\//.test(raw) ? raw : base.replace(/\/$/, '') + '/' + raw.replace(/^\//, '')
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
    const url = field(response, 'download_url')
    if (!url.startsWith('https://') || !hostOf(url)) throw new Error('未获得有效下载地址')
    return url
  }
}
