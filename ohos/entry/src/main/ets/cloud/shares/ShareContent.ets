// AGPL-3.0-only. Read-only share downloads follow guangya.dart, ctfile.dart,
// tianyi.dart, feijipan.dart and wopan.dart. A resolver is scoped to one foreground selection.
// It cannot create files, transfer shares, or forward a login to a storage node.
import { util } from '@kit.ArkTS'
import { cryptoFramework as crypto } from '@kit.CryptoArchitectureKit'
import { Link, classify, hostOf } from '../../core/Links'
import { AccountStore } from '../AccountStore'
import { publicAllowed, publicContent } from '../ContentLinks'
import { recordField } from '../ShareCodec'
import { RecordDisk } from '../drives/RecordDisk'
import { DriveFile } from '../Files'
import { Login } from '../drives/Protocol'
import { DriveTransport } from '../drives/Transport'
import { Tianyi } from '../drives/Tianyi'
import { Wopan } from '../drives/Wopan'

type TicketRow = Record<string, Object>
type TicketFields = Record<string, string>
type TicketFetch = (url: string, headers: TicketFields, body: string) => Promise<TicketRow>

export interface ShareTicket {
  url: string
  headers: TicketFields
}

interface PlaneGrant {
  parent: string
  revision: number
  ancestor?: PlaneGrant
  share: string
  uuid: string
  id: string
  name: string
  folder: boolean
  bytes: number
  download: string
}

// The public share endpoint returns the same wire format as recordField,
// not the personal-drive redirect. Reject malformed blocks and invalid UTF-8.
async function planeDownloadUrl(raw: string): Promise<string> {
  if (!raw || raw.length > 16384 || raw.length % 32 !== 0 || !/^[0-9a-f]+$/i.test(raw)) throw new Error(noTicket)
  try {
    const data = new Uint8Array(raw.length / 2)
    for (let i = 0; i < data.length; i++) data[i] = Number.parseInt(raw.slice(i * 2, i * 2 + 2), 16)
    const key = new util.TextEncoder().encodeInto('dingHao-disk-app')
    const sym = await crypto.createSymKeyGenerator('AES128').convertKey({ data: key })
    const cipher = crypto.createCipher('AES128|ECB|PKCS7')
    await cipher.init(crypto.CryptoMode.DECRYPT_MODE, sym, null)
    const decoded = (await cipher.doFinal({ data })).data
    return util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(decoded)
  } catch { throw new Error(noTicket) }
}

const staleFile = '分享文件已变化，请重新选择'
const noTicket = '网盘未提供有效下载地址，请在官网查看权限'
const ticketAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/132.0.0.0 Safari/537.36'

function ticketField(row: TicketRow, keys: string[]): string {
  for (const key of keys) {
    const v = row[key]
    if (typeof v === 'string' && v || typeof v === 'number') return String(v)
  }
  return ''
}

function ticketQuery(url: string, args: TicketFields): string {
  return url + '?' + Object.keys(args).map((k: string) => k + '=' + encodeURIComponent(args[k])).join('&')
}

function verifyTicket(url: string, headers: TicketFields): ShareTicket {
  // The API may sign a public CDN outside its web origin. Only non-sensitive
  // download headers are allowed, regardless of the selected login or host.
  const host = hostOf(url)
  if (!/^https:\/\/[a-z0-9.-]{1,253}(?::443)?\//i.test(url) || url.length > 8192 || /[\s\\#\x00-\x1f\x7f]/.test(url) ||
    !/\.[a-z]{2,24}$/.test(host) || /\.(?:local|localhost|internal|home|lan|arpa|invalid)$/.test(host) ||
    !host.split('.').every((part: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(part))) {
    throw new Error(noTicket)
  }
  try {
    const decoded = decodeURIComponent(url)
    if (/[\x00-\x1f\x7f\\]|[?&](?:authorization|cookie|appToken|access_token|refresh_token|password|LOGIN_USER|JSESSIONID)=/i.test(decoded)) {
      throw new Error(noTicket)
    }
  } catch { throw new Error(noTicket) }
  return { url, headers }
}

export class ShareContent {
  private link: Link
  private login?: Login
  private unicom?: Wopan
  private sky?: Tianyi
  private skyId: string = ''
  private skyFolder: boolean = false
  private originals: WeakMap<DriveFile, DriveFile> = new WeakMap()
  private stopped: boolean = false
  private release?: () => void
  private planeGrants: WeakMap<DriveFile, PlaneGrant> = new WeakMap()
  private planeFolders: Map<string, PlaneGrant> = new Map()
  private planeRevisions: Map<string, number> = new Map()
  private planeBlocked: Set<string> = new Set()
  private planeAccount?: RecordDisk
  private planeUser: string = ''

  constructor(link: Link) {
    this.link = link
    if (classify(hostOf(link.url)) !== link.platform) throw new Error('网盘来源不匹配')
    if (['guangya', 'tianyi', 'wopan', 'feijipan'].includes(link.platform)) {
      this.login = AccountStore.active(link.platform)
      if (this.login && this.login.platform !== link.platform) throw new Error('网盘来源不匹配')
    }
    if ((link.platform === 'tianyi' && !this.login?.cookie) || (link.platform === 'wopan' && !this.login?.access)) {
      throw new Error('请先登录网盘')
    }
    if (this.login && link.platform === 'wopan') this.unicom = new Wopan(this.login, new DriveTransport(this.login))
  }

  usesAccount(): boolean { return !!this.login }

  cancel(): void {
    this.stopped = true
    this.release?.()
    this.unicom?.close()
    this.sky?.close()
    this.sky = undefined
    this.originals = new WeakMap()
    this.planeAccount?.close()
    this.planeAccount = undefined
    this.planeRevisions.clear()
    this.planeBlocked.clear()
    this.planeFolders.clear()
    this.login = undefined
  }

  private async check(): Promise<void> {
    if (this.stopped) throw new Error('已停止')
    if (this.login && !await AccountStore.confirm(this.login)) throw new Error('登录状态已变更，请重新打开分享')
    if (this.stopped) throw new Error('已停止')
  }

  async children(shareId: string, folder: string): Promise<TicketRow[]> {
    if (!this.unicom) throw new Error('请先登录网盘')
    await this.check()
    const rows = await this.unicom.shareFiles(shareId, folder)
    await this.check()
    return rows
  }

  async direct(file: DriveFile, pass: string, fetch: TicketFetch): Promise<ShareTicket> {
    if (file.folder || !file.id || file.id.length > 512 || /[\x00-\x1f\x7f]/.test(file.id) ||
      !/^[a-zA-Z0-9_-]{0,32}$/.test(pass)) throw new Error('请选择有效的分享文件')
    await this.check()
    let ticket: ShareTicket
    if (this.unicom) {
      if (!file.grant) throw new Error('联通云盘未返回文件下载标识，请重新打开分享')
      const grant = this.checkedFile(file)
      const url = await this.unicom.downloadByFid(file.grant, grant)
      if (this.checkedFile(file) !== grant) throw new Error(staleFile)
      ticket = verifyTicket(url, { 'Referer': 'https://pan.wo.cn/', 'User-Agent': ticketAgent })
    } else if (this.link.platform === 'tianyi') {
      ticket = await this.tianyi(file, pass)
    } else if (this.link.platform === 'guangya') {
      ticket = await this.guangya(file, pass, fetch)
    } else if (this.link.platform === 'ctfile') {
      ticket = await this.ctfile(file, pass, fetch)
    } else if (this.link.platform === 'feijipan') {
      ticket = await this.feijipan(file, pass, fetch)
    } else throw new Error('请在网盘官网查看该分享')
    await this.check()
    return ticket
  }

  static planeProfile(args: TicketFields, headers: TicketFields): void {
    args['devModel'] = 'Chrome'
    args['devVersion'] = /Chrome\/([\d.]+)/.exec(ticketAgent)?.[1] ?? ''
    headers['User-Agent'] = ticketAgent
  }

  // A recursive scan can move between branches. A refresh (even a failed
  // one) invalidates the whole affected subtree without revoking siblings.
  private checkPlaneLineage(grant: PlaneGrant): void {
    let row: PlaneGrant | undefined = grant
    while (row) {
      if (this.planeRevisions.get(row.parent) !== row.revision ||
        (row.folder && (this.planeBlocked.has(row.id) || this.planeFolders.get(row.id) !== row))) {
        throw new Error(staleFile)
      }
      row = row.ancestor
    }
  }

  private planeParent(parent: string): PlaneGrant | undefined {
    if (!parent) return undefined
    const folder = this.planeFolders.get(parent)
    if (!folder || this.planeBlocked.has(parent)) throw new Error('该分享目录未开放下载，请核对权限')
    this.checkPlaneLineage(folder)
    return folder
  }

  beginPlaneDirectory(parent: string): void {
    if (this.stopped || this.link.platform !== 'feijipan') throw new Error('已停止')
    this.planeParent(parent)
    this.planeRevisions.set(parent, (this.planeRevisions.get(parent) ?? 0) + 1)
  }

  planeDirectory(parent: string, share: string, uuid: string, rows: DriveFile[], allowed: Set<DriveFile>): void {
    const revision = this.planeRevisions.get(parent)
    if (this.stopped || !revision) throw new Error('已停止')
    const ancestor = this.planeParent(parent)
    for (const file of rows) {
      const prior = file.folder ? this.planeFolders.get(file.id) : undefined
      if (!allowed.has(file) || (prior && prior.parent !== parent)) {
        if (file.folder) this.planeBlocked.add(file.id)
        continue
      }
      const grant: PlaneGrant = { parent, revision, ancestor, share, uuid, id: file.id, name: file.name,
        folder: file.folder, bytes: file.bytes, download: file.download }
      if (file.folder) this.planeFolders.set(file.id, grant)
      this.planeGrants.set(file, grant)
    }
  }

  private planeGrant(file: DriveFile): PlaneGrant {
    const grant = this.planeGrants.get(file)
    if (!grant) throw new Error('分享文件未开放下载，请核对权限')
    this.checkPlaneLineage(grant)
    if (file.id !== grant.id || file.folder !== grant.folder ||
      file.name !== grant.name || file.bytes !== grant.bytes || file.download !== grant.download) throw new Error(staleFile)
    return grant
  }

  async checkPlaneSelection(files: DriveFile[]): Promise<void> {
    await this.check()
    for (const file of files) this.planeGrant(file)
  }

  private planeTarget(target: string, headers: TicketFields): ShareTicket {
    const ticket = verifyTicket(target, headers)
    const decoded = decodeURIComponent(target)
    const token = this.login?.access
    if ((token && (target.includes(token) || decoded.includes(token))) ||
      /[?&](?:code|passcode|pwd|share_token|uuid|devCode|thumbnail|preview|x-oss-process|resize)=/i.test(decoded) ||
      /\/(?:ws|app|s|share|thumb|thumbnail|preview)(?:[/?]|$)/i.test(decoded.split('?')[0])) throw new Error(noTicket)
    return ticket
  }

  private async feijipan(file: DriveFile, pass: string, fetch: TicketFetch): Promise<ShareTicket> {
    const grant = this.planeGrant(file)
    const origin = 'https://www.feijipan.com'
    const headers: TicketFields = { 'Origin': origin, 'Referer': origin + '/', 'Accept-Language': 'zh-CN',
      'User-Agent': ticketAgent }
    if (grant.download) return this.planeTarget(publicContent('feijipan', grant.download), headers)
    const login = this.login
    const uuid = login?.device || grant.uuid
    if (!/^[A-Za-z0-9_-]{8,128}$/.test(uuid) || !/^\d{1,32}$/.test(grant.id) ||
      !/^[a-zA-Z0-9]{4,64}$/.test(grant.share)) throw new Error(staleFile)
    let user = ''
    if (login) {
      if (!login.access || login.cookie || login.access.length > 8192 || /[\s\x00-\x1f\x7f]/.test(login.access)) {
        throw new Error('登录已过期，请重新登录')
      }
      user = login.subject || this.planeUser
      if (!user) {
        this.planeAccount = new RecordDisk(login, new DriveTransport(login))
        try { user = await this.planeAccount.identify() }
        catch (err) {
          if ((err as Error).message === '登录已过期，请重新登录') throw new Error('登录已过期，请重新登录')
          throw new Error('暂时无法确认网盘账号，请稍后重试')
        }
        finally { this.planeAccount?.close(); this.planeAccount = undefined }
        await this.check()
        this.planeUser = user
      }
      if (!/^[1-9]\d{0,31}$/.test(user)) throw new Error('网盘账号信息不完整，请重新登录')
    }
    const now = String(Date.now())
    const args: TicketFields = { 'uuid': uuid, 'devType': '6', 'devCode': uuid, 'appVersion': '',
      'timestamp': await recordField(now, true), 'extra': '2', 'shareId': grant.share, 'code': pass, 'enable': '1',
      'downloadId': await recordField(grant.id + '|' + user, true), 'auth': await recordField(grant.id + '|' + now, true) }
    ShareContent.planeProfile(args, headers)
    let url = ticketQuery('https://api.feijipan.com/ws/file/download', args)
    if (login) url += '&appToken=' + encodeURIComponent(login.access).replace(/%3A/gi, ':')
    await this.check()
    this.planeGrant(file)
    const reply = await fetch(url, headers, '')
    await this.check()
    if (Number(reply['code']) === -2) throw new Error(login ? '登录已过期，请重新登录' : '请先登录网盘')
    if (Number(reply['code']) !== 200 || !publicAllowed(reply) || [-1, 1, 2].includes(Number(reply['status']))) {
      throw new Error(noTicket)
    }
    if ((reply['fileId'] !== undefined && String(reply['fileId']) !== grant.id) ||
      (reply['shareId'] !== undefined && String(reply['shareId']) !== grant.share)) throw new Error(staleFile)
    const target = await planeDownloadUrl(ticketField(reply, ['downloadUrl']))
    this.planeGrant(file)
    return this.planeTarget(target, headers)
  }

  private remember(file: DriveFile): void {
    if (file.folder || file.downloadBlocked || !file.grant) return
    this.originals.set(file, { id: file.id, name: file.name, bytes: file.bytes, modified: file.modified,
      folder: false, download: '', grant: file.grant, exactBytes: file.exactBytes })
  }

  private checkedFile(file: DriveFile): DriveFile {
    if (file.downloadBlocked) throw new Error(noTicket)
    const grant = this.originals.get(file)
    if (this.stopped || !grant || file.folder || grant.id !== file.id || grant.name !== file.name ||
      grant.bytes !== file.bytes || grant.modified !== file.modified || grant.grant !== file.grant ||
      grant.exactBytes !== file.exactBytes) throw new Error(staleFile)
    return grant
  }

  unicomFile(file: DriveFile, row: TicketRow): void {
    if (!this.unicom?.allowsShare(row)) file.downloadBlocked = true
    this.remember(file)
  }

  // Only the refreshed share listing can select a download. The video
  // endpoint distinguishes a shared folder from a single-file share.
  tianyiDirectory(share: string, folder: boolean, files: DriveFile[]): void {
    if (this.stopped || this.link.platform !== 'tianyi' || !/^[1-9]\d{0,31}$/.test(share) ||
      (this.skyId && (this.skyId !== share || this.skyFolder !== folder))) throw new Error(staleFile)
    this.skyId = share
    this.skyFolder = folder
    for (const file of files) if (file.grant === share) this.remember(file)
  }

  private async tianyi(file: DriveFile, pass: string): Promise<ShareTicket> {
    if (!this.login?.cookie || !this.login.access || /[\r\n]/.test(this.login.access)) throw new Error('请先登录网盘')
    const grant = this.checkedFile(file)
    if (!this.sky) this.sky = new Tianyi(this.login, new DriveTransport(this.login))
    const drive = this.sky
    const url = await drive.shareDownload(grant, this.skyId, pass, this.skyFolder)
    if (this.sky !== drive || this.checkedFile(file) !== grant) throw new Error(staleFile)
    return verifyTicket(url, drive.downloadHeaders(url))
  }

  private async guangya(file: DriveFile, pass: string, fetch: TicketFetch): Promise<ShareTicket> {
    const share = /^https?:\/\/[a-zA-Z0-9.-]+\/(?:#\/)?s\/([a-zA-Z0-9_-]{1,128})\/?(?:[?#]|$)/i.exec(this.link.url)?.[1]
    if (!share) throw new Error('请核对光鸭分享地址')
    const origin = 'https://www.guangyapan.com'
    const base = 'https://api.guangyapan.com/userres/v1/'
    const headers: TicketFields = { 'Content-Type': 'application/json', 'Origin': origin, 'Referer': origin + '/',
      'User-Agent': ticketAgent, 'dt': '4', 'did': this.login?.device || util.generateRandomUUID().replace(/-/g, '') }
    const info: TicketRow = { 'shareId': share, 'code': pass }
    const grant = await fetch(base + 'get_share_access_token', headers, JSON.stringify(info))
    if (grant['success'] === false || grant['error'] || Number(grant['code'] ?? 0) !== 0) throw new Error('光鸭分享授权未通过')
    const access = ticketField((grant['data'] as TicketRow) ?? grant, ['accessToken', 'access_token'])
    if (!access || access.length > 8192 || /[\x00-\x1f]/.test(access)) throw new Error('光鸭未返回分享凭据')
    await this.check()
    if (this.login) {
      if (!this.login.access || /[\r\n]/.test(this.login.access)) throw new Error('请先登录网盘')
      headers['Authorization'] = 'Bearer ' + this.login.access
    }
    const payload: TicketRow = { 'fileId': file.id, 'accessToken': access }
    const result = await fetch(base + 'get_share_download_url', headers, JSON.stringify(payload))
    const code = Number(result['code'] ?? 0)
    if (code === 401 || result['error'] === 'unauthenticated') {
      throw new Error(this.login ? '登录已过期，请重新登录' : '请先登录网盘')
    }
    if (code === 207) throw new Error('光鸭要求先转存，此文件无法直接下载')
    if (code !== 0 || result['success'] === false || result['error']) throw new Error(noTicket)
    const data = (result['data'] as TicketRow) ?? result
    const size = ticketField(data, ['size', 'fileSize'])
    if (data['fileId'] !== undefined && String(data['fileId']) !== file.id ||
      file.bytes > 0 && size && Number(size) !== file.bytes) throw new Error(staleFile)
    const url = ticketField(data, ['signedURL', 'signedUrl', 'downloadUrl', 'download_url', 'url', 'cdnUrl'])
    return verifyTicket(url, { 'Referer': origin + '/', 'User-Agent': ticketAgent })
  }

  private async delay(seconds: number): Promise<void> {
    if (this.stopped) throw new Error('已停止')
    if (!Number.isSafeInteger(seconds) || seconds < 0 || seconds > 300) throw new Error('请稍后再试城通下载')
    if (seconds === 0) return
    await new Promise<void>((resolve) => {
      const timer = setTimeout(() => {
        this.release = undefined
        resolve()
      }, seconds * 1000)
      this.release = () => {
        clearTimeout(timer)
        this.release = undefined
        resolve()
      }
    })
    if (this.stopped) throw new Error('已停止')
  }

  private async ctfile(file: DriveFile, pass: string, fetch: TicketFetch): Promise<ShareTicket> {
    const link = file.grant || this.link.url
    const route = /^https?:\/\/[a-z0-9.-]+\/(f|file)\/([a-zA-Z0-9_-]{1,512})\/?(?:[?#]|$)/i.exec(link)
    const fid = file.id.replace(/^f/, '')
    if (!route || classify(hostOf(link)) !== 'ctfile' || !/^\d{1,32}$/.test(fid)) throw new Error(staleFile)
    const base = 'https://webapi.ctfile.com/'
    const headers: TicketFields = { 'Referer': 'https://www.ctfile.com/', 'User-Agent': ticketAgent }
    const page = 'https://' + hostOf(link) + '/' + route[1] + '/' + route[2]
    const query = ticketQuery(base + 'getfile.php', { 'path': route[1], 'f': route[2], 'url': page, 'passcode': pass })
    const result = await fetch(query, headers, '')
    if (Number(result['code']) === 423) throw new Error('请在城通官网完成分享验证')
    if (Number(result['code']) !== 200 || !result['file']) throw new Error(noTicket)
    const info = result['file'] as TicketRow
    const name = ticketField(info, ['file_name', 'name'])
    const size = Number(ticketField(info, ['file_size_bytes', 'file_size', 'size']))
    if (ticketField(info, ['file_id']).replace(/^f/, '') !== fid || name !== file.name ||
      (file.bytes > 0 && size !== file.bytes)) throw new Error(staleFile)
    const check = ticketField(info, ['file_chk'])
    const user = ticketField(info, ['userid'])
    const start = ticketField(info, ['start_time']) || '0'
    const seconds = Number(info['wait_seconds'] ?? 0)
    if (!/^\d{1,32}$/.test(user) || !/^\d{1,24}$/.test(start) || !check || check.length > 4096) throw new Error(noTicket)
    // The original countdown is mandatory, and leaving the page cancels the request.
    await this.delay(seconds)
    const target = ticketQuery(base + 'get_down_url.php', { 'uid': user, 'fid': fid, 'file_chk': check,
      'start_time': start, 'wait_seconds': String(seconds) })
    const data = await fetch(target, headers, '')
    if (Number(data['code']) === 423) throw new Error('请在城通官网完成分享验证')
    if (Number(data['code']) !== 200) throw new Error(noTicket)
    const actual = Number(data['file_size'] ?? size)
    if (!Number.isSafeInteger(actual) || actual <= 0 || size > 0 && actual !== size ||
      data['file_id'] !== undefined && String(data['file_id']).replace(/^f/, '') !== fid) throw new Error(staleFile)
    const ticket = verifyTicket(ticketField(data, ['download_url', 'downurl']), headers)
    if (!file.bytes) file.bytes = actual
    return ticket
  }
}
