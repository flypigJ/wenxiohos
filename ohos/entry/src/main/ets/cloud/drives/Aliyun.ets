import { util } from '@kit.ArkTS'
import { DriveFile, contentMd5 } from '../Files'
import { publicAllowed } from '../ContentLinks'
import { aliyunFastError } from '../../core/Links'
import { shareName, ShareOptions, shareReceipt, wrongExpiry, wrongShareItems } from '../ShareCapabilities'
import { signDevice } from './AliDevice'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, record, RestoreRequest } from './Protocol'

interface Location {
  drive: string
  file: string
}

interface DeviceSession {
  signature: string
  until: number
}

interface DeviceSlot {
  current?: DeviceSession
  pending?: Promise<DeviceSession>
  retryAfter: number
}

interface CopyGrant {
  token: string
  targets: string[]
}

// A file-detail URL can be a preview. Only the original-file endpoint can
// supply a generic URL, and a malformed candidate must not mask a valid CDN.
function originalAddress(data: Json, file: Location, bytes: number, detail: boolean): string {
  if (!publicAllowed(data) || copyFailed(data) || (data['errno'] !== undefined && field(data, ['errno']) !== '0')) {
    throw new Error('阿里云盘未允许下载该文件')
  }
  const size = field(data, ['size'])
  if ((data['file_id'] !== undefined && field(data, ['file_id']) !== file.file) ||
    (data['drive_id'] !== undefined && field(data, ['drive_id']) !== file.drive) || data['type'] === 'folder' ||
    (data['size'] !== undefined && (!/^\d+$/.test(size) || !Number.isSafeInteger(Number(size)) ||
      (bytes > 0 && Number(size) !== bytes)))) throw new Error('原文件已变更，请刷新目录')
  for (const key of detail ? ['download_url'] : ['download_url', 'cdn_url', 'url']) {
    const url = field(data, [key])
    if (!url || /[#\x7f]/.test(url)) continue
    try { return checkLink(url) } catch {}
  }
  return ''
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

// Only the verified user and device share a registration, including its
// in-flight request and cooldown. No access token is retained by the key.
const deviceSlots = new Map<string, DeviceSlot>()

function check(data: Json, session?: DeviceSession, album: boolean = false): Json {
  const code = field(data, ['code'])
  if (['DeviceSessionSignatureInvalid', 'UserDeviceOffline', 'DeviceSessionNotFound',
    'SignatureInvalid', 'InvalidDeviceSession'].includes(code)) {
    // A delayed rejection must not expire a newer session for this pair.
    if (session) session.until = 0
    throw new Error('阿里云盘设备会话已过期，请重新打开网盘')
  }
  if ((code && code !== '0' && !(album && code === '200')) || data['success'] === false) throw new Error('阿里云盘未完成操作，请核对文件和登录状态')
  return data
}

const WEB = 'client=web,app=adrive,version=v6.8.12'
const DIRECT = 'client=Android,app=adrive,version=v4.1.0'
const FAST_CANARY = 'client=web,app=adrive,version=v0.0.1'
const FAST_TOKEN = '/adrive/v1/share/getShareToken'
const FAST_SAVE = '/adrive/v1/share/saveFile'
const FAST_UNKNOWN = '阿里快传结果未确认，请先到目标目录核对，勿重复提交'

function fastFailed(row: Json): boolean {
  return copyFailed(row) || (row['code'] !== undefined && field(row, ['code']) !== '0') ||
    (row['exist'] !== undefined && !['false', '0'].includes(String(row['exist']))) ||
    ['success', 'ok'].some((key: string) => row[key] !== undefined && !['true', '1'].includes(String(row[key]))) ||
    ['errorCode', 'errno'].some((key: string) => row[key] !== undefined && field(row, [key]) !== '0') ||
    ['failed', 'error', 'cancelled', 'canceled', 'rejected'].includes(field(row, ['status']).toLowerCase())
}

// Network and JSON exceptions can contain request details. Only expose
// fixed app-generated messages, even on the first credential or task read.
export function safeFastMessage(message: string): string {
  if (['登录状态已变更，请重新打开', '登录已过期，请重新登录', '阿里云盘登录已过期，请重新登录',
    '阿里云盘账号已变更，请重新登录', '阿里云盘空间不足', '阿里快传凭据无效，请重新打开分享',
    '阿里快传未完成，请到目标目录核对', '此空间仅支持浏览和下载', '请先选择阿里云盘中的具体目录'].includes(message) ||
    /^阿里快传已转存 [0-9]+ 项，另有 [0-9]+ 项未完成，请到目标目录核对$/.test(message)) return message
  for (const code of ['ShareExpired', 'ShareNotFound', 'SharePunished', 'ShareMaxSaveUserCountExceed',
    'ShareNoValidFile', 'ShareTokenExpired']) {
    const text = aliyunFastError(code)
    if (text && text === message) return text
  }
  return FAST_UNKNOWN
}

function checkFastBundle(request: RestoreRequest): void {
  const item = request.items[0]
  if (request.platform !== 'aliyun' || typeof request.shareId !== 'string' || !/^[a-zA-Z0-9]{1,128}$/.test(request.shareId) ||
    request.parent !== '' || request.ancestors.length || request.token !== '' || request.code !== '' ||
    request.owner || request.destinationId || request.details || request.items.length !== 1 ||
    !item || item.id !== 'aliyun-fast-transfer:' + request.shareId || item.folder !== false ||
    item.bytes !== 0 || item.download !== '' || item.downloadBlocked !== true || item.restoreBlocked ||
    item.grant || item.readOnly || item.space || item.spaceId || typeof item.name !== 'string' || !item.name || item.name.length > 255 ||
    item.name.trim() !== item.name || item.name === '.' || item.name === '..' ||
    /[\/\\\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/.test(item.name)) {
    throw new Error('阿里快传仅支持整包转存，请重新打开快传链接')
  }
}

export class Aliyun extends Adapter {
  private user: string = ''
  private connecting?: Promise<void>
  private spaces: DriveFile[] = []
  private album?: DriveFile
  private pendingSpaces?: Promise<DriveFile[]>
  private revision: number = 0
  private lastPage: number = 0
  private savingFast: boolean = false

  private async post(path: string, body: Json, session?: DeviceSession, canary: string = WEB, shareToken: string = ''): Promise<Json> {
    const headers: Fields = { 'Authorization': 'Bearer ' + this.login.access, 'X-Device-Id': this.login.device,
      'X-Canary': canary, 'X-Request-Id': util.generateRandomUUID(true) }
    if (session) headers['X-Signature'] = session.signature
    if (shareToken && (path === '/adrive/v4/batch' || path === FAST_SAVE)) headers['X-Share-Token'] = shareToken
    const data = await this.http.send({ path, headers, method: 'POST', body: JSON.stringify(body) })
    if (path === FAST_TOKEN || path === FAST_SAVE) {
      const code = field(data, ['code'])
      const message = aliyunFastError(code)
      if (message) throw new Error(message)
      if (code === 'QuotaExhausted.Drive') throw new Error('阿里云盘空间不足')
      if (['AccessTokenExpired', 'AccessTokenInvalid', 'InvalidAccessToken'].includes(code)) {
        throw new Error('阿里云盘登录已过期，请重新登录')
      }
    }
    return check(data, session, path === '/adrive/v1/user/albums_info')
  }

  private async register(): Promise<DeviceSession> {
    const device = this.login.device
    const user = this.user
    const proof = await signDevice(device, user)
    const session: DeviceSession = { signature: proof.signature, until: 0 }
    const data = await this.post('/users/v1/users/device/create_session', {
      'deviceName': '文析助手', 'modelName': 'HarmonyOS', 'pubKey': proof.publicKey
    }, session)
    if (data['result'] !== true) throw new Error('阿里云盘未确认设备会话，请检查设备管理')
    session.until = Date.now() + 24 * 60 * 1000
    return session
  }

  private async session(): Promise<DeviceSession> {
    if (!this.user || !this.login.device) throw new Error('请重新打开阿里云盘')
    const key = JSON.stringify([this.user, this.login.device])
    const cached = deviceSlots.get(key)
    if (cached?.pending) return cached.pending
    const now = Date.now()
    if (cached?.current && cached.current.until > now) return cached.current
    if (cached && now < cached.retryAfter) throw new Error('请稍后再试或在官网检查设备管理')
    deviceSlots.forEach((slot: DeviceSlot, id: string) => {
      if (!slot.pending && (slot.current?.until ?? 0) <= now && slot.retryAfter <= now) deviceSlots.delete(id)
    })
    const pending = this.register()
    const slot: DeviceSlot = { pending, retryAfter: now + 60000 }
    deviceSlots.set(key, slot)
    try {
      const current = await pending
      slot.current = current
      slot.retryAfter = 0
      return current
    } finally { slot.pending = undefined }
  }

  private async api(path: string, body: Json, canary: string = WEB): Promise<Json> {
    return this.post(path, body, await this.session(), canary)
  }

  async identify(): Promise<string> {
    // list() has already verified the account against /v2/user/get.
    return this.user
  }

  private async connect(): Promise<void> {
    if (this.user) return
    if (this.connecting) return this.connecting
    this.connecting = this.readProfile()
    try { await this.connecting }
    finally { this.connecting = undefined }
  }

  private async readProfile(): Promise<void> {
    const info = await this.post('/v2/user/get', {})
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

  // The switcher and readers restoring an album path use the same account
  // lookup. Ordinary login and personal folders never depend on this service.
  private async spaceList(): Promise<DriveFile[]> {
    const request = this.querySpaces()
    this.pendingSpaces = request
    try { return await request }
    finally { if (this.pendingSpaces === request) this.pendingSpaces = undefined }
  }

  private async querySpaces(): Promise<DriveFile[]> {
    const revision = ++this.revision
    this.album = undefined
    try {
      const reply = await this.api('/adrive/v1/user/albums_info', {})
      const data = record(reply['data'])
      const id = field(data, ['driveId'])
      const mine = ['userId', 'user_id'].every((key: string) =>
        data[key] === undefined || field(data, [key]) === this.user)
      if (revision !== this.revision) throw new Error('请重新选择空间')
      if (id && /^[a-zA-Z0-9_-]{1,128}$/.test(id) && !this.spaces.some((s: DriveFile) => s.id === id + ':root') &&
        mine && data['canRead'] !== false && data['can_read'] !== false) {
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

  private async resolveSpace(parent: string, write: boolean = false): Promise<void> {
    if (!/^[A-Za-z0-9_-]{1,128}:[A-Za-z0-9_-]{1,160}$/.test(parent)) return
    const root = parent.split(':')[0] + ':root'
    // An opaque parent is only a hint. Resolve it against the signed-in
    // user's own space list before sending any file or folder identifier.
    if (this.spaces.some((row: DriveFile) => row.id === root) || this.album?.id === root) return
    if (this.pendingSpaces) await this.pendingSpaces
    else if (write || this.revision === 0) await this.spaceList()
  }

  // An upload queue opens a fresh adapter, so resolve its exact personal
  // space again before using a picker grant. Never guess a drive for "0".
  async uploadTarget(parent: string): Promise<string> {
    if (parent !== '0' && !/^[A-Za-z0-9_-]{1,128}:[A-Za-z0-9_-]{1,160}$/.test(parent)) throw new Error('replaced')
    await this.connect()
    await this.resolveSpace(parent, true)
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
    await this.resolveSpace(parent)
    const location = this.location(parent)
    const album = this.album?.id === location.drive + ':root' ? this.album : undefined
    const listing = new Listing()
    let restricted = false
    let marker = ''
    do {
      const wait = 300 - (Date.now() - this.lastPage)
      if (wait > 0) await new Promise<void>((resolve) => setTimeout(resolve, wait))
      if (album && this.album !== album) throw new Error('请重新选择空间')
      this.lastPage = Date.now()
      const data = await this.api('/adrive/v3/file/list', {
        'drive_id': location.drive, 'parent_file_id': location.file, 'limit': 200, 'marker': marker,
        'all': false, 'fields': '*', 'url_expire_sec': 14400, 'order_by': 'name', 'order_direction': 'ASC'
      })
      if (album && this.album !== album) throw new Error('请重新选择空间')
      if (!publicAllowed(data)) restricted = true
      for (const item of dataRows(data['items'])) {
        const id = field(item, ['file_id'])
        const type = field(item, ['type'])
        const space = field(item, ['drive_id'])
        if (!id || id === 'root' || id.includes(':') || (space && space !== location.drive) ||
          (item['parent_file_id'] !== undefined && field(item, ['parent_file_id']) !== location.file) ||
          !['file', 'folder'].includes(type)) throw new Error('阿里云盘目录项目不完整')
        // An in-progress entry can already advertise the planned length and
        // digest. Keep the name occupied without treating either as a receipt.
        const available = type !== 'file' || item['status'] === undefined || item['status'] === 'available'
        listing.add(location.drive + ':' + id, field(item, ['name']), type === 'folder', field(item, ['size']),
          field(item, ['updated_at', 'created_at']), thumbnail(this.login.platform, item), available)
        if (!available || !publicAllowed(item)) listing.files[listing.files.length - 1].downloadBlocked = true
        if (available && type === 'file' && field(item, ['content_hash_name']).toLowerCase() === 'md5') {
          const digest = contentMd5(item['content_hash'] as string)
          if (digest) listing.files[listing.files.length - 1].md5 = digest
        }
      }
      marker = field(data, ['next_marker'])
      if (marker) listing.next(marker)
    } while (marker)
    for (const file of listing.files) {
      file.spaceId = location.drive + ':root'
      if (restricted) file.downloadBlocked = true
      if (album?.readOnly) file.readOnly = true
    }
    return listing.files
  }

  async share(items: DriveFile[], pass: string, days: number, options?: ShareOptions): Promise<string> {
    this.shareSelection(items, pass, days, options)
    // Resolve every item against this already opened, writable drive before
    // registering a device or creating a link. A mixed-space batch is invalid.
    const locations = items.map((item: DriveFile) => this.fileLocation(item, true))
    const drive = locations[0].drive
    if (locations.some((loc: Location) => loc.drive !== drive || !/^[a-zA-Z0-9_-]{1,160}$/.test(loc.file))) {
      throw new Error('请在同一个阿里云盘空间中选择文件')
    }
    const ids = locations.map((loc: Location) => loc.file)
    const expiry = days === 0 ? '' : new Date(Date.now() + days * 86400000).toISOString()
    const result = await this.api('/adrive/v2/share_link/create', { 'drive_id': drive, 'file_id_list': ids,
      'share_name': shareName(items, options?.title), 'share_pwd': pass, 'expiration': expiry })
    return shareReceipt('aliyun', pass, days, {
      id: field(result, ['share_id']), url: field(result, ['share_url']), password: result['share_pwd'],
      invalid: (result['drive_id'] !== undefined && field(result, ['drive_id']) !== drive) ||
        wrongExpiry(expiry, result['expiration']) || wrongShareItems(ids, result['file_id_list'])
    }, options)
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    if (request.aliyunFast === true) {
      if (this.savingFast) throw new Error('阿里快传转存中，请勿重复提交')
      checkFastBundle(request)
      this.savingFast = true
      try { return await this.saveFast(request.shareId, destination) }
      catch (error) { throw new Error(safeFastMessage((error as Error).message)) }
      finally { this.savingFast = false }
    }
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

  // A fast transfer is indivisible. Its anonymous preview may contain only
  // a subset, so neither /file/copy nor preview IDs can be used for this save.
  private async saveFast(share: string, destination: string): Promise<string[]> {
    if (this.login.platform !== 'aliyun' || this.login.cookie || !this.login.access || !this.login.device) {
      throw new Error('请先登录阿里云盘')
    }
    const target = this.location(await this.uploadTarget(destination), false, true)
    const grant = await this.api(FAST_TOKEN, { 'share_id': share }, FAST_CANARY)
    const token = grant['share_token']
    if (typeof token !== 'string' || !/^[!-~]{1,8192}$/.test(token) || token === this.login.access || fastFailed(grant) ||
      (grant['share_id'] !== undefined && field(grant, ['share_id']) !== share)) {
      throw new Error('阿里快传凭据无效，请重新打开分享')
    }
    const body: Json = { 'share_id': share, 'to_drive_id': target.drive, 'to_parent_file_id': target.file }
    const data = await this.post(FAST_SAVE, body, await this.session(), FAST_CANARY, token)
    if (fastFailed(data) || field(data, ['to_drive_id']) !== target.drive ||
      field(data, ['to_parent_file_id']) !== target.file ||
      (data['share_id'] !== undefined && field(data, ['share_id']) !== share)) throw new Error(FAST_UNKNOWN)
    const replies = dataRows(data['items'])
    if (!replies.length) throw new Error(FAST_UNKNOWN)
    const keys = new Set<string>()
    const tasks = new Set<string>()
    const accepted: Json[] = []
    let quota = false
    for (const reply of replies) {
      const key = field(reply, ['id'])
      const status = field(reply, ['status'])
      if (!/^[!-~]{1,512}$/.test(key) || keys.has(key) || !/^[1-5][0-9]{2}$/.test(status)) throw new Error(FAST_UNKNOWN)
      for (const name of ['share_id', 'to_drive_id', 'to_parent_file_id']) {
        if (reply[name] !== undefined && field(reply, [name]) !== body[name]) throw new Error(FAST_UNKNOWN)
      }
      keys.add(key)
      const result = record(reply['body'])
      const task = field(result, ['async_task_id'])
      if (!status.startsWith('2') || fastFailed(reply) || fastFailed(result)) {
        if (task || result['file_id']) throw new Error(FAST_UNKNOWN)
        if (field(result, ['code']) === 'QuotaExhausted.Drive') quota = true
        continue
      }
      if (!task && ['running', 'waiting', 'pending', 'processing'].includes(field(result, ['state']).toLowerCase())) {
        throw new Error(FAST_UNKNOWN)
      }
      if (task && tasks.has(task)) throw new Error(FAST_UNKNOWN)
      if (task) tasks.add(task)
      accepted.push(result)
    }
    const saved = new Set<string>()
    const deadline = Date.now() + 120000
    for (const result of accepted) {
      const id = await this.finish(result, body, deadline)
      if (!id || ['0', 'null', 'undefined', target.file].includes(id) || saved.has(id)) throw new Error(FAST_UNKNOWN)
      saved.add(id)
    }
    if (!saved.size) throw new Error(quota ? '阿里云盘空间不足' : '阿里快传未完成，请到目标目录核对')
    if (saved.size !== replies.length) {
      throw new Error('阿里快传已转存 ' + saved.size + ' 项，另有 ' + (replies.length - saved.size) + ' 项未完成，请到目标目录核对')
    }
    return Array.from(saved).map((id: string) => target.drive + ':' + id)
  }

  private async finish(body: Json, source?: Json, deadline: number = 0): Promise<string> {
    const id = field(body, ['async_task_id'])
    let saved = source ? copyReceipt(body, source, id) : ''
    if (!id) return saved
    for (let n = 0; n < 40; n++) {
      if (deadline && Date.now() >= deadline) throw new Error(FAST_UNKNOWN)
      const reply = await this.api('/v2/async_task/get', { 'async_task_id': id })
      if (deadline && fastFailed(reply)) throw new Error(FAST_UNKNOWN)
      const state = field(reply, ['state']).toLowerCase()
      const result = source ? copyReceipt(reply, source, id, saved) : ''
      if (deadline && result) saved = result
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
    const session = await this.session()
    const data = await this.post('/adrive/v4/batch', { 'resource': 'file', 'requests': requests },
      session, WEB, copy?.token ?? '')
    if (copy && copyFailed(data)) throw new Error('阿里云盘未确认转存结果，请刷新核对')
    const replies = dataRows(data['responses'])
    const ids = new Set<string>()
    for (const reply of replies) {
      const key = field(reply, ['id'])
      const status = Number(reply['status'])
      if (!/^(0|[1-9]\d*)$/.test(key) || Number(key) >= requests.length || ids.has(key) ||
        !(status >= 200 && status < 300) || (copy && copyFailed(reply))) throw new Error('阿里云盘未全部成功，请刷新核对')
      ids.add(key)
      const result = await this.finish(check(record(reply['body']), session), copy ? bodies[Number(key)] : undefined)
      if (copy) {
        if (result && copy.targets.includes(result)) throw new Error('阿里云盘返回了重复的转存结果，请刷新核对')
        copy.targets[Number(key)] = result
      }
    }
    if (ids.size !== requests.length) throw new Error('阿里云盘未返回完整结果，请刷新核对')
  }

  async writeName(parent: string, name: string, target?: DriveFile, created?: (id: string) => void): Promise<void> {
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
    created?.(dir.drive + ':' + field(data, ['file_id']))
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
    if (item.folder || item.downloadBlocked) throw new Error('请选择可下载的文件')
    const file = this.fileLocation(item, false)
    const data = await this.api('/v2/file/get_download_url', { 'drive_id': file.drive,
      'file_id': file.file, 'expire_sec': 14400 }, DIRECT)
    const url = originalAddress(data, file, item.bytes, false)
    if (url) return url
    const detail = await this.api('/v2/file/get', { 'drive_id': file.drive,
      'file_id': file.file, 'fields': '*', 'url_expire_sec': 14400 }, DIRECT)
    const original = originalAddress(detail, file, item.bytes || Number(data['size']) || 0, true)
    if (!original) throw new Error('阿里未返回原文件下载地址，请确认文件下载权限')
    return original
  }

  downloadHeaders(_url: string): Fields {
    return { 'Referer': 'https://www.aliyundrive.com/',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
        '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' }
  }
}
