import { util } from '@kit.ArkTS'
import { DriveFile } from '../Files'
import { signDevice } from './AliDevice'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, checkLink, dataRows, field, record } from './Protocol'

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

let currentDevice: DeviceSession | undefined
let pendingDevice: Promise<DeviceSession> | undefined
let retryAfter: number = 0

function check(data: Json): Json {
  const code = field(data, ['code'])
  if (['DeviceSessionSignatureInvalid', 'UserDeviceOffline', 'DeviceSessionNotFound',
    'SignatureInvalid', 'InvalidDeviceSession'].includes(code)) {
    currentDevice = undefined
    throw new Error('阿里云盘设备会话已过期，请重新打开网盘')
  }
  if ((code && code !== '0') || data['success'] === false) throw new Error('阿里云盘未完成操作，请核对文件和登录状态')
  return data
}

const WEB = 'client=web,app=adrive,version=v6.8.12'
const DIRECT = 'client=Android,app=adrive,version=v4.1.0'

export class Aliyun extends Adapter {
  private user: string = ''
  private spaces: DriveFile[] = []
  private lastPage: number = 0

  private async post(path: string, body: Json, signature: string, canary: string = WEB): Promise<Json> {
    const headers: Fields = { 'Authorization': 'Bearer ' + this.login.access, 'X-Device-Id': this.login.device,
      'X-Canary': canary, 'X-Request-Id': util.generateRandomUUID(true) }
    if (signature) headers['X-Signature'] = signature
    return check(await this.http.send({ path, headers, method: 'POST', body: JSON.stringify(body) }))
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

  private async connect(): Promise<void> {
    if (this.user) return
    const info = await this.post('/v2/user/get', {}, '')
    const user = field(info, ['user_id'])
    if (!user || (this.login.subject && user !== this.login.subject)) throw new Error('阿里云盘账号已变更，请重新登录')
    const resource = field(info, ['resource_drive_id'])
    const backup = field(info, ['backup_drive_id'])
    const fallback = field(info, ['default_drive_id'])
    const spaces: DriveFile[] = []
    for (const id of [resource, backup, fallback]) {
      if (!id || spaces.some((f: DriveFile) => f.id === id + ':root')) continue
      if (!/^[A-Za-z0-9_-]+$/.test(id)) throw new Error('阿里云盘空间编号无效')
      spaces.push({ id: id + ':root', name: id === resource ? '资源库' : id === backup ? '备份盘' : '默认空间',
        folder: true, bytes: 0, download: '', space: true })
    }
    if (!spaces.length) throw new Error('阿里云盘未返回可用空间')
    this.spaces = spaces
    this.user = user
  }

  private location(key: string, writable: boolean = false): Location {
    if (key === '0' && this.spaces.length === 1) key = this.spaces[0].id
    const parts = key.split(':')
    if (parts.length !== 2 || !parts[1] || !this.spaces.some((f: DriveFile) => f.id === parts[0] + ':root') ||
      (writable && parts[1] === 'root')) throw new Error('请先选择阿里云盘中的具体目录')
    return { drive: parts[0], file: parts[1] }
  }

  async capacity(): Promise<Capacity | undefined> {
    await this.connect()
    const info = await this.api('/v2/databox/get_personal_info', {})
    const data = record(info['personal_space_info'])
    return capacityOf(field(data, ['used_size']), field(data, ['total_size']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    await this.connect()
    if (parent === '0' && this.spaces.length > 1) return this.spaces.slice()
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
    return listing.files
  }

  private async finish(body: Json): Promise<void> {
    const id = field(body, ['async_task_id'])
    if (!id) return
    for (let n = 0; n < 40; n++) {
      const reply = await this.api('/v2/async_task/get', { 'async_task_id': id })
      const state = field(reply, ['state']).toLowerCase()
      if (['succeed', 'success'].includes(state)) return
      if (!['running', 'pending', 'waiting'].includes(state)) throw new Error('阿里云盘部分操作未完成，请刷新核对')
      await new Promise<void>((resolve) => setTimeout(resolve, 750))
    }
    throw new Error('阿里云盘仍在处理，请稍后刷新，勿重复提交')
  }

  private async batch(path: string, bodies: Json[]): Promise<void> {
    const headers: Fields = { 'Content-Type': 'application/json' }
    const requests = bodies.map((value: Json, i: number): Json => {
      return { 'id': String(i), 'method': 'POST', 'url': path, 'headers': headers, 'body': value }
    })
    const data = await this.api('/adrive/v4/batch', { 'resource': 'file', 'requests': requests })
    const replies = dataRows(data['responses'])
    const ids = new Set<string>()
    for (const reply of replies) {
      const key = field(reply, ['id'])
      const status = Number(reply['status'])
      if (!/^(0|[1-9]\d*)$/.test(key) || Number(key) >= requests.length || ids.has(key) ||
        !(status >= 200 && status < 300)) throw new Error('阿里云盘未全部成功，请刷新核对')
      ids.add(key)
      await this.finish(check(record(reply['body'])))
    }
    if (ids.size !== requests.length) throw new Error('阿里云盘未返回完整结果，请刷新核对')
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    const dir = this.location(parent)
    const params: Json = { 'drive_id': dir.drive, 'check_name_mode': 'refuse', 'name': name }
    if (target) {
      const f = this.location(target.id, true)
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
    const files = items.map((item: DriveFile) => this.location(item.id, true))
    if (destination) {
      const dir = this.location(destination)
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
    const file = this.location(item.id, true)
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
