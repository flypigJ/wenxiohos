// AGPL-3.0-only. Personal uploads from lib/data/providers/uploads/
// {ilanzou,feijipan}_upload.dart. Account requests never use the storage sender.
import { util } from '@kit.ArkTS'
import { Call, Fields, Json, Login, Transport, dataRows, field, query, record } from '../drives/Protocol'
import { DriveTransport } from '../drives/Transport'
import { RecordDisk } from '../drives/RecordDisk'
import { recordField } from '../ShareCodec'
import { UploadFile, validName } from './UploadFile'
import { ObjectSender, UploadState } from './ObjectUpload'
import { RecordStorage, recordFlags, recordStoreTarget } from './RecordUploadStorage'

interface RecordOwner {
  user: string
  account: string
}

function recordId(id: string): string {
  if (!/^[1-9]\d{0,31}$/.test(id)) throw new Error('receipt')
  return id
}

function expectRecord(row: Json, fieldName: string, expected: string): void {
  if (row[fieldName] !== undefined && field(row, [fieldName]) !== expected) throw new Error('receipt')
}

async function recordArgs(device: string, plane: boolean): Promise<Fields> {
  return { 'uuid': device, 'devType': '6', 'devCode': device, 'devModel': 'chrome',
    'devVersion': plane ? '132' : '125', 'appVersion': '', 'extra': '2',
    'timestamp': await recordField(String(Date.now()), plane) }
}

// RecordDisk and the upload control requests share a cancellable transport.
// Its list is also used for collision checks and final receipt verification.
class RecordConnection implements Transport {
  private readonly api: DriveTransport
  private readonly prefix: string
  private readonly parent: string
  private readonly login: Login
  private closed: boolean = false
  private device: string = ''

  constructor(login: Login, parent: string) {
    this.login = login
    this.parent = parent
    this.api = new DriveTransport(login)
    this.prefix = login.platform === 'feijipan' ? '/app' : '/proved'
  }

  close(): void {
    this.closed = true
    this.device = ''
    this.api.close()
  }

  async send(call: Call): Promise<Json> {
    if (this.closed) throw new Error('cancel')
    const path = call.path.split('?')[0]
    const list = path === this.prefix + '/record/file/list'
    const plane = this.login.platform === 'feijipan'
    const get = list || path === this.prefix + '/user/account/map' ||
      (plane && (path === '/app/user/info/map' || path === '/ws/vod/results'))
    const post = path === this.prefix + '/file/folder/save' || (plane ? path === '/app/vod/getUpToken' :
      path === '/proved/7n/getUpToken' || path === '/unproved/7n/results')
    if (call.location || !(get && call.method === 'GET' || post && call.method === 'POST')) throw new Error('host')
    if (list && !call.path.split(/[?&]/).includes('folderId=' + this.parent)) throw new Error('space')
    if (!this.login.device) {
      if (!this.device) {
        // Browser sign-ins can lack a device ID. Never send the app token,
        // cookies or any existing identifier to this guest-only route.
        const base = plane ? '/ws/getUuid?' : '/unproved/getUuid?'
        const data = await this.request({ method: 'GET', path: base + query(await recordArgs('', plane)),
          headers: { 'Accept-Language': 'zh-CN' } })
        const uuid = field(data, ['uuid'])
        if (!/^[A-Za-z0-9_-]{8,128}$/.test(uuid) || uuid.includes(this.login.access)) throw new Error('reply')
        this.device = uuid
      }
      // Keep the authorization object immutable. Replace RecordDisk's local
      // fallback only on this session's exact account and result routes.
      call.path = call.path.replace(/([?&](?:uuid|devCode)=)[^&]*/g,
        (_value: string, prefix: string) => prefix + this.device)
    }
    const result = await this.request(call)
    if (list) {
      expectRecord(result, 'folderId', this.parent)
      if (this.login.subject) expectRecord(result, 'userId', this.login.subject)
      for (const row of dataRows(result['list'])) {
        if (!['1', '2'].includes(field(row, ['fileType']))) throw new Error('list')
        expectRecord(row, 'parentId', this.parent)
        if (field(row, ['fileType']) === '1') expectRecord(row, 'folderId', this.parent)
      }
    }
    return result
  }

  private async request(call: Call): Promise<Json> {
    if (this.closed) throw new Error('cancel')
    let result: Json
    try { result = await this.api.send(call) }
    catch (error) {
      // Native networking errors can include the full authenticated URL.
      const message = (error as Error).message
      if (this.closed) throw new Error('cancel')
      if (call.uploadCreate && message === 'upload-login') throw error as Error
      if (/登录已过期|请重新登录/.test(message)) throw new Error('login')
      if (/已变更|已切换/.test(message)) throw new Error('account')
      throw new Error('refused')
    }
    if (this.closed) throw new Error('cancel')
    const code = field(result, ['code'])
    if (['-1', '-2', '401'].includes(code)) throw new Error('login')
    if (code !== '200') throw new Error('refused')
    recordFlags(result)
    for (const key of ['data', 'map']) {
      const item = result[key]
      if (item && typeof item === 'object' && !Array.isArray(item)) recordFlags(item as Json)
    }
    return result
  }
}

export class RecordUpload {
  readonly reader: RecordDisk
  private readonly login: Login
  private readonly plane: boolean
  private readonly parent: string
  private readonly connection: RecordConnection
  private readonly sender: ObjectSender

  constructor(login: Login, parent: string, send: ObjectSender) {
    if (!['feijipan', 'ilanzou'].includes(login.platform) || login.cookie || !login.access ||
      /[\x00-\x20\x7f]/.test(login.access) || !/^[a-zA-Z0-9_-]{0,128}$/.test(login.device) ||
      login.device.includes(login.access)) throw new Error('login')
    if (!/^(?:0|d:[1-9]\d{0,31})$/.test(parent)) throw new Error('space')
    this.parent = parent === '0' ? '0' : parent.slice(2)
    this.login = login
    this.plane = login.platform === 'feijipan'
    this.sender = send
    this.connection = new RecordConnection(login, this.parent)
    this.reader = new RecordDisk(login, this.connection)
  }

  private async control(path: string, body?: Json, resultKey: string = '', state?: UploadState): Promise<Json> {
    const args = await recordArgs(this.login.device, this.plane)
    if (resultKey && !this.plane) {
      args['tokenList'] = resultKey
      const now = new Date()
      args['tokenTime'] = new Date(now.getTime() - now.getTimezoneOffset() * 60000).toISOString().slice(0, -1)
    } else if (resultKey) args['token'] = resultKey
    const auth = resultKey && !this.plane ? '' : '&appToken=' + encodeURIComponent(this.login.access).replace(/%3A/gi, ':')
    const route = path + '?' + query(args) + auth
    const method = body || (resultKey && !this.plane) ? 'POST' : 'GET'
    if (state) {
      await state.checkAccount()
      // The token request itself can create the file by instant transfer.
      if (body) state.submitted = true
    }
    try {
      return await this.connection.send({ method, path: route, headers: { 'Accept-Language': 'zh-CN' },
        body: body ? JSON.stringify(body) : undefined, uploadCreate: !!body })
    } catch (err) {
      if (state && body && (err as Error).message === 'upload-login') {
        state.submitted = false
        throw new Error('login')
      }
      throw err as Error
    }
  }

  private async owner(): Promise<RecordOwner> {
    const profile = record((await this.control(this.plane ? '/app/user/account/map' : '/proved/user/account/map'))['map'])
    recordFlags(profile)
    const user = field(profile, ['userId'])
    const account = field(profile, ['account'])
    if (!/^[1-9]\d{0,31}$/.test(user) || (this.login.subject && user !== this.login.subject) ||
      !/^[A-Za-z0-9_-]{1,128}$/.test(account) || account.includes(this.login.access)) throw new Error('account')
    if (this.plane) {
      const identity = record((await this.control('/app/user/info/map'))['map'])
      recordFlags(identity)
      if (field(identity, ['userId']) !== user) throw new Error('account')
    }
    return { user, account }
  }

  async folder(name: string): Promise<string> {
    if (!validName(name)) throw new Error('name')
    const owner = await this.owner()
    const data = await this.control((this.plane ? '/app' : '/proved') + '/file/folder/save',
      { 'folderDesc': '', 'folderId': this.parent, 'folderName': name })
    const rows = dataRows(data['list'])
    if (rows.length !== 1) throw new Error('receipt')
    const row = rows[0]
    recordFlags(row)
    const id = recordId(field(row, ['id']))
    if (id === this.parent) throw new Error('receipt')
    expectRecord(row, 'folderName', name)
    expectRecord(row, 'parentId', this.parent)
    expectRecord(row, 'userId', owner.user)
    expectRecord(row, 'fileType', '2')
    return 'd:' + id
  }

  private objectPath(account: string): string {
    const date = new Date()
    const today = date.getFullYear() + '/' + String(date.getMonth() + 1).padStart(2, '0') + '/' +
      String(date.getDate()).padStart(2, '0') + '/'
    if (!this.plane) return 'disk/' + today + account + '/' + date.getTime() + '.rar'
    const nonce = util.generateRandomUUID(true).replace(/-/g, '')
    if (!/^[0-9a-fA-F]{32}$/.test(nonce)) throw new Error('reply')
    return 'storage/files/' + today + account.slice(-1) + '/' + account + '/' + date.getTime() + nonce + '.gz'
  }

  private match(row: Json, body: Json, owner: RecordOwner, key: string): void {
    recordFlags(row)
    expectRecord(row, 'userId', owner.user)
    expectRecord(row, 'account', owner.account)
    expectRecord(row, 'pathKey', key)
    expectRecord(row, 'fileType', '1')
    for (const name of ['folderId', 'fileName', 'fileSize', 'md5']) expectRecord(row, name, field(body, [name]))
  }

  async upload(file: UploadFile, state: UploadState): Promise<string> {
    if (!validName(file.name) || !Number.isSafeInteger(file.size) || file.size <= 0) throw new Error('name')
    if (state.submitted) throw new Error('pending')
    await state.checkAccount()
    const owner = await this.owner()
    const digest = (await file.hashes(false, true)).md5
    const kib = Math.max(1, this.plane ? Math.round(file.size / 1024) : Math.ceil(file.size / 1024))
    const key = this.objectPath(owner.account)
    const body: Json = { 'fileName': file.name, 'fileSize': kib, 'folderId': this.parent, 'fileId': '', 'md5': digest }
    if (this.plane) {
      body['fileType'] = 1
      body['userId'] = owner.user
      body['pathKey'] = key
    } else body['type'] = 1
    await state.vacant(file)
    const pre = await this.control(this.plane ? '/app/vod/getUpToken' : '/proved/7n/getUpToken', body, '', state)
    this.match(pre, body, owner, key)
    recordStoreTarget(pre, this.plane, key)
    await state.checkAccount()
    await file.unchanged()
    if (field(pre, ['upToken']) === '-1') {
      const receipt = record(pre['map'])
      this.match(receipt, body, owner, key)
      const id = recordId(field(receipt, ['fileId']))
      expectRecord(pre, 'fileId', id)
      return 'f:' + id
    }
    if (!pre['upToken'] || field(pre, ['fileId']) || pre['map'] && field(record(pre['map']), ['fileId'])) {
      throw new Error('receipt')
    }
    const storage = new RecordStorage(this.login, this.sender, key, body, pre['upToken'])
    state.submitted = false
    const resultKey = await storage.upload(file, state)
    file.confirming()
    const limit = this.plane ? 60 : 30
    for (let attempt = 0; attempt < limit; attempt++) {
      if (attempt) await new Promise<void>((resolve) => setTimeout(resolve, 1000))
      await file.unchanged()
      const response = await this.control(this.plane ? '/ws/vod/results' : '/unproved/7n/results', undefined, resultKey, state)
      this.match(response, body, owner, key)
      const rows = this.plane ? [record(response['map'])] : dataRows(response['list'])
      if (!rows.length) continue
      if (rows.length !== 1) throw new Error('receipt')
      const row = rows[0]
      this.match(row, body, owner, key)
      expectRecord(row, 'token', resultKey)
      const status = field(row, ['status'])
      if (status === '0') continue
      if (status !== '1') throw new Error('receipt')
      const id = recordId(field(row, ['fileId']))
      expectRecord(response, 'fileId', id)
      await state.checkAccount()
      await file.unchanged()
      return 'f:' + id
    }
    throw new Error('pending')
  }
}
