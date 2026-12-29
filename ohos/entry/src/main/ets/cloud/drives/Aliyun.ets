import { util } from '@kit.ArkTS'
import { DriveFile } from '../Files'
import { shareReceipt, wrongExpiry, wrongShareItems } from '../ShareCapabilities'
import { signDevice } from './AliDevice'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, record, RestoreRequest } from './Protocol'

interface Location {
  drive: string
  file: string
}

interface DeviceSession {
  device: string
  user: string
  signature: string
  until: number
}

interface CopyGrant {
  token: string
  targets: string[]
}

function copyFailed(data: Json): boolean {
  return data['success'] === false || !!data['error'] || Number(data['failed_count'] ?? 0) !== 0 ||
    Number(data['error_code'] ?? 0) !== 0 ||
    ['failed', 'fail', 'cancelled', 'canceled', 'error'].includes(field(data, ['state']).toLowerCase())
}

function copyReceipt(data: Json, source: Json, task: string, known: string = ''): string {
  const id = field(data, ['file_id'])
  const pairs: Fields = { 'source_file_id': 'file_id', 'share_id': 'share_id', 'to_drive_id': 'to_drive_id',
    'drive_id': 'to_drive_id', 'to_parent_file_id': 'to_parent_file_id', 'parent_file_id': 'to_parent_file_id' }
  for (const key of Object.keys(pairs)) {
    if (data[key] !== undefined && field(data, [key]) !== source[pairs[key]]) throw new Error('阿里云盘转存回执不匹配，请刷新核对')
  }
  if ((id && (!/^[a-zA-Z0-9_-]{1,160}$/.test(id) || id === 'root' || (known && id !== known))) ||
    (data['async_task_id'] !== undefined && field(data, ['async_task_id']) !== task) ||
    data['exist'] === true || copyFailed(data) || (task && !/^[!-~]{1,512}$/.test(task)) ||
    (!id && !task)) throw new Error('阿里云盘未确认转存结果，请刷新核对')
  return id || known
}

let currentDevice: DeviceSession | undefined
let pendingDevice: Promise<DeviceSession> | undefined
let retryAfter: number = 0

function check(data: Json, album: boolean = false): Json {
  const code = field(data, ['code'])
  if (['DeviceSessionSignatureInvalid', 'UserDeviceOffline', 'DeviceSessionNotFound',
    'SignatureInvalid', 'InvalidDeviceSession'].includes(code)) {
    currentDevice = undefined
    throw new Error('阿里云盘设备会话已过期，请重新打开网盘')
  }
  if ((code && code !== '0' && !(album && code === '200')) || data['success'] === false) throw new Error('阿里云盘未完成操作，请核对文件和登录状态')
  return data
}

const WEB = 'client=web,app=adrive,version=v6.8.12'
const DIRECT = 'client=Android,app=adrive,version=v4.1.0'

export class Aliyun extends Adapter {
  private user: string = ''
  private spaces: DriveFile[] = []
  private album?: DriveFile
  private revision: number = 0
  private lastPage: number = 0

  private async post(path: string, body: Json, signature: string, canary: string = WEB, shareToken: string = ''): Promise<Json> {
    const headers: Fields = { 'Authorization': 'Bearer ' + this.login.access, 'X-Device-Id': this.login.device,
      'X-Canary': canary, 'X-Request-Id': util.generateRandomUUID(true) }
    if (signature) headers['X-Signature'] = signature
    if (shareToken && path === '/adrive/v4/batch') headers['X-Share-Token'] = shareToken
    return check(await this.http.send({ path, headers, method: 'POST', body: JSON.stringify(body) }),
      path === '/adrive/v1/user/albums_info')
  }

  private async register(): Promise<DeviceSession> {
    const device = this.login.device
    const user = this.user
    const proof = await signDevice(device, user)
    const data = await this.post('/users/v1/users/device/create_session', {
      'deviceName': '文析助手', 'modelName': 'HarmonyOS', 'pubKey': proof.publicKey
    }, proof.signature)
    if (data['result'] !== true) throw new Error('阿里云盘未确认设备会话，请检查设备管理')
    return { device, user, signature: proof.signature, until: Date.now() + 24 * 60 * 1000 }
  }

  private async signature(): Promise<string> {
    if (!this.user || !this.login.device) throw new Error('请重新打开阿里云盘')
    if (pendingDevice) await pendingDevice
    if (currentDevice && currentDevice.device === this.login.device &&
      currentDevice.user === this.user && currentDevice.until > Date.now()) return currentDevice.signature
    if (Date.now() < retryAfter) throw new Error('请稍后再试或在官网检查设备管理')
    retryAfter = Date.now() + 60000
    pendingDevice = this.register()
    try {
      currentDevice = await pendingDevice
      retryAfter = 0
      return currentDevice.signature
    } finally { pendingDevice = undefined }
  }

  private async api(path: string, body: Json, canary: string = WEB): Promise<Json> {
    return this.post(path, body, await this.signature(), canary)
  }

  async identify(): Promise<string> {
    // list() has already verified the account against /v2/user/get.
    return this.user
  }

  private async connect(): Promise<void> {
    if (this.user) return
    const info = await this.post('/v2/user/get', {}, '')
    const user = field(info, ['user_id'])
    if (!user || (this.login.subject && user !== this.login.subject)) throw new Error('阿里云盘账号已变更，请重新登录')
    const resource = field(info, ['resource_drive_id'])
    const fallback = field(info, ['default_drive_id'])
    const backup = field(info, ['backup_drive_id']) || fallback
    const spaces: DriveFile[] = []
    for (const id of [resource, backup, fallback]) {
      if (!id || spaces.some((f: DriveFile) => f.id === id + ':root')) continue
      if (!/^[A-Za-z0-9_-]+$/.test(id)) throw new Error('阿里云盘空间编号无效')
      spaces.push({ id: id + ':root', spaceId: id + ':root', name: id === resource ? '资源库' : id === backup ? '备份盘' : '个人盘',
        folder: true, bytes: 0, download: '', space: true })
    }
    if (!spaces.length) throw new Error('阿里云盘未返回可用空间')
    this.spaces = spaces
    this.user = user
  }

  // The optional photo-library service is queried only from the switcher.
  // A failed album request cannot prevent ordinary account login or browsing.
  private async spaceList(): Promise<DriveFile[]> {
    const revision = ++this.revision
    this.album = undefined
    try {
      const reply = await this.api('/adrive/v1/user/albums_info', {})
      const data = record(reply['data'])
      const id = field(data, ['driveId'])
      const owner = field(data, ['userId', 'user_id'])
      if (revision !== this.revision) throw new Error('请重新选择空间')
      if (id && /^[a-zA-Z0-9_-]{1,128}$/.test(id) && !this.spaces.some((s: DriveFile) => s.id === id + ':root') &&
        (!owner || owner === this.user) && data['canRead'] !== false && data['can_read'] !== false) {
        const root = id + ':root'
        this.album = { id: root, spaceId: root, space: true, name: '相册', folder: true, bytes: 0, download: '',
          readOnly: data['readOnly'] === true || data['canWrite'] === false || data['can_write'] === false }
      }
    } catch (error) {
      const message = (error as Error).message || ''
      if (/已变更|已过期|已失效|已关闭|请重新登录|请重新选择/.test(message)) throw new Error(message)
    }
    return this.roots()
  }

  private roots(): DriveFile[] {
    const values = this.album ? this.spaces.concat([this.album]) : this.spaces
    // A mutable UI row must never be able to change the authorized drive set.
    return values.map((f: DriveFile): DriveFile => ({
      id: f.id, spaceId: f.id, name: f.name, folder: true, space: true, bytes: 0, download: '', readOnly: f.readOnly
    }))
  }

  private location(key: string, item: boolean = false, write: boolean = false): Location {
    const roots = this.roots()
    if (key === '0' && roots.length === 1) key = roots[0].id
    const parts = key.split(':')
    const root = roots.find((f: DriveFile) => f.id === parts[0] + ':root')
    if (parts.length !== 2 || !parts[1] || !root || (item && parts[1] === 'root')) {
      throw new Error('请先选择阿里云盘中的具体目录')
    }
    if (write && root.readOnly) throw new Error('此空间仅支持浏览和下载')
    return { drive: parts[0], file: parts[1] }
  }

  private fileLocation(file: DriveFile, write: boolean): Location {
    const location = this.location(file.id, true, write)
    if (file.space || write && file.readOnly || file.spaceId && file.spaceId !== location.drive + ':root') {
      throw new Error('文件所属空间不匹配，请刷新核对')
    }
    return location
  }

  // An upload queue opens a fresh adapter, so resolve its exact personal
  // space again before using a picker grant. Never guess a drive for "0".
  async uploadTarget(parent: string): Promise<string> {
    if (parent !== '0' && !/^[A-Za-z0-9_-]{1,128}:[A-Za-z0-9_-]{1,160}$/.test(parent)) throw new Error('replaced')
    await this.connect()
    if (parent !== '0' && !this.roots().some((root: DriveFile) => root.id === parent.split(':')[0] + ':root')) {
      await this.spaceList()
    }
    const dst = this.location(parent, false, true)
    return dst.drive + ':' + dst.file
  }

  async beginUpload(parent: string, name: string, size: number, parts: number): Promise<Json> {
    const dst = this.location(parent, false, true)
    if (!name || /[\/\\\x00-\x1f]/.test(name) || !Number.isSafeInteger(size) || size < 0 ||
      !Number.isInteger(parts) || parts < 0 || parts > 9000 || (size === 0) !== (parts === 0)) throw new Error('range')
    const params: Json = { 'drive_id': dst.drive, 'parent_file_id': dst.file, 'check_name_mode': 'refuse',
      'name': name, 'type': parts ? 'file' : 'folder' }
    if (parts) {
      const info: Json[] = []
      for (let i = 1; i <= parts; i++) info.push({ 'part_number': i })
      params['part_info_list'] = info
      params['size'] = size
      params['content_hash_name'] = 'none'
      params['proof_version'] = 'v1'
    }
    return this.api('/adrive/v2/file/createWithFolders', params)
  }

  async completeUpload(parent: string, file: string, upload: string): Promise<Json> {
    const dst = this.location(parent, false, true)
    if (!/^[A-Za-z0-9_-]{1,160}$/.test(file) || file === 'root' || !upload) throw new Error('reply')
    return this.api('/v2/file/complete', { 'drive_id': dst.drive, 'file_id': file, 'upload_id': upload })
  }

  async capacity(): Promise<Capacity | undefined> {
    await this.connect()
    const info = await this.api('/v2/databox/get_personal_info', {})
    const data = record(info['personal_space_info'])
    return capacityOf(field(data, ['used_size']), field(data, ['total_size']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    await this.connect()
    if (parent === '@spaces') return this.spaceList()
    if (parent === '0' && this.roots().length > 1) return this.roots()
    const location = this.location(parent)
    const listing = new Listing()
    let marker = ''
    do {
      const wait = 300 - (Date.now() - this.lastPage)
      if (wait > 0) await new Promise<void>((resolve) => setTimeout(resolve, wait))
      this.lastPage = Date.now()
      const data = await this.api('/adrive/v3/file/list', {
        'drive_id': location.drive, 'parent_file_id': location.file, 'limit': 200, 'marker': marker,
        'all': false, 'fields': '*', 'url_expire_sec': 14400, 'order_by': 'name', 'order_direction': 'ASC'
      })
      for (const item of dataRows(data['items'])) {
        const id = field(item, ['file_id'])
        const type = field(item, ['type'])
        const space = field(item, ['drive_id'])
        if (!id || id === 'root' || id.includes(':') || (space && space !== location.drive) ||
          !['file', 'folder'].includes(type)) throw new Error('阿里云盘目录项目不完整')
        listing.add(location.drive + ':' + id, field(item, ['name']), type === 'folder', field(item, ['size']),
          field(item, ['updated_at', 'created_at']), thumbnail(this.login.platform, item))
      }
      marker = field(data, ['next_marker'])
      if (marker) listing.next(marker)
    } while (marker)
    for (const file of listing.files) {
      file.spaceId = location.drive + ':root'
      if (this.album?.id === file.spaceId && this.album?.readOnly) file.readOnly = true
    }
    return listing.files
  }

  async share(items: DriveFile[], pass: string, days: number): Promise<string> {
    this.shareSelection(items, pass, days)
    // Resolve every item against this already opened, writable drive before
    // registering a device or creating a link. A mixed-space batch is invalid.
    const locations = items.map((item: DriveFile) => this.fileLocation(item, true))
    const drive = locations[0].drive
    if (locations.some((loc: Location) => loc.drive !== drive || !/^[a-zA-Z0-9_-]{1,160}$/.test(loc.file))) {
      throw new Error('请在同一个阿里云盘空间中选择文件')
    }
    const ids = locations.map((loc: Location) => loc.file)
    const expiry = new Date(Date.now() + days * 86400000).toISOString()
    const result = await this.api('/adrive/v2/share_link/create', { 'drive_id': drive, 'file_id_list': ids,
      'share_name': items[0].name, 'share_pwd': pass, 'expiration': expiry })
    return shareReceipt('aliyun', pass, days, {
      id: field(result, ['share_id']), url: field(result, ['share_url']), password: result['share_pwd'],
      invalid: (result['drive_id'] !== undefined && field(result, ['drive_id']) !== drive) ||
        wrongExpiry(expiry, result['expiration']) || wrongShareItems(ids, result['file_id_list'])
    })
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    const invalid = '阿里分享信息已变化，请重新打开分享'
    const share = request.shareId
    const token = request.token
    const path = request.ancestors
    if (this.login.platform !== 'aliyun' || this.login.cookie || !this.login.access || request.platform !== 'aliyun' ||
      !share || !token || !/^[a-zA-Z0-9_-]{1,128}$/.test(share) || !/^[!-~]{1,8192}$/.test(token) ||
      (destination !== '0' && !/^[A-Za-z0-9_-]{1,128}:[A-Za-z0-9_-]{1,160}$/.test(destination)) ||
      !request.items.length || request.items.length > 100 || path.length > 64 ||
      (path.length ? path[path.length - 1] : '') !== request.parent) throw new Error(invalid)
    const seen = new Set<string>()
    for (const folder of path) {
      if (folder === 'root' || !/^[a-zA-Z0-9_-]{1,160}$/.test(folder) || seen.has(folder)) throw new Error(invalid)
      seen.add(folder)
    }
    // Snapshot the checked selection before any account or device request.
    const ids = request.items.map((item: DriveFile): string => {
      if (!item.id || item.space || item.spaceId || item.id === 'root' || !/^[a-zA-Z0-9_-]{1,160}$/.test(item.id) ||
        seen.has(item.id)) throw new Error(invalid)
      seen.add(item.id)
      return item.id
    })
    const target = this.location(await this.uploadTarget(destination), false, true)
    const bodies = ids.map((id: string): Json => ({
      'share_id': share, 'file_id': id, 'to_drive_id': target.drive, 'to_parent_file_id': target.file, 'auto_rename': true
    }))
    const grant: CopyGrant = { token, targets: [] }
    await this.batch('/file/copy', bodies, grant)
    return grant.targets.map((id: string) => id ? target.drive + ':' + id : '')
  }

  private async finish(body: Json, source?: Json): Promise<string> {
    const id = field(body, ['async_task_id'])
    const saved = source ? copyReceipt(body, source, id) : ''
    if (!id) return saved
    for (let n = 0; n < 40; n++) {
      const reply = await this.api('/v2/async_task/get', { 'async_task_id': id })
      const state = field(reply, ['state']).toLowerCase()
      const result = source ? copyReceipt(reply, source, id, saved) : ''
      if (['succeed', 'success'].includes(state)) return result
      if (!['running', 'pending', 'waiting'].includes(state)) throw new Error('阿里云盘部分操作未完成，请刷新核对')
      await new Promise<void>((resolve) => setTimeout(resolve, 750))
    }
    throw new Error('阿里云盘仍在处理，请稍后刷新，勿重复提交')
  }

  private async batch(path: string, bodies: Json[], copy?: CopyGrant): Promise<void> {
    const headers: Fields = { 'Content-Type': 'application/json' }
    const requests = bodies.map((value: Json, i: number): Json => {
      return { 'id': String(i), 'method': 'POST', 'url': path, 'headers': headers, 'body': value }
    })
    const data = await this.post('/adrive/v4/batch', { 'resource': 'file', 'requests': requests },
      await this.signature(), WEB, copy?.token ?? '')
    if (copy && copyFailed(data)) throw new Error('阿里云盘未确认转存结果，请刷新核对')
    const replies = dataRows(data['responses'])
    const ids = new Set<string>()
    for (const reply of replies) {
      const key = field(reply, ['id'])
      const status = Number(reply['status'])
      if (!/^(0|[1-9]\d*)$/.test(key) || Number(key) >= requests.length || ids.has(key) ||
        !(status >= 200 && status < 300) || (copy && copyFailed(reply))) throw new Error('阿里云盘未全部成功，请刷新核对')
      ids.add(key)
      const result = await this.finish(check(record(reply['body'])), copy ? bodies[Number(key)] : undefined)
      if (copy) {
        if (result && copy.targets.includes(result)) throw new Error('阿里云盘返回了重复的转存结果，请刷新核对')
        copy.targets[Number(key)] = result
      }
    }
    if (ids.size !== requests.length) throw new Error('阿里云盘未返回完整结果，请刷新核对')
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    const dir = this.location(parent, false, true)
    const params: Json = { 'drive_id': dir.drive, 'check_name_mode': 'refuse', 'name': name }
    if (target) {
      const f = this.fileLocation(target, true)
      if (f.drive !== dir.drive) throw new Error('文件位置已变，请刷新核对')
      params['file_id'] = f.file
      return this.batch('/file/update', [params])
    }
    params['parent_file_id'] = dir.file
    params['type'] = 'folder'
    const data = await this.api('/adrive/v2/file/createWithFolders', params)
    if (!field(data, ['file_id']) || data['type'] === 'file' || data['exist'] === true) throw new Error('新建目录未确认')
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    const files = items.map((item: DriveFile) => this.fileLocation(item, true))
    if (destination) {
      const dir = this.location(destination, false, true)
      return this.batch('/file/move', files.map((f: Location): Json => {
        return { 'drive_id': f.drive, 'file_id': f.file, 'to_drive_id': dir.drive, 'to_parent_file_id': dir.file,
          'check_name_mode': 'refuse' }
      }))
    }
    for (const f of files) {
      await this.finish(await this.api('/v2/recyclebin/trash', { 'drive_id': f.drive, 'file_id': f.file }))
    }
  }

  async direct(item: DriveFile): Promise<string> {
    if (item.folder) throw new Error('请选择文件')
    const file = this.fileLocation(item, false)
    const data = await this.api('/v2/file/get_download_url', { 'drive_id': file.drive,
      'file_id': file.file, 'expire_sec': 14400 }, DIRECT)
    const id = field(data, ['file_id'])
    const space = field(data, ['drive_id'])
    const size = Number(data['size'])
    if ((id && id !== file.file) || (space && space !== file.drive) || data['type'] === 'folder' ||
      (item.bytes > 0 && size > 0 && size !== item.bytes)) throw new Error('原文件已变更，请刷新目录')
    return checkLink(field(data, ['url', 'download_url']))
  }

  downloadHeaders(_url: string): Fields { return { 'Referer': 'https://www.aliyundrive.com/' } }
}
