// AGPL-3.0-only. Read-only share downloads follow guangya.dart, ctfile.dart,
// tianyi.dart and wopan.dart. A resolver is scoped to one foreground selection.
// It cannot create files, transfer shares, or forward a login to a storage node.
import { util } from '@kit.ArkTS'
import { Link, classify, hostOf } from '../../core/Links'
import { AccountStore } from '../AccountStore'
import { DriveFile } from '../Files'
import { Login } from '../drives/Protocol'
import { DriveTransport } from '../drives/Transport'
import { Wopan } from '../drives/Wopan'

type TicketRow = Record<string, Object>
type TicketFields = Record<string, string>
type TicketFetch = (url: string, headers: TicketFields, body: string) => Promise<TicketRow>

export interface ShareTicket {
  url: string
  headers: TicketFields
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
  private stopped: boolean = false
  private release?: () => void

  constructor(link: Link) {
    this.link = link
    if (classify(hostOf(link.url)) !== link.platform) throw new Error('网盘来源不匹配')
    if (['guangya', 'tianyi', 'wopan'].includes(link.platform)) {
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
      const url = await this.unicom.downloadByFid(file.grant)
      ticket = verifyTicket(url, { 'Referer': 'https://pan.wo.cn/', 'User-Agent': ticketAgent })
    } else if (this.link.platform === 'tianyi') {
      ticket = await this.tianyi(file, pass, fetch)
    } else if (this.link.platform === 'guangya') {
      ticket = await this.guangya(file, pass, fetch)
    } else if (this.link.platform === 'ctfile') {
      ticket = await this.ctfile(file, pass, fetch)
    } else throw new Error('请在网盘官网查看该分享')
    await this.check()
    return ticket
  }

  private async tianyi(file: DriveFile, pass: string, fetch: TicketFetch): Promise<ShareTicket> {
    if (!this.login?.cookie || !this.login.access || /[\r\n]/.test(this.login.access)) throw new Error('请先登录网盘')
    const share = file.grant ?? ''
    if (!/^\d{1,32}$/.test(file.id) || !/^\d{1,32}$/.test(share)) throw new Error(staleFile)
    const origin = 'https://cloud.189.cn'
    const url = ticketQuery(origin + '/api/open/file/getFileDownloadUrl.action',
      { 'fileId': file.id, 'dt': '1', 'shareId': share, 'noCache': String(Date.now()) })
    const cookie = this.login.access + (pass ? '; share_' + share + '=' + pass : '')
    const data = await fetch(url, { 'Cookie': cookie, 'Referer': origin + '/web/', 'Origin': origin,
      'Sign-Type': '1', 'Accept': 'application/json', 'User-Agent': ticketAgent }, '')
    for (const key of ['errorCode', 'res_code', 'code']) {
      const code = ticketField(data, [key])
      if (['401', 'InvalidSessionKey', 'CommonInvalidSessionKey', 'SafeAccessLoginTimeout', 'InvalidAccessToken',
        'AccessTokenHasExpired', 'AccessTokenHasExired', 'UserNotLogin'].includes(code)) throw new Error('登录已过期，请重新登录')
      if (code === 'FileTooLarge') throw new Error('该文件超出天翼下载大小限制')
      if (!['', '0', 'success'].includes(code.toLowerCase())) throw new Error(noTicket)
    }
    if (data['success'] === false) throw new Error(noTicket)
    if (data['fileId'] !== undefined && String(data['fileId']) !== file.id) throw new Error(staleFile)
    const target = ticketField(data, ['fileDownloadUrl']).replace(/&amp;/g, '&')
      .replace(/^http:\/\/download\.cloud\.189\.cn\//i, 'https://download.cloud.189.cn/')
    return verifyTicket(target, { 'Referer': origin + '/', 'User-Agent': ticketAgent })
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
