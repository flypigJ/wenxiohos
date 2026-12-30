// Personal web endpoints from lib/data/providers/baidu.dart and pan115.dart.
// Only call after the user explicitly chooses the current sign-in. Never attach
// these credentials to share links or arbitrary download URLs.
import { accountCookie, AccountStore, CopyBinding } from './AccountStore'
import { checkShare, generatedShareCode, shareDuration, ShareOptions, shareReceipt, wrongShareItems } from './ShareCapabilities'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { Pan115Content } from './Pan115Content'
import { BaiduContent, baiduHeaders, baiduOriginal, netdiskAgent } from './BaiduContent'
import { rcp } from '@kit.RemoteCommunicationKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { ReadBudget, recoverRead } from './drives/ReadRetry'
import { baiduThumbnail, publicAllowed, thumbnailUrl } from './ContentLinks'
import { DriveFile, DriveSource, contentMd5, exactLength, fileTime } from './Files'
import { RestoreRequest } from './drives/Protocol'
import { WifiAccess } from '../transfers/WifiAccess'

type Params = Record<string, string>
type Result = Record<string, Object>
interface FileOp { path: string, newname: string, dest?: string }
interface BaiduTarget {
  path: string
  name: string
  fsid: string
  folder: boolean
  bytes: number
  modified?: number
  md5?: string
}

// The personal mediainfo operation has a distinct web API profile. Neither
// the API cookie nor the listing Referer belongs on its signed media URL.
const baiduVideoWeb = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'
const baiduVideoApp = 'netdisk;13.35.7;24031PN0DC;android-android;12;JSbridge4.4.0;jointBridge;1.1.0;'

function form(input: Params): string {
  return Object.keys(input).map((k: string) => encodeURIComponent(k) + '=' + encodeURIComponent(input[k])).join('&')
}

function value(row: Result, key: string): string {
  const v = row[key]
  return typeof v === 'number' || typeof v === 'string' ? String(v) : ''
}

function baiduKind(row: Result): string {
  if (row['isdir'] === true) return '1'
  if (row['isdir'] === false) return '0'
  return value(row, 'isdir')
}

// A successful outer state cannot override an explicit failure inside the receipt.
function failedReceipt(row: Result, expected: string = '0'): boolean {
  for (const key of ['state', 'success']) {
    if (row[key] !== undefined && row[key] !== true && row[key] !== 1 && row[key] !== '1') return true
  }
  for (const key of ['errno', 'errNo', 'error_code', 'code']) {
    if (row[key] !== undefined && (key === 'code' ? !['0', '200'].includes(value(row, key)) :
      value(row, key) !== expected)) return true
  }
  return false
}

function baiduEcho(row: Result, file: BaiduTarget): boolean {
  return (row['fs_id'] === undefined || value(row, 'fs_id') === file.fsid) &&
    (row['fid'] === undefined || value(row, 'fid') === file.fsid) &&
    (row['path'] === undefined || value(row, 'path') === file.path) &&
    (row['isdir'] === undefined || baiduKind(row) === '0') &&
    (row['server_filename'] === undefined || value(row, 'server_filename') === file.name) &&
    (row['size'] === undefined || exactLength(row['size']) === file.bytes) &&
    (!file.modified || row['server_mtime'] === undefined || fileTime(value(row, 'server_mtime')) === file.modified)
}

// A protocol change is allowed only before any request and only on the same
// explicitly trusted host. Never follow a TLS response down to cleartext.
function baiduSecureNode(url: string): string {
  const target = /^http:\/\//i.test(url) ? 'https://' + url.slice(7) : url
  return baiduOriginal(target) ? target : ''
}

function baiduVideoNode(data: Result, file: BaiduTarget): string {
  const stale = '百度视频信息已变化，请刷新目录'
  if (!baiduEcho(data, file)) throw new Error(stale)
  let entries: Result[] = []
  for (const key of ['info', 'list']) {
    const field = data[key]
    if (field === undefined) continue
    if (Array.isArray(field)) entries = entries.concat(field as Result[])
    else if (key === 'info' && field && typeof field === 'object') entries.push(field as Result)
    else throw new Error(stale)
  }
  if (data['dlink'] !== undefined) entries.push(data)
  if (entries.some((row: Result) => !row || typeof row !== 'object' || Array.isArray(row))) throw new Error(stale)
  const identified = entries.filter((row: Result) => row['fs_id'] !== undefined || row['fid'] !== undefined)
  const matches = identified.length ? identified.filter((row: Result) =>
    (value(row, 'fs_id') || value(row, 'fid')) === file.fsid) : entries
  if (!matches.length && !identified.length) return ''
  if (matches.length !== 1) throw new Error(stale)
  const row = matches[0]
  if (!baiduEcho(row, file) || (row !== data && failedReceipt(row)) || !publicAllowed(row)) throw new Error(stale)
  if (row['dlink'] === undefined || row['dlink'] === '') return ''
  const url = baiduSecureNode(value(row, 'dlink'))
  if (!url) throw new Error('百度未提供可信的视频地址')
  return url
}

function wrongBaiduReceipt(row: Result, paths: string[], ids: string[], pass: string, days: number): boolean {
  if (failedReceipt(row) || (row['schannel'] !== undefined && value(row, 'schannel') !== '4') ||
    (row['pwd'] !== undefined && value(row, 'pwd') !== pass) ||
    (row['period'] !== undefined && value(row, 'period') !== String(days)) ||
    wrongShareItems(paths, row['path_list'])) return true
  for (const key of ['fs_id_list', 'fsid_list', 'fid_list', 'fsids']) {
    if (wrongShareItems(ids, row[key])) return true
  }
  return row['fs_id'] !== undefined && (ids.length !== 1 || value(row, 'fs_id') !== ids[0])
}

export class CookieDrive {
  private readonly pinned?: string
  private readonly binding?: CopyBinding
  private readonly bound?: () => boolean
  private baidu: boolean
  private contents: Set<BaiduContent> = new Set()
  private baiduMediaHeaders: Params = {}
  private pan?: Pan115Content
  private panHeaders: Params = {}
  private device: string = ''
  private mediaUrl: string = ''
  private mediaValid?: () => boolean
  private cookie: string = ''
  private closed: boolean = false
  private clients: Set<rcp.Session> = new Set()
  private waiting: Set<() => void> = new Set()
  private webListing: boolean = false
  private base: string
  private referer: string
  private query: string
  name: string
  used: number = 0
  total: number = 0

  constructor(platform: string, cookie?: string, binding?: CopyBinding) {
    this.pinned = cookie
    this.binding = binding
    if (platform !== 'baidu' && platform !== 'pan115') throw new Error('不支持的网盘')
    if (binding !== undefined) this.bound = AccountStore.watchCopy(binding, platform, cookie)
    this.baidu = platform === 'baidu'
    this.name = this.baidu ? '百度网盘' : '115 网盘'
    this.base = this.baidu ? 'https://pan.baidu.com/api/' : 'https://webapi.115.com/'
    this.referer = this.baidu ? 'https://pan.baidu.com/disk/main' : 'https://115.com/'
    this.query = this.baidu ? 'channel=chunlei&clienttype=0&app_id=250528&web=1&' : ''
  }

  close(): void {
    this.closed = true
    this.mediaUrl = ''
    this.mediaValid = undefined
    this.contents.forEach((reader: BaiduContent) => reader.cancel())
    this.contents.clear()
    this.baiduMediaHeaders = {}
    this.pan?.cancel()
    this.panHeaders = {}
    this.cookie = ''
    this.waiting.forEach((resume: () => void) => resume())
    this.clients.forEach((client: rcp.Session) => { try { client.cancel() } catch {} })
    this.clients.clear()
  }

  private active(): boolean {
    return !this.closed && (!this.bound || this.bound())
  }

  private async current(): Promise<string> {
    const session = await accountCookie(this.base, this.pinned, this.binding)
    if (!this.active() || !session || (this.cookie && session !== this.cookie)) throw new Error('登录状态已改变，请重新进入网盘')
    this.cookie = session
    return session
  }

  private mediaParams(cookie: string): Params {
    const token = /(?:^|;\s*)BDUSS=([^;\s]+)/.exec(cookie)?.[1] ?? ''
    if (!token) throw new Error('请重新登录网盘')
    if (!this.device) this.device = util.generateRandomUUID(true).replace(/-/g, '').toUpperCase() + '|0'
    // Required by the provider's application API, never a file integrity check.
    const digest = hash.createHash('md5')
    digest.update(new util.TextEncoder().encodeInto(token).buffer as ArrayBuffer)
    return { 'app_id': '250528', 'clienttype': '1', 'version': '13.15.4', 'channel': '', 'bdstoken': digest.digest().toLowerCase(),
      'devuid': this.device, 'cuid': this.device, 'freeisp': '0', 'queryfree': '2', 'apn_id': '0_0' }
  }

  private async send(endpoint: string, params: Params, body?: Params, budget?: ReadBudget): Promise<Result> {
    const read = !body && (this.baidu ? endpoint === 'list' ||
      endpoint === 'filemetas' && params['dlink'] === '1' && /^\["[1-9]\d{0,31}"\]$/.test(params['fsids']) ||
      endpoint === 'locatedownload' && params['method'] === 'locatedownload' : endpoint === 'files') ? budget : undefined
    const session = await this.current()
    if (!this.active() || read && !read.current()) throw new Error('登录状态已改变，请重新进入网盘')
    const headers: Params = { 'Cookie': session, 'Referer': this.referer, 'Accept': 'application/json' }
    if (!this.baidu) headers['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
    if (body) headers['Content-Type'] = 'application/x-www-form-urlencoded'
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.clients.add(client)
    try {
      const locate = this.baidu && endpoint === 'locatedownload'
      const video = this.baidu && endpoint === 'mediainfo'
      const profile = this.baidu && endpoint === 'uinfo'
      const navigation = !this.baidu && endpoint === 'nav'
      const createShare = this.baidu && endpoint === 'pset'
      const transfer = this.baidu && endpoint === 'transfer'
      const media = locate || profile || createShare || transfer ||
      this.baidu && endpoint === 'list' && params['start'] !== undefined ||
        this.baidu && (endpoint === 'filemetas' || endpoint === 'filemanager' && params['opera'] === 'copy')
      if (video) {
        headers['User-Agent'] = params['type'] === 'VideoURL' ? baiduVideoWeb : baiduVideoApp
        headers['Accept'] = 'application/json, text/plain, */*'
      } else if (media) headers['User-Agent'] = netdiskAgent
      else if (this.baidu && endpoint === 'list') headers['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/132.0.0.0 Safari/537.36'
      if (transfer) {
        headers['Origin'] = 'https://pan.baidu.com'
        headers['Referer'] = 'https://pan.baidu.com/s/'
        const pairs = baiduHeaders(session)['Cookie'].split('; ').filter((part: string) => !part.startsWith('BDCLND='))
        if (params['sekey']) pairs.push('BDCLND=' + encodeURIComponent(params['sekey']))
        headers['Cookie'] = pairs.join('; ')
      }
      const path = locate ? 'https://d.pcs.baidu.com/rest/2.0/pcs/file' : profile ?
        'https://pan.baidu.com/rest/2.0/xpan/nas' : navigation ? 'https://my.115.com/' :
        createShare ? 'https://pan.baidu.com/share/pset' : transfer ? 'https://pan.baidu.com/share/transfer' : this.base + endpoint
      const url = path + '?' + (video ? '' : media ? form(this.mediaParams(session)) + '&' : this.query) + form(params)
      const payload = body ? form(body) : undefined
      const send = (): Promise<rcp.Response> =>
        client.fetch(new rcp.Request(url, body ? 'POST' : 'GET', headers, payload))
      let response: rcp.Response | undefined
      let failure: Error | undefined
      try { response = await send() }
      catch (error) {
        if (!read || !(error as BusinessError)?.code) throw error as Error
        failure = error as Error
      }
      if (read && (!response || [408, 425, 500, 502, 503, 504].includes(response.statusCode))) {
        response = await recoverRead({ budget: read, waiting: this.waiting, send,
          active: (): boolean => this.active() && this.clients.has(client) && this.cookie === session,
          confirm: async (): Promise<boolean> => session === await this.current()
        }, response, failure)
      }
      if (!response) throw new Error('网盘未返回有效信息')
      if (!this.active() || read && !read.current()) throw new Error('登录状态已改变，请重新进入网盘')
      if (response.statusCode === 401) throw new Error('登录已过期，请重新登录')
      if (response.statusCode === 429 && this.baidu) throw new Error('请求过于频繁，请稍后重试')
      if (this.closed || (response.statusCode !== 200 && !(video && response.statusCode === 400))) {
        throw new Error('请求未完成，请回到官网核对')
      }
      const raw = response.toString() ?? ''
      if (raw.length > (video ? 512 * 1024 : 8 * 1024 * 1024)) throw new Error('目录响应过大')
      const data = JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Result
      const code = value(data, 'errno') || value(data, 'error_code') || value(data, 'errNo') || value(data, 'code')
      if (this.baidu ? code === '-6' : ['99', '401', '990001'].includes(code)) throw new Error('登录已过期，请重新登录')
      if (video) {
        // Upstream baidu_playback_test also reports an empty DLNA reply with
        // errno 31023. It allows a VideoURL lookup, never a media request.
        const emptyPrimary = params['type'] === 'M3U8_FLV_264_480' && code === '31023' &&
          data['info'] === undefined && data['list'] === undefined && data['dlink'] === undefined
        const accepted = response.statusCode === 200 ? code === '0' || code === '133' || emptyPrimary : code === '31023'
        if (!accepted || failedReceipt(data, code) || !publicAllowed(data)) {
          throw new Error('百度未允许读取该视频，请刷新目录后重试')
        }
        return data
      }
      if (this.baidu ? code !== '0' && !(locate && !code) : data['state'] === undefined || failedReceipt(data)) {
        throw new Error('网盘拒绝操作，请在原网页核对授权和文件状态')
      }
      if (this.baidu && body && Array.isArray(data['info'])) {
        const info = data['info'] as Result[]
        if (info.some((row: Result) => value(row, 'errno') !== '0')) throw new Error('部分操作失败，请刷新后核对')
      }
      return data
    } finally { this.clients.delete(client); client.close() }
  }

  async identify(): Promise<string> {
    // These authenticated profile routes identify the user, unlike the
    // quota, a shared file owner or a numeric field in a browser cookie.
    let user = ''
    if (this.baidu) {
      const info = await this.send('uinfo', { 'method': 'uinfo' })
      if (!failedReceipt(info)) user = value(info, 'uk')
    } else {
      const info = await this.send('nav', { 'ct': 'ajax', 'ac': 'nav' })
      if (info['data']) user = value(info['data'] as Result, 'user_id')
    }
    return /^[1-9]\d{0,31}$/.test(user) ? user : ''
  }

  async connect(): Promise<void> {
    if (this.baidu) {
      const info = await this.send('quota', { 'checkrecycle': '1' })
      this.used = Number(info['used']) || 0
      this.total = Number(info['total']) || 0
    } else {
      const info = await this.send('files/index_info', {})
      const data = info['data'] as Result
      const space = data?.['space_info'] as Result
      this.used = Number((space?.['all_use'] as Result)?.['size']) || 0
      this.total = Number((space?.['all_total'] as Result)?.['size']) || 0
    }
  }

  async list(parent: string, firstPageOnly: boolean = false, reader?: () => boolean): Promise<DriveFile[]> {
    if (!this.baidu && !/^(0|[1-9]\d{0,31})$/.test(parent)) throw new Error('115 目录标识无效')
    // Only Personal's explicitly bound reader opts in. A login probe or
    // an internal upload verification remains a single request.
    const budget: ReadBudget | undefined = reader && !firstPageOnly ?
      { attempts: 0, waited: 0, current: reader } : undefined
    if (!this.baidu) return this.readPages(parent, false, false, (): boolean => this.active(), budget)
    const active = this.bound ?? AccountStore.watching('baidu')
    const current = (): boolean => !this.closed && active()
    const web = this.webListing
    try {
      return await this.readPages(parent, web, firstPageOnly, current, budget)
    } catch (error) {
      if (!current()) throw new Error('登录状态已改变，请重新进入网盘')
      const reason = (error as Error).message
      if (web || reason !== '登录已过期，请重新登录') throw new Error(reason)
      // The application and web lists use different cursors. Restart from
      // page one under the pinned cookie, never append to a partial list.
      const rows = await this.readPages(parent, true, firstPageOnly, current, budget)
      this.webListing = true
      return rows
    }
  }

  private async readPages(parent: string, web: boolean, firstPageOnly: boolean,
    current: () => boolean, budget?: ReadBudget): Promise<DriveFile[]> {
    const out: DriveFile[] = []
    const seen = new Set<string>()
    const limit = this.baidu ? 100 : 500
    const dir = this.baidu && parent === '0' ? '/' : parent
    for (let page = 1; page <= 100; page++) {
      if (!current()) throw new Error('登录状态已改变，请重新进入网盘')
      const data = this.baidu ? await this.send('list', web ?
        { 'dir': dir, 'order': 'time', 'desc': '1', 'page': String(page), 'num': '100' } :
        { 'dir': dir, 'order': 'time', 'desc': '1', 'start': String((page - 1) * limit), 'limit': String(limit), 'preset': '0' },
        undefined, budget) :
        await this.send('files', { 'cid': dir, 'offset': String(out.length), 'limit': '500', 'asc': '1',
          'o': 'file_name', 'aid': '1', 'show_dir': '1', 'count_folders': '1', 'cur': '1', 'custom_order': '1' },
          undefined, budget)
      if (!current()) throw new Error('登录状态已改变，请重新进入网盘')
      if (!this.baidu && data['cid'] !== undefined && value(data, 'cid') !== dir) throw new Error('网盘返回了其他目录')
      const rows = data[this.baidu ? 'list' : 'data'] as Result[]
      if (!Array.isArray(rows)) throw new Error('目录格式异常')
      for (const row of rows) {
        const file = value(row, 'fid') || value(row, 'file_id')
        const folder = this.baidu ? baiduKind(row) === '1' : !file
        const id = this.baidu ? value(row, 'path') : file || value(row, 'cid') || value(row, 'category_id')
        const name = this.baidu ? value(row, 'server_filename') :
          value(row, 'n') || value(row, 'file_name') || value(row, 'category_name')
        if (!id || seen.has(id) || !name || /[\\/\x00-\x1f]/.test(name) || name === '.' || name === '..' ||
          (this.baidu ? id !== (dir === '/' ? '/' : dir + '/') + name : !/^\d+$/.test(id))) {
          throw new Error('目录不完整或已变化，请刷新')
        }
        seen.add(id)
        const bytes = this.baidu ? exactLength(row['size']) : exactLength(row['s'] ?? row['file_size'] ?? row['size'])
        const entry: DriveFile = { id, name, folder, bytes: bytes ?? 0,
          download: '', modified: fileTime(this.baidu ? value(row, 'server_mtime') : value(row, 'te') || value(row, 't')) }
        // A Baidu path can be reused after deletion. Folder uploads also pin
        // the provider's stable identifier before continuing a previous batch.
        if (this.baidu && /^[1-9]\d{0,31}$/.test(value(row, 'fs_id')) && ['0', '1'].includes(baiduKind(row))) {
          entry.grant = value(row, 'fs_id')
        }
        if (!publicAllowed(data) || !publicAllowed(row)) entry.downloadBlocked = true
        if (!folder && bytes === undefined) entry.exactBytes = false
        if (!folder) {
          if (!this.baidu) {
            entry.grant = value(row, 'pc') || value(row, 'pick_code')
            if (!/^[a-zA-Z0-9]{1,256}$/.test(entry.grant) ||
              (row['file_id'] !== undefined && value(row, 'file_id') !== id) ||
              (row['pick_code'] !== undefined && value(row, 'pick_code') !== entry.grant) ||
              ['s', 'file_size', 'size'].some((key: string) => row[key] !== undefined &&
                (bytes === undefined || exactLength(row[key]) !== bytes))) entry.downloadBlocked = true
          }
          entry.thumbnail = this.baidu ? baiduThumbnail(row) :
            thumbnailUrl('pan115', [value(row, 'u'), value(row, 'thumb'), value(row, 'thumbnail')])
        }
        out.push(entry)
      }
      if (firstPageOnly) return out
      const count = Number(data['count'])
      if (this.baidu || !Number.isFinite(count) || count < 0) {
        if (rows.length < limit) return out
      } else if (out.length >= count) return out
      if (!rows.length || out.length >= 10000) break
    }
    throw new Error('目录过大或分页中断，请回到官网核对')
  }

  downloadHeaders(url: string): Params {
    if (!this.active() || !url || url !== this.mediaUrl || !this.mediaValid?.()) return {}
    if (!this.baidu) return this.panHeaders
    return baiduOriginal(url) ? this.baiduMediaHeaders : {}
  }

  private async locateOriginal(file: BaiduTarget, budget?: ReadBudget): Promise<string> {
    const located = await this.send('locatedownload', { 'method': 'locatedownload', 'ver': '2.0', 'check_blue': '1',
      'esl': '1', 'dtype': '0', 'ehps': '1', 'path': file.path }, undefined, budget)
    if (!publicAllowed(located) || failedReceipt(located) || !baiduEcho(located, file)) {
      throw new Error('百度未提供匹配的原文件，请刷新目录')
    }
    const list = located['urls'] as Result[]
    let secure = ''
    if (Array.isArray(list)) {
      for (const endpoint of list) {
        if (!endpoint || !publicAllowed(endpoint) || failedReceipt(endpoint) || !baiduEcho(endpoint, file) ||
          (endpoint['encrypt'] !== undefined && value(endpoint, 'encrypt') !== '0')) continue
        const url = value(endpoint, 'url')
        if (baiduOriginal(url)) return url
        if (!secure) secure = baiduSecureNode(url)
      }
    }
    return secure
  }

  private async videoSource(file: BaiduTarget, content: BaiduContent,
    check: () => Promise<void>): Promise<DriveSource | undefined> {
    // Both playback and download request a fresh ticket. A playlist cannot
    // replace the original file, so try the single-file profile in that case.
    for (const web of [false, true]) {
      await check()
      const params: Params = web ? {
        'type': 'VideoURL', 'path': file.path, 'fs_id': file.fsid, 'devuid': '0%1', 'clienttype': '1',
        'channel': 'android_15_25010PN30C_bd-netdisk_1523a', 'nom3u8': '1', 'dlink': '1', 'media': '1', 'origin': 'dlna'
      } : {
        'type': 'M3U8_FLV_264_480', 'path': file.path, 'origin': 'dlna', 'check_blue': '1', 'app_id': '250528',
        'devuid': util.generateRandomUUID(true).replace(/-/g, '').toUpperCase() + '|' +
          util.generateRandomUUID(true).replace(/-/g, '').slice(0, 9).toUpperCase(),
        'clienttype': '80', 'channel': 'android_12_V2238A_bd-netdisk_1024266g', 'version': '12.11.9'
      }
      if (!web && WifiAccess.unmetered()) params['network_type'] = 'wifi'
      const data = await this.send('mediainfo', params)
      await check()
      const url = baiduVideoNode(data, file)
      if (!url) {
        if (!web && value(data, 'errno') === '31023') continue
        if (failedReceipt(data)) throw new Error('百度未提供可用的视频地址')
        continue
      }
      const result = await content.video(url, file.bytes, web, check)
      if (result) return result
    }
    return undefined
  }

  async direct(item: DriveFile, shareOwner: string = '', _forPlayback: boolean = false,
    current: () => boolean = () => true): Promise<DriveSource> {
    if (this.closed || item.folder || item.downloadBlocked) throw new Error('请重新选择文件')
    const valid = this.bound ?? AccountStore.watching(this.baidu ? 'baidu' : 'pan115')
    const check = async (): Promise<void> => {
      await this.current()
      if (!valid() || !current()) throw new Error('登录状态已改变，请重新进入网盘')
    }
    if (!this.baidu) {
      const pan = new Pan115Content()
      this.pan = pan
      try {
        const cookie = await this.current()
        if (!valid()) throw new Error('登录状态已改变，请重新进入网盘')
        const ticket = await pan.direct(item, cookie)
        await check()
        this.mediaUrl = ticket.url
        this.mediaValid = valid
        this.panHeaders = ticket.headers
        return ticket
      } finally { this.pan = undefined }
    }
    const id = item.grant ?? ''
    const selected = item.id
    const name = item.name
    const modified = item.modified
    const listed = item.exactBytes === false ? undefined : exactLength(item.bytes)
    if (!/^[1-9]\d{0,31}$/.test(id) || !selected.startsWith('/') || selected.length > 8192 ||
      !name || name.includes('/') || !selected.endsWith('/' + name) || selected.includes('//') ||
      /[\x00-\x1f\x7f\\]|\/\.{1,2}(?:\/|$)/.test(selected) ||
      (item.exactBytes !== false && listed === undefined)) throw new Error('请刷新百度目录后重试')
    if (shareOwner) {
      if (!this.pinned || !/^[1-9]\d{0,31}$/.test(shareOwner) || await this.identify() !== shareOwner) {
        throw new Error('该分享未提供直链，请在百度网盘查看下载权限')
      }
      await check()
    }
    const budget: ReadBudget | undefined = shareOwner ? undefined :
      { attempts: 0, waited: 0, current: (): boolean => valid() && current() }
    const meta = await this.send('filemetas', { 'dlink': '1', 'fsids': JSON.stringify([id]) }, undefined, budget)
    const rows = (meta['info'] ?? meta['list']) as Result[]
    if (failedReceipt(meta) || !Array.isArray(rows) || rows.length !== 1 || !rows[0] || failedReceipt(rows[0])) {
      throw new Error('百度未返回文件信息，请刷新目录')
    }
    const row = rows[0]
    const path = value(row, 'path')
    if (!publicAllowed(meta) || !publicAllowed(row)) throw new Error('该文件不允许下载')
    if (shareOwner && (path !== selected || baiduKind(row) !== '0' || exactLength(row['size']) !== listed ||
      (row['uk'] !== undefined && value(row, 'uk') !== shareOwner))) throw new Error('文件信息已变化，请刷新目录')
    // A missing list length can be filled only by a confirmed regular file
    // at this exact path and fs_id. An explicit zero is already authoritative.
    const bytes = row['size'] === undefined ? listed : exactLength(row['size'])
    if (value(row, 'fs_id') !== id || bytes === undefined || (listed !== undefined && listed !== bytes) ||
      ((listed === undefined || row['path'] !== undefined) && path !== selected) ||
      ((listed === undefined || row['isdir'] !== undefined) && baiduKind(row) !== '0') ||
      (row['server_filename'] !== undefined && value(row, 'server_filename') !== name) ||
      (modified && row['server_mtime'] !== undefined && fileTime(value(row, 'server_mtime')) !== modified)) {
      throw new Error('文件信息已变化，请刷新目录')
    }
    const file: BaiduTarget = { path: selected, fsid: id, bytes, name, folder: false, modified }
    const link = value(row, 'dlink')
    const secure = baiduSecureNode(link)
    if (link && (!secure || (shareOwner && link !== secure))) throw new Error('百度未提供可用的直链')
    await check()
    const content = new BaiduContent()
    this.contents.add(content)
    try {
      let result: DriveSource | undefined
      if (!shareOwner && path === selected && baiduKind(row) === '0' && bytes > 0 &&
        /\.(mp4|mkv|avi|mov|flv|ts|m4v|webm|wmv|3gp)$/i.test(name)) {
        result = await this.videoSource(file, content, check)
      }
      if (!result) {
        let url = secure
        if ((!link || link !== secure) && path === selected) {
          await check()
          url = await this.locateOriginal(file, budget)
        }
        if (!url) throw new Error('百度未提供可用的直链')
        const headers = baiduHeaders(this.cookie)
        const direct = await content.resolve(url, bytes, headers, name, check, true, !shareOwner)
        result = { url: direct, headers, bytes }
      }
      await check()
      this.mediaUrl = result.url
      this.mediaValid = valid
      this.baiduMediaHeaders = result.headers
      return result
    } finally { this.contents.delete(content) }
  }

  // The upstream share/pset and filemanager APIs write by path. Resolve those
  // exact paths on the original account immediately before the single write.
  async transferMd5(file: DriveFile): Promise<string> {
    const targets = await this.verifiedBaiduTargets([file], true)
    return targets[0].md5 ?? ''
  }

  private async verifiedBaiduTargets(files: DriveFile[], digest: boolean = false): Promise<BaiduTarget[]> {
    const stale = '百度文件信息已变化或不完整，请刷新目录后重试'
    if (!this.baidu || !files.length || files.length > 100) throw new Error(stale)
    const targets: BaiduTarget[] = []
    const paths = new Set<string>()
    const ids = new Set<string>()
    for (const file of files) {
      const path = file.id
      const fsid = file.grant ?? ''
      if (typeof fsid !== 'string' || !/^[1-9]\d{0,31}$/.test(fsid) || !path.startsWith('/') ||
        !file.name || /[\/\\\x00-\x1f]/.test(file.name) ||
        !path.endsWith('/' + file.name) || path.includes('//') || /[\\\x00-\x1f]|\/\.{1,2}(?:\/|$)/.test(path) ||
        file.space || file.readOnly || typeof file.folder !== 'boolean' || file.exactBytes === false ||
        !Number.isSafeInteger(file.bytes) || file.bytes < 0 || paths.has(path) || ids.has(fsid)) throw new Error(stale)
      paths.add(path)
      ids.add(fsid)
      targets.push({ path, fsid, name: file.name, folder: file.folder, bytes: file.bytes, modified: file.modified })
    }
    // Bound the URL, including percent-encoded filenames. Every batch must
    // match in full before any item is shared, moved, renamed or removed.
    let offset = 0
    while (offset < targets.length) {
      const batch = new Map<string, BaiduTarget>()
      const names: string[] = []
      let length = 6
      while (offset < targets.length) {
        const item = targets[offset]
        length += encodeURIComponent(JSON.stringify(item.path)).length + 3
        if (length > 6000) break
        batch.set(item.path, item)
        names.push(item.path)
        offset++
      }
      if (!names.length) throw new Error('文件路径过长，请到百度网盘官网操作')
      const params: Params = { 'target': JSON.stringify(names), 'web': '5' }
      if (digest) {
        params['dlink'] = '1'
        params['origin'] = 'dlna'
      }
      const meta = await this.send('filemetas', params)
      const rows = (meta['info'] ?? meta['list']) as Result[]
      if (failedReceipt(meta) || !Array.isArray(rows) || rows.length !== batch.size) throw new Error(stale)
      for (const row of rows) {
        if (!row) throw new Error(stale)
        const item = batch.get(value(row, 'path'))
        if (!item || failedReceipt(row) || value(row, 'fs_id') !== item.fsid ||
          baiduKind(row) !== (item.folder ? '1' : '0') ||
          (row['server_filename'] !== undefined && value(row, 'server_filename') !== item.name) ||
          ((!item.folder || row['size'] !== undefined || item.bytes !== 0) && value(row, 'size') !== String(item.bytes)) ||
          (item.modified && row['server_mtime'] !== undefined && fileTime(value(row, 'server_mtime')) !== item.modified)) {
          throw new Error(stale)
        }
        // The ordinary Baidu md5 and its ETag are not whole-content digests.
        if (digest && typeof row['content_md5'] === 'string') item.md5 = contentMd5(row['content_md5'] as string)
        batch.delete(item.path)
      }
    }
    return targets
  }

  // Baidu writes by path. A directory may have been moved away and another
  // directory created under that same path while the picker was open.
  async verifyDestination(parent: string, id: string): Promise<void> {
    if (!this.active()) throw new Error('登录状态已改变，请重新进入网盘')
    if (!this.baidu || parent === '0' || parent === '/') return
    await this.verifiedBaiduTargets([{ id: parent, name: parent.slice(parent.lastIndexOf('/') + 1),
      grant: id, bytes: 0, folder: true, download: '' }])
  }

  private async manage(op: string, files: DriveFile[], dest?: string, name?: string, destinationId: string = ''): Promise<Result> {
    const checked = await this.verifiedBaiduTargets(files)
    if (dest) await this.verifyDestination(dest, destinationId)
    const targets = checked.map((file: BaiduTarget): FileOp => ({ path: file.path, newname: name ?? file.name, dest }))
    const list = op === 'delete' ? JSON.stringify(checked.map((file: BaiduTarget) => file.path)) : JSON.stringify(targets)
    const args: Params = { 'opera': op, 'async': '0', 'onnest': 'fail' }
    if (op === 'delete') args['newVerify'] = '1'
    const reply = await this.send('filemanager', args, { 'filelist': list })
    await this.current()
    return reply
  }

  private baiduSources(request: RestoreRequest): BaiduTarget[] {
    const invalid = '分享文件已变化，请重新打开百度分享'
    const rows = request.items
    const details = request.details
    const parent = request.parent || '/'
    if (!this.baidu || request.platform !== 'baidu' || !details || !rows.length || rows.length > 100 ||
      details.length !== rows.length || !/^[1-9]\d{0,31}$/.test(request.owner ?? '') ||
      !/^[1-9]\d{0,31}$/.test(request.shareId) || (request.code && !request.token) ||
      request.token.length > 4096 || /[\x00-\x1f\x7f]/.test(request.token)) throw new Error(invalid)
    const ids = new Set<string>()
    const names = new Set<string>()
    return rows.map((file: DriveFile, i: number): BaiduTarget => {
      const detail = details[i]
      const fsid = detail.fsId ?? ''
      const path = detail.path ?? ''
      const key = file.name.normalize('NFC').toLowerCase()
      if (file.space || file.readOnly || file.spaceId || !key.trim() || key === '.' || key === '..' ||
        /[\/\\\x00-\x1f\x7f]/.test(key) || !Number.isSafeInteger(file.bytes) || file.bytes < 0 ||
        detail.id !== file.id || !/^[1-9]\d{0,31}$/.test(fsid) || ids.has(fsid) || names.has(key) ||
        (file.folder ? !path || path !== file.id || file.grant !== fsid : file.id !== fsid) ||
        (path && (!path.startsWith('/') || !path.endsWith('/' + file.name) ||
          /[\\\x00-\x1f\x7f]|\/(?:\.{1,2})?(?:\/|$)/.test(path) ||
          (parent !== '/' && path !== parent + '/' + file.name)))) throw new Error(invalid)
      ids.add(fsid)
      names.add(key)
      return { fsid, path, name: file.name, folder: file.folder, bytes: file.bytes, modified: file.modified }
    })
  }

  private transferResult(reply: Result, source: BaiduTarget, destination: string): string {
    const unknown = '百度未确认转存结果，请先核对目标目录'
    const extra = reply['extra'] as Result
    const entries = extra?.['list'] as Result[]
    if (failedReceipt(reply) || !extra || failedReceipt(extra) || !Array.isArray(entries) ||
      entries.length !== 1 || !entries[0]) throw new Error(unknown)
    const row = entries[0]
    const target = value(row, 'to_fs_id')
    const expected = (destination === '/' ? '' : destination) + '/' + source.name
    if (failedReceipt(row) || !/^[1-9]\d{0,31}$/.test(target) ||
      (row['to'] !== undefined && value(row, 'to') !== expected) ||
      (row['from'] !== undefined && source.path && value(row, 'from') !== source.path) ||
      (row['from_fs_id'] !== undefined && value(row, 'from_fs_id') !== source.fsid) ||
      (row['isdir'] !== undefined && baiduKind(row) !== (source.folder ? '1' : '0')) ||
      (!source.folder && row['size'] !== undefined && value(row, 'size') !== String(source.bytes))) throw new Error(unknown)
    return target
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    const sources = this.baiduSources(request)
    const folder = destination === '0' ? '/' : destination
    const folderId = request.destinationId ?? ''
    if (folder !== '/' && (!folder.startsWith('/') || /[\\\x00-\x1f\x7f]|\/(?:\.{1,2})?(?:\/|$)/.test(folder) ||
      !/^[1-9]\d{0,31}$/.test(folderId))) throw new Error('请刷新并重新选择百度目标目录')
    const owner = request.owner ?? ''
    const params: Params = { 'shareid': request.shareId, 'from': owner, 'ondup': 'newcopy' }
    if (request.token) params['sekey'] = request.token
    const user = await this.identify()
    if (!user) throw new Error('未能核对百度账号，请重新登录')
    if (user === owner) {
      // Baidu refuses to transfer one's own share. Revalidate each absolute
      // path against its original fs_id before asking for a personal copy.
      const files = sources.map((src: BaiduTarget): DriveFile => {
        if (!src.path || (src.folder && (folder === src.path || folder.startsWith(src.path + '/')))) {
          throw new Error('请核对原文件位置和目标目录')
        }
        return { id: src.path, grant: src.fsid, folder: src.folder, name: src.name, bytes: src.bytes,
          modified: src.modified, download: '' }
      })
      const reply = await this.manage('copy', files, folder, undefined, folderId)
      if (failedReceipt(reply) || (reply['info'] !== undefined &&
        (!Array.isArray(reply['info']) || (reply['info'] as Result[]).length !== files.length ||
          (reply['info'] as Result[]).some((item: Result) => failedReceipt(item))))) {
        throw new Error('百度未确认复制结果，请先核对目标目录')
      }
      // filemanager may return only errno; the caller verifies the new names.
      return []
    }
    const targets: string[] = []
    for (const source of sources) {
      await this.verifyDestination(folder, folderId)
      const reply = await this.send('transfer', params, {
        'fsidlist': JSON.stringify([source.fsid]), 'path': folder, 'force': '1'
      })
      await this.current()
      const id = this.transferResult(reply, source, folder)
      if (targets.includes(id)) throw new Error('百度转存结果重复，请先核对目标目录')
      targets.push(id)
    }
    return targets
  }

  async createUploadFolder(parent: string, name: string): Promise<string> {
    if (this.baidu || !/^(0|[1-9]\d{0,31})$/.test(parent) || !name || /[\/\\\x00-\x1f]/.test(name)) {
      throw new Error('replaced')
    }
    const result = await this.send('files/add', {}, { 'pid': parent, 'cname': name })
    const data: Result = (result['data'] as Result) ?? {}
    const id = value(result, 'cid') || value(data, 'cid')
    if (!/^[1-9]\d{0,31}$/.test(id) || id === parent || result['data'] === false || failedReceipt(data) ||
      [result, data].some((row: Result) => (row['cid'] !== undefined && value(row, 'cid') !== id) ||
        (row['pid'] !== undefined && value(row, 'pid') !== parent) ||
        (row['cname'] !== undefined && row['cname'] !== name))) throw new Error('receipt')
    return id
  }

  async writeName(parent: string, name: string, file?: DriveFile, destinationId: string = '',
    created?: (id: string) => void): Promise<void> {
    if (!this.baidu) {
      if (file) {
        this.ids([file])
        const fields: Params = {}
        fields['files_new_name[' + file.id + ']'] = name
        await this.send('files/batch_rename', {}, fields)
      } else {
        try {
          const id = await this.createUploadFolder(parent, name)
          created?.(id)
        }
        catch (error) {
          const reason = (error as Error).message
          if (reason === 'receipt' || reason === 'replaced') throw new Error('115 未确认新建文件夹，请刷新目录核对')
          throw new Error(reason)
        }
      }
    } else if (file) await this.manage('rename', [file], undefined, name)
    else {
      await this.verifyDestination(parent, destinationId)
      const path = (parent === '0' || parent === '/' ? '' : parent) + '/' + name
      const result = await this.send('create', { 'a': 'commit', 'norename': '' },
        { 'path': path, 'isdir': '1', 'size': '0', 'block_list': '[]' })
      if (value(result, 'path') !== path || result['isdir'] !== undefined && baiduKind(result) !== '1') {
        throw new Error('创建结果未知，请刷新核对')
      }
      const id = value(result, 'fs_id')
      if (id && !/^[1-9]\d{0,31}$/.test(id)) throw new Error('创建结果未知，请刷新核对')
      if (id) created?.(id)
    }
  }

  private ids(items: DriveFile[]): string {
    const ids = items.map((f: DriveFile) => f.id)
    if (this.baidu || !ids.length || ids.length > 100 || new Set(ids).size !== ids.length ||
      ids.some((id: string) => !/^[1-9]\d{0,31}$/.test(id))) throw new Error('请选择 1 至 100 个不同的 115 文件或目录')
    return ids.join(',')
  }

  async receive(items: DriveFile[], share: string, code: string, destination: string = '0'): Promise<void> {
    if (!/^[a-z0-9]{1,128}$/i.test(share) || !/^[a-z0-9]{0,12}$/i.test(code) ||
      !/^(0|[1-9]\d{0,31})$/.test(destination) || items.some((item: DriveFile) => !!item.restoreBlocked)) {
      throw new Error('115 分享或转存目录无效')
    }
    const result = await this.send('share/receive', {}, { 'share_code': share, 'receive_code': code,
      'file_id': this.ids(items), 'cid': destination })
    const receipt = result['data']
    if (receipt === false || (receipt && typeof receipt === 'object' && !Array.isArray(receipt) &&
      failedReceipt(receipt as Result))) throw new Error('115 未确认转存，请刷新目标目录核对')
  }

  async share(items: DriveFile[], pass: string, days: number, options?: ShareOptions): Promise<string> {
    checkShare(this.baidu ? 'baidu' : 'pan115', items, pass, days, options)
    if (this.baidu) {
      // Generate at the creation boundary, once for each link in a split batch.
      if (options?.access === 'random') pass = generatedShareCode(cryptoFramework.createRandom().generateRandomSync(4).data)
      const checked = await this.verifiedBaiduTargets(items)
      const paths = checked.map((item: BaiduTarget) => item.path)
      const ids = checked.map((item: BaiduTarget) => item.fsid)
      const result = await this.send('pset', {}, { 'path_list': JSON.stringify(paths), 'schannel': '4',
        'channel_list': '[]', 'period': String(days), 'pwd': pass })
      await this.current()
      return shareReceipt('baidu', pass, days, {
        url: value(result, 'shorturl') || value(result, 'link'), password: result['pwd'], period: result['period'],
        invalid: wrongBaiduReceipt(result, paths, ids, pass, days) ||
          (result['data'] !== undefined && (!result['data'] || wrongBaiduReceipt(result['data'] as Result, paths, ids, pass, days)))
      })
    }
    const reply = await this.send('share/send', {}, { 'file_ids': this.ids(items), 'ignore_warn': '1',
      'is_asc': '1', 'order': 'file_name' })
    const created = (reply['data'] as Result) ?? {}
    if (failedReceipt(reply) || failedReceipt(created)) throw new Error('分享未确认，请在 115 官网核对分享记录')
    const code = value(created, 'share_code')
    if (!/^[a-z0-9]+$/i.test(code)) throw new Error('未返回分享标识，请在官网核对分享记录')
    try {
      const period = String(shareDuration('pan115', days))
      const update: Params = { 'share_code': code, 'share_duration': period }
      if (pass) update['receive_code'] = pass
      const result = await this.send('share/updateshare', {}, update)
      await this.current()
      const data = (result['data'] as Result) ?? result
      const password = pass || value(created, 'receive_code') || value(data, 'receive_code') || value(result, 'receive_code')
      return shareReceipt('pan115', password, days, { id: code, password: data['receive_code'], period: data['share_duration'],
        invalid: failedReceipt(result) || failedReceipt(data) || result['data'] === false ||
          (data['share_code'] !== undefined && value(data, 'share_code') !== code) ||
          (result['share_code'] !== undefined && value(result, 'share_code') !== code) ||
          (result['receive_code'] !== undefined && value(result, 'receive_code') !== password) ||
          (result['share_duration'] !== undefined && value(result, 'share_duration') !== period) })
    } catch {
      throw new Error('分享已创建，但有效期和提取码未确认。请到 115 官网检查或取消分享。')
    }
  }

  private indexed(items: DriveFile[]): Params {
    this.ids(items)
    const fields: Params = {}
    items.forEach((file: DriveFile, i: number) => { fields['fid[' + i + ']'] = file.id })
    return fields
  }

  async move(items: DriveFile[], folder: string, destinationId: string = ''): Promise<void> {
    if (this.baidu) await this.manage('move', items, folder === '0' ? '/' : folder, undefined, destinationId)
    else {
      const fields = this.indexed(items)
      if (items.some((item: DriveFile) => item.folder && item.id === folder)) throw new Error('不能移动到文件夹自身')
      // A stale 115 destination can orphan files even on a successful move.
      // Re-read the target right before the single write, as the desktop client does.
      await this.list(folder)
      fields['pid'] = folder
      await this.send('files/move', {}, fields)
    }
  }

  async remove(items: DriveFile[]): Promise<void> {
    if (this.baidu) await this.manage('delete', items)
    else await this.send('rb/delete', {}, this.indexed(items))
  }
}
