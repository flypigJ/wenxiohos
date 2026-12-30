// AGPL-3.0-only. One foreground upload, one account snapshot and one parent.
// Only the API endpoints below can receive a cookie. The object store sees
// only the provider's temporary per-request grant. Token providers use their
// existing account-bound adapters for metadata and credential-free PUTs for bytes.
import { rcp } from '@kit.RemoteCommunicationKit'
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit'
import { WebDisk } from '../WebDisk'
import { CookieDrive } from '../CookieDrive'
import { Mobile } from '../drives/Mobile'
import { util } from '@kit.ArkTS'
import { accountCookie, AccountStore, CopyBinding } from '../AccountStore'
import { Login } from '../drives/Protocol'
import { Aliyun } from '../drives/Aliyun'
import { Pan123 } from '../drives/Pan123'
import { DriveTransport } from '../drives/Transport'
import { verifyUploadURL, ctUploadURL } from './UploadGrant'
import { accountFields, checkFor } from '../AccountCookies'
import { Personal } from '../Personal'
import { DriveFile, contentMd5 } from '../Files'
import { UploadFile, RapidFile, driveUpload, uploadSupported, validParent } from './UploadFile'
import { DriveV1 } from '../drives/DriveV1'
import { Guangya } from '../drives/Guangya'
import { DriveUpload } from './DriveUpload'
import { Wopan } from '../drives/Wopan'
import { WopanUpload } from './WopanUpload'
import { RecordDisk } from '../drives/RecordDisk'
import { RecordUpload } from './RecordUpload'
import { Tianyi } from '../drives/Tianyi'
import { TianyiUpload, tianyiEndpoint } from './TianyiUpload'
import { Weiyun } from '../drives/Weiyun'
import { WeiyunUpload } from './WeiyunUpload'
import { ObjectResponse, ObjectSender, UploadState } from './ObjectUpload'
import { UploadParts, partFailure } from './UploadParts'

export type UploadFields = Record<string, string>
export type UploadReply = Record<string, Object>
export interface UploadResponse extends ObjectResponse {}

export interface UploadMeter {
  sample: (total: number, sent: number) => void
  close: () => void
}

export function replyValue(data: UploadReply, key: string): string {
  const value = data[key]
  return typeof value === 'string' || typeof value === 'number' ? String(value) : ''
}

function checkRate(row: UploadReply): void {
  for (const key of ['status', 'code', 'Code', 'resultCode', 'errno', 'errNo', 'errorCode', 'error_code']) {
    if (replyValue(row, key) === '429') throw new Error('rate-limit')
  }
}

function listingFailure(message: string): string {
  if (/^space$|城通存储空间不可用|城通空间标识无效|存储空间已变更/.test(message)) return 'space'
  if (/登录已过期|请重新登录网盘/.test(message)) return 'login'
  if (/请求过于频繁|服务限流|HTTP 429|^rate-limit$/.test(message)) return 'rate-limit'
  return 'list'
}

export function parseReply(raw: string, baidu: boolean = false): UploadReply {
  if (baidu) {
    raw = raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
      (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)
  }
  let reply: UploadReply
  try { reply = JSON.parse(raw) as UploadReply } catch { throw new Error('reply') }
  if (!reply || typeof reply !== 'object' || Array.isArray(reply)) throw new Error('reply')
  checkRate(reply)
  return reply
}

// Providers can report business errors with HTTP 200. A success flag or
// receipt on one level must not mask an explicit failure on another.
export function checkUploadFlags(row: UploadReply): void {
  if (!row || typeof row !== 'object' || Array.isArray(row)) throw new Error('reply')
  checkRate(row)
  if (row['state'] !== undefined && /^(?:false|0|failed|error|denied|rejected)$/i.test(String(row['state']))) {
    throw new Error('refused')
  }
  for (const key of ['success', 'ok']) {
    if (row[key] !== undefined && !['true', '1'].includes(String(row[key]))) throw new Error('refused')
  }
  for (const key of ['errno', 'errNo', 'errorCode', 'error_code']) {
    if (row[key] !== undefined && !/^0+$/.test(replyValue(row, key))) throw new Error('refused')
  }
  for (const key of ['code', 'Code', 'resultCode']) {
    if (row[key] !== undefined && !/^(?:0+|200|201|204|ok|success)$/i.test(replyValue(row, key))) {
      throw new Error('refused')
    }
  }
  if (row['error'] && !['false', '0'].includes(String(row['error']))) throw new Error('refused')
}

function checkPartFlags(row: UploadReply): boolean {
  checkUploadFlags(row)
  if (row['state'] !== undefined && !['true', '1', 'ok', 'success'].includes(String(row['state']).toLowerCase())) {
    throw new Error('refused')
  }
  if (row['status'] !== undefined && !/^(?:0+|200|201|204|ok|success)$/i.test(replyValue(row, 'status'))) {
    throw new Error('refused')
  }
  return ['success', 'ok', 'code', 'Code', 'resultCode', 'status', 'state', 'errno', 'errorCode']
    .some((key: string) => row[key] !== undefined) || !!(replyValue(row, 'etag') || replyValue(row, 'ETag'))
}

function checkStorageReply(raw: string, merge: boolean): void {
  const text = raw.trim()
  if (!text) return
  if (text.startsWith('<')) {
    const xml = text.replace(/^<\?xml[^>]*\?>\s*/i, '')
    if (!merge || !/^<(?:[\w.-]+:)?CompleteMultipartUploadResult(?:\s|\/?>)/i.test(xml) ||
      /<(?:[\w.-]+:)?Error(?:\s|\/?>)/i.test(xml) ||
      !/(?:\/>|<\/(?:[\w.-]+:)?CompleteMultipartUploadResult>)$/i.test(xml)) throw new Error('refused')
    return
  }
  const data = parseReply(text)
  const outer = checkPartFlags(data)
  const inner = data['data'] && typeof data['data'] === 'object' && checkPartFlags(data['data'] as UploadReply)
  if (!outer && !inner) throw new Error('refused')
}

function header(headers: rcp.ResponseHeaders, key: string): string {
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() !== key) continue
    const value = headers[name]
    if (typeof value === 'string') return value.trim()
    if (Array.isArray(value) && value.length === 1) return value[0].trim()
    throw new Error('reply')
  }
  return ''
}

export function pcsOrigin(url: string): string {
  const match = /^https:\/\/([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.pcs\.baidu\.com)(?::443)?\/?$/i.exec(url)
  return match && !/[\s\\]/.test(url) ? 'https://' + match[1].toLowerCase() : ''
}

export function ossOrigin(endpoint: string, bucket: string): string {
  if (!/^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/.test(bucket) || /[\s\\]/.test(endpoint)) return ''
  const match = /^https:\/\/(?:([a-z0-9-]+)\.)?(oss-[a-z0-9-]+\.aliyuncs\.com)(?::443)?\/?$/.exec(endpoint)
  if (!match || (match[1] && match[1] !== bucket)) return ''
  return 'https://' + bucket + '.' + match[2]
}

// Validate the destination again at the transport boundary. A grant must
// never turn a caller-controlled endpoint into a general HTTP client.
export function uploadObjectRoute(platform: string, method: string, address: string): boolean {
  if (address.length > 16384 || /[\\\s#\x00-\x1f\x7f]|\/\.\.?(?:\/|\?|$)/.test(address)) return false
  if (platform === 'tianyi') return tianyiEndpoint(method, address)
  if (platform === 'weiyun') {
    return method === 'POST' &&
      /^https:\/\/upload\.weiyun\.com\/ftnup_v2\/weiyun\?g_tk=[A-Za-z0-9_-]{1,128}&cmd=247121$/.test(address)
  }
  if (platform === 'wopan') {
    return (method === 'HEAD' || method === 'POST') &&
      /^https:\/\/[a-z0-9-]{1,40}upload\.(?:pan|mail)\.wo\.cn\/openapi\/client\/upload2C$/.test(address)
  }
  if (platform === 'ilanzou') {
    if (address === 'https://upload.qiniup.com/') return method === 'POST'
    const part = /^https:\/\/upload\.qiniup\.com\/buckets\/wpanstore-lanzou\/objects\/[a-zA-Z0-9_=-]+\/uploads(?:\/[a-zA-Z0-9_-][a-zA-Z0-9_.=-]{0,1023}(\/[1-9]\d{0,4})?)?$/.exec(address)
    return !!part && method === (part[1] ? 'PUT' : 'POST')
  }
  if (platform === 'feijipan') {
    const path = /^https:\/\/1500033322\.vodpro-upload\.com\/9b5hmmeuqkg00qf\/storage\/files\/\d{4}\/\d{2}\/\d{2}\/[a-zA-Z0-9_-]\/[a-zA-Z0-9_-]{1,128}\/\d{13}[a-fA-F0-9]{32}\.gz(?:\?(uploads=|(?:partNumber=[1-9]\d{0,4}&)?uploadId=(?:[a-zA-Z0-9_.-]|%3D)+))?$/.exec(address)
    return !!path && method === (!path[1] || path[1].startsWith('partNumber=') ? 'PUT' : 'POST')
  }
  if (method !== 'POST' && method !== 'PUT') return false
  const parsed = /^https:\/\/([a-z0-9.-]{1,253})\/([^?]+)(?:\?(uploads=|(?:partNumber=[1-9]\d{0,4}&)?uploadId=(?:[a-zA-Z0-9_~.-]|%2B|%2F|%3D)+))?$/.exec(address)
  if (!parsed || /%(?:25|2e|2f|5c|00)/i.test(parsed[2])) return false
  const operation = parsed[3]
  if ((!operation && platform !== 'xunlei') || method !== (!operation || operation.startsWith('partNumber=') ?
    'PUT' : 'POST')) return false
  const host = parsed[1]
  if (/^(?:api|api-drive|api-pan|account|www|share|passport|login|user)\./.test(host) ||
    !host.split('.').every((label: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return false
  if (platform === 'xunlei') return host.endsWith('.xunlei.com')
  const oss = /^[a-z0-9-]+\.oss-[a-z0-9-]+\.aliyuncs\.com$/.test(host)
  if (platform === 'pikpak') return oss || /\.mypikpak\.(?:net|com)$/.test(host)
  if (platform === 'guangya') return oss || host.endsWith('.guangyapan.com')
  return false
}

function activeUpload(platform: string, expected?: string, binding?: CopyBinding): Login {
  const login = binding ? AccountStore.copyLogin(binding, platform) : AccountStore.active(platform)
  const usesCookie = platform === 'c139' || platform === 'tianyi' || platform === 'weiyun'
  if (!login || login.platform !== platform || login.cookie !== usesCookie || !login.access ||
    /[\x00-\x1f\x7f]/.test(login.access) || (!usesCookie && /\s/.test(login.access)) ||
    !AccountStore.valid(login, binding) || (expected !== undefined && login.access !== expected)) {
    throw new Error(expected === undefined ? 'login' : 'account')
  }
  return login
}

export async function uploadAccess(platform: string, expected?: string, binding?: CopyBinding): Promise<string> {
  if (platform === 'aliyun' || platform === 'pan123' || platform === 'c139' || driveUpload(platform)) return activeUpload(platform, expected, binding).access
  const check = checkFor(platform)
  if (!check || !uploadSupported(platform)) throw new Error('refused')
  return accountCookie(check.origin, expected, binding)
}

export async function uploadParent(platform: string, parent: string, access: string,
  binding?: CopyBinding): Promise<string> {
  if (!validParent(platform, parent)) throw new Error('replaced')
  if (platform !== 'aliyun') return parent
  const login = activeUpload(platform, access, binding)
  const ali = new Aliyun(login, new DriveTransport(login))
  try {
    const resolved = await ali.uploadTarget(parent)
    if (!AccountStore.valid(login, binding) || !validParent(platform, resolved) || resolved === '0') throw new Error('replaced')
    return resolved
  } catch (err) {
    if (/已过期|请重新登录/.test((err as Error).message)) throw new Error('login')
    throw new Error('space')
  } finally { ali.close() }
}

export class UploadSession implements UploadState {
  private static quarkTasks: Map<string, UploadSession> = new Map()
  private quarkTask: string = ''
  private ambiguous: boolean = false
  readonly platform: string
  readonly parent: string
  readonly api: string
  private cookie: string
  private current: () => boolean
  private network?: () => boolean
  private binding?: CopyBinding
  private identified: boolean = false
  readonly workspace: string
  private drive: Personal | Aliyun | Pan123 | WebDisk | CookieDrive | Mobile | DriveV1 | Guangya | Wopan | RecordDisk | Tianyi | Weiyun
  readonly remote?: DriveUpload | WopanUpload | RecordUpload | TianyiUpload | WeiyunUpload
  private disk115?: CookieDrive
  readonly mobile?: Mobile
  readonly web?: WebDisk
  private connected: boolean = false
  readonly ali?: Aliyun
  readonly pan?: Pan123
  private clients: Set<rcp.Session> = new Set<rcp.Session>()
  private partsFailed: boolean = false
  private stopped: boolean = false
  private changed: boolean = false
  private storage: string = ''
  private verifiedFolder?: Map<string, DriveFile[]>
  private sent: boolean = false
  beforeSubmit?: () => void
  afterDecline?: () => void
  openMeter?: () => UploadMeter
  reservation: string = ''

  get submitted(): boolean { return this.sent }

  set submitted(value: boolean) {
    // Never lock a relay that is already offline before starting a write.
    if (value) this.check()
    if (!value && this.ambiguous) return
    if (value && !this.sent) this.beforeSubmit?.()
    if (!value && this.sent && !this.reservation) this.afterDecline?.()
    this.sent = value
  }

  constructor(platform: string, parent: string, access: string, current: () => boolean, workspace: string = '',
    network?: () => boolean, binding?: CopyBinding) {
    if (binding) AccountStore.watchCopy(binding, platform)
    this.binding = binding
    this.network = network
    this.workspace = workspace
    if (!validParent(platform, parent) || !current()) throw new Error('account')
    this.platform = platform
    this.parent = parent
    this.cookie = access
    this.current = current
    if (platform === 'aliyun' || platform === 'pan123' || platform === 'c139' || driveUpload(platform)) {
      const login = activeUpload(platform, access, binding)
      this.api = ''
      if (driveUpload(platform)) {
        const sender: ObjectSender = (method: rcp.HttpMethod, address: string, headers: UploadFields,
          body: rcp.RequestContent | undefined, progress?: (ratio: number) => void) =>
          this.transmit(true, method, address, headers, body, progress)
        if (platform === 'wopan') this.remote = new WopanUpload(login, parent, sender)
        else if (platform === 'tianyi') this.remote = new TianyiUpload(login, parent, sender)
        else if (platform === 'weiyun') this.remote = new WeiyunUpload(login, parent, sender)
        else if (platform === 'feijipan' || platform === 'ilanzou') this.remote = new RecordUpload(login, parent, sender)
        else if (platform === 'xunlei' || platform === 'pikpak' || platform === 'guangya') {
          this.remote = new DriveUpload(login, parent, sender)
        } else throw new Error('unsupported')
        this.drive = this.remote.reader
      } else if (platform === 'aliyun') {
        if (parent === '0') throw new Error('space')
        this.ali = new Aliyun(login, new DriveTransport(login))
        this.drive = this.ali
      } else if (platform === 'c139') {
        this.mobile = new Mobile(login, new DriveTransport(login))
        this.drive = this.mobile
      } else {
        this.pan = new Pan123(login, new DriveTransport(login))
        this.drive = this.pan
      }
    } else {
      const check = checkFor(platform)
      if (!check || !access || accountFields(platform, access) !== access) throw new Error('login')
      this.api = check.origin
      if (platform === 'ctfile' || platform === 'lanzou') {
        if (platform === 'ctfile' && !workspace) throw new Error('space')
        this.web = new WebDisk(platform, access, binding)
        this.drive = this.web
      } else if (platform === 'pan115') {
        this.disk115 = new CookieDrive(platform, access, binding)
        this.drive = this.disk115
      } else this.drive = new Personal(platform, undefined, access, binding)
    }
  }

  check(): void {
    if (this.changed || !this.current()) throw new Error('account')
    if (this.ambiguous) throw new Error('receipt')
    if (this.stopped || this.partsFailed) throw new Error('cancel')
    if (this.network && !this.network()) throw new Error('copy-wifi')
  }

  async checkAccount(): Promise<void> {
    this.check()
    let value = ''
    try { value = await uploadAccess(this.platform, this.cookie, this.binding) } catch {}
    this.check()
    if (!value || value !== this.cookie) throw new Error('account')
  }

  // Quark and UC submit a file's hashes with a task id alone. Never let
  // two live names share that authority, even if the file bytes match.
  bindQuarkTask(id: string): void {
    this.check()
    if (this.quarkTask || (this.platform !== 'quark' && this.platform !== 'uc') ||
      !id || id.length > 2048 || /[\x00-\x1f\x7f]/.test(id)) throw new Error('reply')
    const owner = this.binding?.ownerId ?? AccountStore.ownerId(this.platform)
    const key = this.platform + '\n' + owner + '\n' + id
    const previous = UploadSession.quarkTasks.get(key)
    if (previous) {
      // The first hash may already be on the wire. Neither name is safe
      // to replay if the server assigned that request to the other file.
      const submitted = previous.submitted
      previous.ambiguous = true
      this.ambiguous = true
      previous.abortParts()
      if (submitted) {
        // Keep both targets blocked in memory even if the journal is full.
        this.sent = true
        this.beforeSubmit?.()
      }
      throw new Error('receipt')
    }
    this.quarkTask = key
    UploadSession.quarkTasks.set(key, this)
  }

  abortParts(): void {
    if (this.partsFailed) return
    this.partsFailed = true
    UploadParts.cancel(this)
    this.clients.forEach((client: rcp.Session) => {
      try { client.cancel() } catch {}
    })
    try { this.drive.close() } catch {}
  }

  close(changed: boolean = false): void {
    if (this.stopped) return
    this.stopped = true
    if (this.quarkTask) UploadSession.quarkTasks.delete(this.quarkTask)
    this.quarkTask = ''
    this.changed = changed
    this.cookie = ''
    this.binding = undefined
    this.storage = ''
    this.verifiedFolder = undefined
    this.abortParts()
  }

  bindStorage(origin: string): void {
    this.check()
    if (this.ali || this.pan || this.web || this.disk115 || this.mobile || this.remote) throw new Error('host')
    const baidu = this.platform === 'baidu'
    const expected = baidu ? pcsOrigin(origin) : ossOrigin(origin, origin.slice(8).split('.')[0])
    if (!expected || origin !== expected || (this.storage && this.storage !== origin)) throw new Error('host')
    this.storage = origin
  }

  async verifyDestination(): Promise<void> {
    if (this.platform !== 'baidu' || this.parent === '0' || this.parent === '/') return
    if (!(this.drive instanceof Personal)) throw new Error('replaced')
    await this.checkAccount()
    try {
      await this.drive.verifyDestination(this.parent, this.workspace)
    } catch (err) {
      this.check()
      const reason = (err as Error).message
      if (/已变化/.test(reason)) throw new Error('replaced')
      throw new Error(listingFailure(reason))
    }
    this.check()
  }

  private async list(readback: boolean = false): Promise<DriveFile[]> {
    await this.checkAccount()
    let entries: DriveFile[]
    try {
      if (this.ali && await this.ali.uploadTarget(this.parent) !== this.parent) throw new Error('space')
      if (this.web && this.platform === 'ctfile') {
        if (!this.connected) {
          await this.web.connect(false, this.workspace)
          this.connected = true
        }
        if (!this.workspace || this.web.uploadSpace() !== this.workspace) throw new Error('space')
      }
      this.check()
      entries = await this.drive.list(this.parent)
    } catch (err) {
      this.check()
      if (readback && err && [1007900006, 1007900007].includes((err as BusinessError).code)) {
        throw new Error('network')
      }
      if ((err as Error).message === 'space') throw new Error('space')
      throw new Error(listingFailure((err as Error).message))
    }
    this.check()
    // An inactive destination is never allowed to fall back to the account
    // selected in the browser. Verify it after list initializes the adapter.
    const target = this.binding
    if (target && AccountStore.ownerId(this.platform) !== target.ownerId) await this.assertBoundAccount()
    await this.verifyDestination()
    if (entries.some((row: DriveFile) => !row.id || !row.name || row.space || row.readOnly ||
      (this.platform === 'aliyun' && !row.id.startsWith(this.parent.split(':')[0] + ':')))) throw new Error('list')
    return entries
  }

  // A retained local original requires a live provider identity even when
  // the destination is the currently selected account.
  async assertBoundAccount(): Promise<void> {
    this.check()
    const target = this.binding
    if (!target) throw new Error('account')
    if (this.identified) return
    let subject = ''
    try { subject = await this.drive.identify() } catch { throw new Error('account') }
    this.check()
    if (!AccountStore.verifyCopy(target, subject)) throw new Error('account')
    this.identified = true
  }

  private async matches(target: string, readback: boolean = false): Promise<DriveFile[]> {
    const entries = await this.list(readback)
    const name = target.normalize('NFC').toLowerCase()
    return entries.filter((row: DriveFile) => row.name.normalize('NFC').toLowerCase() === name)
  }

  async vacantName(name: string): Promise<void> {
    await this.copyVacancy(name, false)
  }

  async copyVacancy(name: string, merging: boolean): Promise<boolean> {
    const matches = await this.matches(name)
    if (matches.length === 1 && this.reservation && matches[0].id === this.reservation &&
      !matches[0].folder && matches[0].name === name) throw new Error('reserved')
    // Only a directory merge can skip a unique original name. Never treat
    // ambiguous matches, an unfinished reservation or a folder as success.
    if (merging && !this.reservation && matches.length === 1 && !matches[0].folder &&
      matches[0].name === name && this.identity(matches[0])) return false
    if (matches.length) throw new Error('duplicate')
    return true
  }

  async vacant(file: UploadFile, reserved: string = ''): Promise<void> {
    if (!reserved || !this.remote) await this.vacantName(file.name)
    else {
      // Drive v1 may expose the newly issued, unfinished node in its own
      // listing. No other item may take the selected name before commit.
      const name = file.name.normalize('NFC').toLowerCase()
      const rows = (await this.list()).filter((row: DriveFile) => row.id === reserved ||
        row.name.normalize('NFC').toLowerCase() === name)
      if (rows.length > 1 || rows.some((row: DriveFile) => row.folder || row.id !== reserved ||
        row.name !== file.name || (row.bytes > 0 && row.bytes !== file.size))) throw new Error('duplicate')
    }
    await file.unchanged()
  }

  private identity(row: DriveFile): string {
    return this.platform === 'baidu' ? row.grant ?? '' : row.id
  }

  private async createFolder(name: string): Promise<string> {
    if (this.remote) return this.remote.folder(name)
    if (this.web) return this.web.createFolder(this.parent, name)
    if (this.disk115) return this.disk115.createUploadFolder(this.parent, name)
    if (this.mobile) {
      const row = await this.mobile.beginUpload(this.parent, name, 0, '', [])
      checkUploadFlags(row)
      const id = replyValue(row, 'fileId')
      if (!id || id === 'root' || (row['name'] && row['name'] !== name) ||
        (row['type'] && row['type'] !== 'folder') || (row['parentFileId'] &&
        row['parentFileId'] !== (this.parent === '0' ? 'root' : this.parent))) throw new Error('receipt')
      return id
    }
    if (this.ali) {
      const data = await this.ali.beginUpload(this.parent, name, 0, 0)
      const drive = this.parent.split(':')[0]
      const id = replyValue(data, 'file_id')
      if (!id || id === 'root' || data['exist'] || data['type'] === 'file' ||
        (data['drive_id'] && replyValue(data, 'drive_id') !== drive) ||
        (data['parent_file_id'] && replyValue(data, 'parent_file_id') !== this.parent.split(':')[1]) ||
        (data['name'] && data['name'] !== name)) throw new Error('receipt')
      return drive + ':' + id
    }
    if (this.pan) {
      const data = await this.pan.beginUpload(this.parent, name, 0, '')
      checkUploadFlags(data)
      const row = data['Info'] ? data['Info'] as UploadReply : data
      checkUploadFlags(row)
      const id = replyValue(row, 'FileId') || replyValue(data, 'FileId') || replyValue(data, 'fileId')
      if (!id || id === '0' || !validParent('pan123', id) || (row['Type'] !== undefined && Number(row['Type']) !== 1) ||
        (row['FileName'] && row['FileName'] !== name) ||
        (row['ParentFileId'] !== undefined && replyValue(row, 'ParentFileId') !== this.parent)) throw new Error('receipt')
      return id
    }
    let created = ''
    if (['quark', 'uc', 'baidu'].includes(this.platform) && this.drive instanceof Personal) {
      await this.drive.writeName(this.parent, name, undefined, this.workspace, (id: string) => { created = id })
    } else await this.drive.writeName(this.parent, name)
    return created
  }

  async directory(name: string, previous: string): Promise<DriveFile> {
    let matches = await this.matches(name)
    let created = ''
    if (!matches.length && !previous) {
      await this.checkAccount()
      this.submitted = true
      try {
        created = await this.createFolder(name)
      } catch (err) {
        const reason = (err as Error).message
        if (reason === 'upload-login' || reason === 'upload-verification') {
          this.submitted = false
          throw new Error(reason === 'upload-login' ? 'login' : 'verification')
        }
        throw new Error(reason)
      }
      for (let trial = 0; trial < 4; trial++) {
        if (trial) await new Promise<void>((resolve) => setTimeout(resolve, 650))
        matches = await this.matches(name)
        if (matches.length) break
      }
    }
    if (matches.length !== 1 || !matches[0].folder || matches[0].name !== name) {
      throw new Error(previous ? 'replaced' : this.submitted ? 'receipt' : 'duplicate')
    }
    const item = matches[0]
    const key = this.identity(item)
    if (!key || !validParent(this.platform, item.id) || item.id === this.parent || (created && key !== created) ||
      item.id === '0' || item.id === '/' || (previous && key !== previous)) throw new Error('replaced')
    await this.checkAccount()
    return item
  }

  private sameSize(entry: DriveFile, size: number): boolean {
    if (this.platform === 'aliyun' && entry.exactBytes === false) return false
    // Lanzou reports rounded labels, so require an exact provider-issued ID
    // and name. The opaque ID, not a rounded size, identifies a prior upload.
    if (Number(entry.bytes) === size) return true
    if (entry.exactBytes !== false) return false
    if (this.platform === 'ilanzou') return entry.bytes === Math.max(1, Math.ceil(size / 1024)) * 1024
    if (this.platform === 'feijipan') return entry.bytes === Math.max(1, Math.round(size / 1024)) * 1024
    return this.platform === 'lanzou'
  }

  async verifyCompleted(name: string, size: number, key: string, md5: string = ''): Promise<void> {
    this.check()
    // Only prior receipts share this snapshot. Preflight, commit and final
    // confirmation always obtain fresh listings from the selected account.
    if (!this.verifiedFolder) {
      const index = new Map<string, DriveFile[]>()
      for (const entry of await this.list()) {
        const folded = entry.name.normalize('NFC').toLowerCase()
        const existing = index.get(folded)
        if (existing) existing.push(entry)
        else index.set(folded, [entry])
      }
      this.verifiedFolder = index
    }
    const rows = this.verifiedFolder.get(name.normalize('NFC').toLowerCase()) ?? []
    if (rows.length !== 1 || rows[0].folder || rows[0].name !== name ||
      !this.sameSize(rows[0], size) || this.identity(rows[0]) !== key ||
      (md5 && rows[0].md5 && contentMd5(rows[0].md5) !== md5)) throw new Error('replaced')
  }

  async confirm(file: UploadFile, id: string): Promise<string> {
    file.confirming()
    const remote = await this.receipt(file.name, file.size, id, file.originalMd5)
    await file.unchanged()
    await this.checkAccount()
    return remote
  }

  async confirmRapid(file: RapidFile, id: string): Promise<string> {
    if (!this.submitted || !contentMd5(file.md5)) throw new Error('receipt')
    const remote = await this.receipt(file.name, file.size, id, file.md5, true)
    await this.checkAccount()
    return remote
  }

  private async receipt(name: string, size: number, id: string, digest: string = '',
    rapid: boolean = false): Promise<string> {
    // Only directory reads share this visibility budget. A submitted write
    // stays locked if the result is still missing or its identity conflicts.
    for (let trial = 0; trial < 8; trial++) {
      this.check()
      if (trial > 0) await UploadParts.pause(this, 750)
      this.check()
      let matches: DriveFile[]
      try { matches = await this.matches(name, true) }
      catch (error) {
        this.check()
        if ((error as Error).message !== 'network' || trial === 7) throw error as Error
        continue
      }
      if (!matches.length) continue
      const entry = matches[0]
      const remote = this.identity(entry)
      if (matches.length !== 1 || entry.folder || entry.name !== name || !this.sameSize(entry, size) ||
        !remote || (id && id !== remote)) throw new Error('receipt')
      if (rapid) {
        if (entry.exactBytes === false || entry.downloadBlocked) throw new Error('receipt')
        // An eventually consistent list may show the item before its metadata.
        if (!entry.md5) continue
      }
      // Relays use the checksum computed while reading the upload file.
      // Some drives omit it from ordinary receipts, but a conflict is never OK.
      if (digest && entry.md5 && contentMd5(entry.md5) !== digest) throw new Error('receipt')
      if (this.platform === 'wopan' && this.remote instanceof WopanUpload) this.remote.verifyReceipt(entry)
      return remote
    }
    throw new Error('pending')
  }

  checkPart(url: string, part: number, upload: string): void {
    this.check()
    verifyUploadURL(this.platform, url, this.cookie, part, upload)
  }

  async putPart(url: string, contentType: string, body: ArrayBuffer,
    progress: (ratio: number) => void): Promise<UploadResponse> {
    this.check()
    if ((!this.pan && !this.ali) || !body.byteLength) throw new Error('host')
    verifyUploadURL(this.platform, url, this.cookie)
    const headers: UploadFields = {}
    if (contentType) {
      if (!/^[a-zA-Z0-9.+_-]{1,64}\/[a-zA-Z0-9.+_-]{1,100}$/.test(contentType)) throw new Error('host')
      headers['Content-Type'] = contentType
    }
    return this.transmit(true, 'PUT', url, headers, body, progress)
  }

  async putMobile(address: string, size: number, source: rcp.GetDataCallback,
    progress: (ratio: number) => void): Promise<UploadResponse> {
    if (!this.mobile || this.platform !== 'c139') throw new Error('host')
    verifyUploadURL(this.platform, address, this.cookie)
    return this.transmit(true, 'PUT', address, { 'Content-Type': 'application/octet-stream',
      'Content-Length': String(size), 'Origin': 'https://yun.139.com', 'Referer': 'https://yun.139.com/' }, source, progress)
  }

  async prepare115(file: UploadFile): Promise<UploadReply> {
    if (!this.disk115 || this.platform !== 'pan115') throw new Error('host')
    const response = await this.transmit(false, 'POST', 'https://uplb.115.com/3.0/sampleinitupload.php',
      { 'Content-Type': 'application/x-www-form-urlencoded', 'Referer': 'https://115.com/',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36' },
      'filename=' + encodeURIComponent(file.name) + '&filesize=' + file.size + '&target=U_1_' + this.parent + '&path=')
    const result = parseReply(response.raw, true)
    const code = Number(result['errno'] ?? result['errNo'] ?? result['code'] ?? 0)
    if ([99, 401, 990001].includes(code)) throw new Error('login')
    checkUploadFlags(result)
    if (code !== 0 || (result['state'] !== undefined && !['true', '1'].includes(String(result['state'])))) {
      throw new Error('refused')
    }
    for (const key of ['object', 'policy', 'accessid', 'signature', 'callback', 'host']) {
      const value = replyValue(result, key)
      for (const entry of this.cookie.split(';')) {
        const secret = entry.slice(entry.indexOf('=') + 1).trim()
        if (secret.length >= 8 && value.includes(secret)) throw new Error('host')
      }
      if (!value || value.length > 32768 || /[\x00-\x1f\x7f]|(?:^|[;&\s])(?:UID|CID|SEID|KID)=/i.test(value)) {
        throw new Error('reply')
      }
    }
    return result
  }

  async post115(origin: string, form: rcp.MultipartForm, progress: (ratio: number) => void): Promise<UploadResponse> {
    if (!this.disk115 || this.platform !== 'pan115' || !origin ||
      origin !== ossOrigin(origin, origin.slice(8).split('.')[0])) throw new Error('host')
    return this.transmit(true, 'POST', origin + '/', {
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36'
    }, form, progress)
  }

  async putCT(address: string, name: string, size: number, hash: string, source: rcp.GetDataCallback,
    progress: (ratio: number) => void): Promise<UploadResponse> {
    if (!this.web || this.platform !== 'ctfile' || this.web.uploadSpace() !== this.workspace ||
      !this.workspace || !/^[a-f0-9]{32}$/.test(hash)) throw new Error('space')
    const base = ctUploadURL(address, this.cookie)
    const url = base + (base.includes('?') ? '&' : '?') + 'hash=' + hash +
      '&path=' + encodeURIComponent(name) + '&contentlength=' + String(size)
    const headers: UploadFields = { 'Referer': 'https://my.ctfile.com/', 'Accept-Language': 'zh-CN',
      'Content-Type': 'application/octet-stream', 'Content-Length': String(size) }
    return this.transmit(true, 'PUT', url, headers, source, progress)
  }

  async send(method: rcp.HttpMethod, url: string, headers: UploadFields, body?: rcp.RequestContent,
    progress?: (ratio: number) => void): Promise<UploadResponse> {
    if (!this.api) throw new Error('host')
    const target = url.split('?')[0]
    let allowed = false
    if (this.platform === 'lanzou') {
      allowed = method === 'POST' && url === 'https://pc.woozooo.com/html5up.php'
    } else if (this.platform === 'baidu') {
      allowed = method === 'GET' && target === 'https://d.pcs.baidu.com/rest/2.0/pcs/file' &&
        /[?&]method=locateupload(?:&|$)/.test(url)
      if (method === 'POST') {
        allowed = target === this.api + 'create' || target === this.api + 'precreate' ||
          (!!this.storage && target === this.storage + '/rest/2.0/pcs/superfile2' && /[?&]method=upload(?:&|$)/.test(url))
      }
    } else if (this.platform === 'quark' || this.platform === 'uc') {
      const paths = ['file/upload/pre', 'file/update/hash', 'file/upload/auth', 'file/upload/finish']
      allowed = method === 'POST' && paths.some((path: string) => target === this.api + path)
      if (this.storage && target.startsWith(this.storage + '/')) {
        allowed = (method === 'POST' || method === 'PUT') &&
          /^OSS [A-Za-z0-9+\/_=:.-]{1,8192}$/.test(headers['Authorization'] ?? '')
      }
    }
    if (!allowed) throw new Error('host')
    return this.transmit(false, method, url, headers, body, progress)
  }

  private async transmit(signed: boolean, method: rcp.HttpMethod, url: string, headers: UploadFields,
    body?: rcp.RequestContent, progress?: (ratio: number) => void): Promise<UploadResponse> {
    await this.checkAccount()
    // A grant may have arrived during another PUT's Retry-After. Wait for
    // every active limit and revalidate the account before creating a client.
    let held = UploadParts.cooldown(this)
    while (held) {
      await held
      await this.checkAccount()
      held = UploadParts.cooldown(this)
    }
    const object = signed || !!this.storage && url.startsWith(this.storage + '/')
    const pcs = this.platform === 'baidu' && url.startsWith('https://d.pcs.baidu.com/rest/2.0/pcs/file?')
    const initialize115 = this.platform === 'pan115' && method === 'POST' && url === 'https://uplb.115.com/3.0/sampleinitupload.php'
    if (/[\s\\#]/.test(url) || (!(this.api && url.startsWith(this.api)) && !pcs && !initialize115 && !object)) {
      throw new Error('host')
    }
    if (this.remote && (!signed || !uploadObjectRoute(this.platform, method, url) ||
      (this.cookie.length >= 8 && (url.includes(this.cookie) || url.includes(encodeURIComponent(this.cookie)))))) {
      throw new Error('host')
    }
    const requestHeaders: UploadFields = {}
    for (const key of Object.keys(headers)) {
      if (!/^[a-zA-Z0-9_-]+$/.test(key) || /^(?:cookie|host|proxy-authorization)$/i.test(key) ||
        /[\r\n\x00]/.test(headers[key])) throw new Error('host')
      if (this.remote && (key.toLowerCase() === 'x-captcha-token' ||
        /^\s*(?:Basic|Bearer)\s+/i.test(headers[key]) || (this.cookie.length >= 8 && headers[key].includes(this.cookie)))) {
        throw new Error('host')
      }
      requestHeaders[key] = headers[key]
    }
    if (!object || this.platform === 'baidu') requestHeaders['Cookie'] = this.cookie
    else if (!signed && !requestHeaders['Authorization']) throw new Error('host')

    const transfer: rcp.TransferConfiguration = { autoRedirect: false,
      timeout: { connectMs: 10000, transferMs: this.web || this.mobile || this.disk115 && object ? 1800000 : object ? 180000 : 25000 } }
    if ((this.platform === 'lanzou' || this.disk115 && object) && deviceInfo.sdkApiVersion >= 26) {
      transfer.httpVersionSelectCallback = (_url: rcp.URL): rcp.HttpVersion => '1.1'
    }
    let meter: UploadMeter | undefined
    const session: rcp.Session = rcp.createSession({ requestConfiguration: {
      transfer,
      tracing: { httpEventsHandler: {
        onUploadProgress: (total: number, sent: number) => {
          if (!progress || this.stopped || this.partsFailed || !this.clients.has(session) || !this.current()) return
          meter?.sample(total, sent)
          if (total > 0 && sent >= 0) progress(Math.min(1, sent / total))
        }
      } }
    } })
    this.clients.add(session)
    try {
      const request = new rcp.Request(url, method, requestHeaders, body)
      // Only byte-carrying requests have file progress. Never measure
      // metadata POSTs or derive wire bytes from provider progress ratios.
      if (progress && body !== undefined) meter = this.openMeter?.()
      let length = 0
      const chunks: ArrayBuffer[] = []
      request.destination = (chunk: ArrayBuffer): void => {
        if (length > 1024 * 1024 || this.stopped || !chunk.byteLength) return
        length += chunk.byteLength
        if (length <= 1024 * 1024) chunks.push(chunk)
        else {
          try { session.cancel(request) } catch {}
        }
      }
      let response: rcp.Response
      // A sibling may have failed (or the account changed) while the
      // credential check resolved, before this client joined the live set.
      this.check()
      try { response = await session.fetch(request) } catch (error) {
        this.check()
        // Only resolve/connect failures are known to precede the payload.
        // Never replay a partial/absent reply, a timeout, or a TLS rejection.
        if (progress && !this.submitted && !length && error &&
          [1007900006, 1007900007].includes((error as BusinessError).code)) throw partFailure(0, '', '')
        throw new Error(length > 1024 * 1024 ? 'reply' : 'network')
      }
      this.check()
      if (length > 1024 * 1024) throw new Error('reply')
      const status = response.statusCode
      if (progress && !this.submitted && [408, 429, 500, 502, 503, 504].includes(status)) {
        const failure = new Error(status === 429 ? 'rate-limit' : 'network')
        const keys = Object.keys(response.headers)
        const fields = keys.filter((key: string) => key.toLowerCase() === 'retry-after')
        if (length > 128 || fields.length > 1 || keys.some((key: string) =>
          /^(?:www-authenticate|location|proxy-authenticate|x-captcha-token)$/i.test(key))) {
          throw UploadParts.noteLimit(this, failure)
        }
        let delay = ''
        if (fields.length) {
          try { delay = header(response.headers, 'retry-after') } catch { throw UploadParts.noteLimit(this, failure) }
          if (!delay) throw UploadParts.noteLimit(this, failure)
        }
        let text = ''
        for (const part of chunks) {
          for (const byte of new Uint8Array(part)) text += String.fromCharCode(byte)
        }
        throw UploadParts.noteLimit(this, partFailure(status, text, delay))
      }
      if (status === 429) throw new Error('rate-limit')
      if (this.platform === 'wopan' && signed && method === 'HEAD') {
        // An unsupported HEAD still proves reachability. Never reroute an
        // explicit rate limit, redirect or authorization failure to another node.
        if (status === 405 || (status >= 200 && status < 300)) return { raw: '', etag: '', date: '' }
        if (status >= 500 && status < 600) throw new Error('network')
        throw new Error(status >= 300 && status < 400 ? 'host' : 'refused')
      }
      if (status === 401 && !object) throw new Error('login')
      if (status >= 300 && status < 400) throw new Error('host')
      if ([408, 500, 502, 503, 504].includes(status)) throw new Error('network')
      if (![200, 201, 204].includes(status)) throw new Error('refused')
      const data = new Uint8Array(length)
      let offset = 0
      for (const part of chunks) {
        data.set(new Uint8Array(part), offset)
        offset += part.byteLength
      }
      const raw = length ? util.TextDecoder.create('utf-8').decodeToString(data) : ''
      if (object && !this.remote && this.platform !== 'baidu' && this.platform !== 'ctfile' && this.platform !== 'pan115') {
        checkStorageReply(raw, method === 'POST')
      }
      return { raw, etag: header(response.headers, 'etag'), date: header(response.headers, 'date') }
    } finally {
      meter?.close()
      meter = undefined
      this.clients.delete(session)
      try { session.close() } catch {}
    }
  }
}
