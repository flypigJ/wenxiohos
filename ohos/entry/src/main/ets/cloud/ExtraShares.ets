// AGPL-3.0-only. Anonymous listing logic adapted from z7786/wenxi a2d9f03
// lib/data/providers/{pan123,tianyi,guangya,pikpak,ctfile,baidu,lanzou,pan115,c139,wopan,feijipan}.dart.
// Public Mobile links browse anonymously. Only a Mobile command uses the
// signed lookup and listing endpoints of the account selected for it.
import { Login, RestoreDetail, RestoreRequest } from './drives/Protocol'
import { baiduThumbnail, lanzouHost, pan123Thumbnail, publicAllowed, publicContent, restoreAllowed, thumbnailUrl } from './ContentLinks'
import { CookieDrive } from './CookieDrive'
import { Pan123Listing } from './Pan123Listing'
import { panFileMatches } from './drives/Pan123'
import { duckFileMatches } from './drives/Guangya'
import { BaiduShare } from './shares/BaiduShare'
import { WeiyunShare } from './shares/WeiyunShare'
import { WopanShare } from './shares/WopanShare'
import { MobileCommand } from './shares/MobileCommand'
import { ShareContent, ShareTicket } from './shares/ShareContent'
import { baiduHeaders, baiduOriginal } from './BaiduContent'
import { accountCookie, AccountStore, CopyBinding } from './AccountStore'
import { lanzouFile } from './LanzouContent'
import { recordField, planeTime, packShare, unpackShare, woHeader } from './ShareCodec'
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { hash } from '@kit.CoreFileKit'
import { Link, hostOf, classify, publicShareRoute, tianyiShareRoute } from '../core/Links'
import { DriveFile, DriveSource, contentMd5, exactLength, fileTime, pikpakRevision } from './Files'

type Json = Record<string, Object>
type Fields = Record<string, string>
const MAX_PAGES: number = 100
const MAX_FILES: number = 10000
const NOT_AVAILABLE: string = '分享需要验证、已失效或提取码有误，请在官网查看'
const BAD_LIST: string = '网盘未返回完整目录，请刷新或在官网查看'
const LAN_EXPIRED: string = '蓝奏分页已失效，请刷新目录'
const LAN_LIFETIME: number = 15 * 60 * 1000
const skyShareEndpoint = /^https:\/\/cloud\.189\.cn\/api\/open\/share\/(?:getShareInfoByCodeV2|checkAccessCode|listShareDir)\.action\?/

// Keep the form in one browsing session. A child directory gets its own
// form from its landing page. Only file rows are returned to the UI.
interface LanzouPages {
  origin: string
  referer: string
  form: string
  knownPageSize: boolean
  files: DriveFile[]
  seen: Map<string, DriveFile>
  current: () => boolean
  page: number
  expires: number
  busy: boolean
}

// Only an explicit, unambiguous request for a signed-in viewer allows
// the guest request to be repeated with personal credentials.
function skyShareStatus(row: Json): string {
  let login = false
  for (const key of ['errorCode', 'res_code', 'code']) {
    const value = row[key]
    if (value === undefined || value === '' || value === 0 || value === '0' || value === 'success') continue
    if (typeof value !== 'number' && typeof value !== 'string') return 'denied'
    if (!['401', 'UserNotLogin', 'InvalidSessionKey', 'CommonInvalidSessionKey', 'SafeAccessLoginTimeout',
      'InvalidAccessToken', 'AccessTokenHasExpired', 'AccessTokenHasExired'].includes(String(value))) return 'denied'
    login = true
  }
  if (login) return publicAllowed(row) && !row['fileListAO'] && !row['fileId'] ? 'login' : 'denied'
  return row['success'] !== undefined && !isSet(row['success']) ? 'denied' : ''
}

export function canList(id: string): boolean {
  return ['pan123', 'tianyi', 'guangya', 'pikpak', 'ctfile', 'baidu', 'lanzou', 'feijipan', 'c139', 'wopan', 'pan115', 'ilanzou', 'weiyun'].includes(id)
}

function field(raw: Json, keys: string[]): string {
  for (const k of keys) {
    const v = raw[k]
    if (typeof v === 'string' && v.length > 0) return v
    if (typeof v === 'number' || typeof v === 'boolean') return String(v)
  }
  return ''
}

function isSet(value: Object | undefined): boolean {
  return value === true || value === 1 || value === '1' || value === 'true'
}

function unpack(value: Object): Json {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) throw new Error(BAD_LIST)
  return value as Json
}

function array(value: Object): Json[] {
  if (!Array.isArray(value)) throw new Error(BAD_LIST)
  return (value as Object[]).map((entry: Object) => unpack(entry))
}

function parseResponse(text: string): Json {
  // Some providers encode 64-bit file IDs as unquoted JSON numbers.
  const exact = text.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g, (str: string) => {
    return /^-?\d{16,}$/.test(str) ? '"' + str + '"' : str
  })
  return unpack(JSON.parse(exact) as Object)
}

function buildUrl(base: string, params: Fields): string {
  return base + (base.includes('?') ? '&' : '?') + encodeForm(params)
}

function encodeForm(params: Fields): string {
  return Object.keys(params).map((key: string) => encodeURIComponent(key) + '=' + encodeURIComponent(params[key])).join('&')
}

// Only read literals and flat variable references from a folder page. Never run remote scripts.
function folderParams(html: string): Fields {
  const scripts = html.match(/<script\b[^>]*>[\s\S]*?<\/script>/gi)
  if (!scripts) throw new Error(NOT_AVAILABLE)
  const code = scripts.join('\n').replace(/\/\*[\s\S]*?\*\/|^\s*\/\/[^\n]*/gm, '')
  const params: Fields = {}
  const vars = new Map<string, string>()
  const declarations = /\b(?:var|let|const)\s+([\w$]+)\s*=\s*(?:'([^'\r\n]*)'|"([^"\r\n]*)"|(\d+))\s*[,;]/g
  let found = declarations.exec(code)
  while (found) {
    vars.set(found[1], found[2] || found[3] || found[4] || '')
    found = declarations.exec(code)
  }
  const request = /['"]?url['"]?\s*:\s*['"](?:\.\/|\/)?filemoreajax\.php(?:\?[^'"]*)?['"][^{}]{0,2048}?['"]?data['"]?\s*:\s*\{([^{}]{1,8192})\}/i.exec(code)
  if (!request) throw new Error('此蓝奏地址请在官网打开')
  const pair = /(?:^|,)\s*['"]?(lx|fid|t|k)['"]?\s*:\s*(?:'([^']*)'|"([^"]*)"|([\w$]+))\s*(?=,|$)/g
  let match = pair.exec(request[1])
  while (match) {
    const symbol = match[4] || ''
    params[match[1]] = match[2] || match[3] || (/^\d+$/.test(symbol) ? symbol : vars.get(symbol) || '')
    match = pair.exec(request[1])
  }
  if (!/^\d{1,2}$/.test(params['lx']) || !/^\d{1,20}$/.test(params['fid']) ||
    !params['t'] || !params['k'] || params['t'].length > 128 || params['k'].length > 4096) {
    throw new Error(NOT_AVAILABLE)
  }
  return params
}

function sizeLabel(label: string): string {
  const parts = /^([\d.]+)\s*([kmgt]?)i?b?$/i.exec(label.trim())
  if (!parts) return ''
  const rank = ['', 'k', 'm', 'g', 't'].indexOf(parts[2].toLowerCase())
  return Math.round(Number(parts[1]) * Math.pow(1024, rank)).toString()
}

function parameter(address: string, key: string): string {
  const match = new RegExp('[?&#]' + key + '=([A-Za-z0-9_-]{1,128})(?:[&#]|$)', 'i').exec(address)
  return match ? match[1] : ''
}

function shareThumbnail(platform: string, row: Json): string | undefined {
  if (platform === 'baidu') return baiduThumbnail(row)
  const links: string[] = []
  if (platform === 'tianyi') {
    const icon = (row['icon'] as Json) ?? {}
    links.push(field(icon, ['largeUrl']), field(icon, ['smallUrl']))
  } else if (platform === 'pan123') {
    const source = field(row, ['DownloadUrl'])
    if (pan123Thumbnail(source)) links.push(source)
  } else if (platform === 'c139' && Array.isArray(row['thumbnailUrls'])) {
    for (const thumb of (row['thumbnailUrls'] as Json[]).slice(0, 16)) {
      if (thumb) links.push(field(thumb, ['url']))
    }
  }
  for (const key of ['thumbnail', 'thumbnail_link', 'thumbUrl', 'thumb_url', 'thumbnailUrl', 'thumbnailURL',
    'bigthumbnailURL', 'midthumbnailURL', 'imgsrc', 'cover', 'thumb']) {
    if (typeof row[key] === 'string') links.push(row[key] as string)
  }
  if (platform === 'weiyun') links.push(field(row, ['abstract_url']))
  if (platform === 'pan115') links.push(field(row, ['u']))
  return thumbnailUrl(platform, links)
}

// Only consume an explicit content link on a file. Never reinterpret a
// preview, share page, file ID or personal-drive link as a download grant.
function pikpakBinary(row: Json): Json {
  const links = (row['links'] as Json) ?? {}
  return (links['application/octet-stream'] as Json) ?? {}
}

function publicFileLink(platform: string, row: Json): string {
  if (!publicAllowed(row)) return ''
  if (platform === 'pikpak') {
    const binary = pikpakBinary(row)
    if (!publicAllowed(binary)) return ''
    return publicContent(platform, field(binary, ['url'])) || publicContent(platform, field(row, ['web_content_link']))
  }
  if (platform === 'ilanzou' || platform === 'feijipan') return publicContent(platform, field(row, ['downloadUrl']))
  if (platform === 'weiyun' && !row['cookie_name'] && !row['cookie_value']) {
    return publicContent(platform, field(row, ['download_url']))
  }
  if (platform === 'pan123' && field(row, ['Type']) === '0' && Number(row['Size']) > 0) {
    return publicContent(platform, field(row, ['DownloadUrl']))
  }
  return ''
}

class Directory {
  files: DriveFile[] = []
  private seen: Set<string> = new Set<string>()
  private permitted: boolean = true
  private permittedPlaneRows: Set<DriveFile> = new Set()

  checkRecordGrants(): void {
    for (const file of this.files) {
      if (!this.permitted || (!file.folder && !file.download)) file.downloadBlocked = true
      if (file.downloadBlocked) file.download = ''
    }
  }

  planeRows(): Set<DriveFile> {
    return this.permitted ? this.permittedPlaneRows : new Set<DriveFile>()
  }

  restrict(allowed: boolean): void {
    if (allowed || !this.permitted) return
    this.permitted = false
    for (const file of this.files) file.download = ''
  }

  add(id: string, name: string, folder: boolean, size: string, time?: string, platform: string = '',
    row?: Json, allowed: boolean = true): void {
    if (!id || !name.trim() || id.length > 512 || name.length > 4096) throw new Error(BAD_LIST)
    const key = (folder ? 'd:' : 'f:') + id
    if (this.seen.has(key)) throw new Error('目录内容重复，请刷新后重试')
    if (this.files.length >= MAX_FILES) throw new Error('目录过大，请在官网浏览')
    this.seen.add(key)
    const bytes = Number(size)
    const file: DriveFile = { id, name, folder, modified: fileTime(time),
      bytes: !folder && Number.isSafeInteger(bytes) && bytes > 0 ? bytes : 0, download: '' }
    if (row && !restoreAllowed(row)) file.restoreBlocked = true
    if (platform === 'feijipan' && allowed && row && publicAllowed(row)) this.permittedPlaneRows.add(file)
    if (!folder && (platform === 'lanzou' || platform === 'feijipan' || platform === 'ilanzou')) file.exactBytes = false
    if (!folder && row) {
      const thumb = shareThumbnail(platform, row)
      if (thumb) file.thumbnail = thumb
      if (platform === 'baidu') {
        const direct = field(row, ['dlink'])
        if (allowed && baiduOriginal(direct)) file.download = direct
      } else if (this.permitted && allowed) file.download = publicFileLink(platform, row)
      if (platform === 'wopan' && row['fid']) file.grant = field(row, ['fid'])
    }
    this.files.push(file)
  }
}

function ctName(value: string): string {
  return value.replace(/<[^>]{1,512}>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&').trim()
}

const ctApi: string = 'https://webapi.ctfile.com'

interface CtMember {
  parent: string
  name: string
  page: string
  blocked: boolean
  children?: string[]
}

function ctRootArgs(address: string, args: Fields): string {
  let selected = ''
  const query = address.split('?')
  if (query.length > 2) throw new Error(BAD_LIST)
  for (const part of (query[1] || '').split('#')[0].split('&')) {
    const pair = part.split('=')
    let key = ''
    let value = ''
    try {
      key = decodeURIComponent(pair[0]).toLowerCase()
      if (key !== 'd' && key !== 'fk') continue
      value = decodeURIComponent(pair[1] || '')
    } catch { throw new Error(BAD_LIST) }
    if (pair.length !== 2) throw new Error(BAD_LIST)
    if (key === 'd') {
      if (selected) throw new Error(BAD_LIST)
      selected = ctNumber(value, 'd', true)
      args['folder_id'] = selected
    } else {
      if (args['fk'] || !/^[a-z0-9_-]{1,128}$/i.test(value)) throw new Error(BAD_LIST)
      args['fk'] = value
    }
  }
  return selected
}

function ctNumber(value: string, prefix: string, root: boolean = false): string {
  const id = value.startsWith(prefix) ? value.slice(1) : value
  if (root && id === '0') return id
  if (!/^[1-9]\d{0,31}$/.test(id)) throw new Error(BAD_LIST)
  return id
}

function ctSlug(value: string): string {
  if (value.length > 512 || !/^[a-z0-9]+(?:[-_][a-z0-9]+)*$/i.test(value)) throw new Error(BAD_LIST)
  const parts = value.split('-')
  if (parts.slice(0, 2).some((part: string) => /^[df]?\d{33,}$/.test(part))) throw new Error(BAD_LIST)
  return parts[1] || parts[0]
}

function ctAddress(source: string): string {
  // Keep the server's signed query verbatim, replacing only paging and navigation fields.
  const path = source.startsWith(ctApi + '/') ? source.slice(ctApi.length) : source
  if (path.length > 8192 || /[#\\\s\x00-\x1f\x7f]/.test(path)) throw new Error(BAD_LIST)
  const index = path.indexOf('?')
  const route = index < 0 ? path : path.slice(0, index)
  if (!/^\/?[a-z0-9_-][a-z0-9._-]*(?:\/[a-z0-9_-][a-z0-9._-]*)*$/i.test(route)) throw new Error(BAD_LIST)
  const query: string[] = []
  if (index >= 0) {
    for (const part of path.slice(index + 1).split('&')) {
      if (!part) continue
      let key = ''
      try { key = decodeURIComponent(part.split('=')[0]) } catch { throw new Error(BAD_LIST) }
      if (!/^[a-z0-9_.-]+$/i.test(key)) throw new Error(BAD_LIST)
      if (!/^(folder_id|iDisplayStart|iDisplayLength|sEcho)$/i.test(key)) query.push(part)
    }
  }
  return ctApi + '/' + route.replace(/^\//, '') + (query.length ? '?' + query.join('&') : '')
}

function ctAttributes(tag: string): Fields {
  const attrs: Fields = {}
  const pattern = /(?:^|\s)([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>]+))/g
  let attr = pattern.exec(tag)
  while (attr) {
    const key = attr[1].toLowerCase()
    if (['href', 'title', 'onclick', 'value'].includes(key)) {
      if (attrs[key] !== undefined) throw new Error(BAD_LIST)
      attrs[key] = attr[2] ?? attr[3] ?? attr[4]
    }
    attr = pattern.exec(tag)
  }
  return attrs
}

function ctEntry(cells: Object[], listing: Directory, host: string): void {
  const html = cells.join(' ')
  if (html.length > 32768 || /<!--|<(?:script|style|template)\b/i.test(html)) throw new Error(BAD_LIST)
  let hidden = ''
  const inputs = /<input\s+([^>]{1,4096})>/gi
  let input = inputs.exec(html)
  while (input) {
    const value = ctAttributes(input[1])['value']
    if (value) {
      if (!/^[df][1-9]\d{0,31}$/.test(value) || hidden && value !== hidden) throw new Error(BAD_LIST)
      hidden = value
    }
    input = inputs.exec(html)
  }
  // A row can have decoration and menu links before the actual file name.
  // Only accept one distinct share target or an exact directory call, never arbitrary JS.
  const anchors = /<a\s+([^>]{1,4096})>([\s\S]{0,4096}?)<\/a>/gi
  let anchor = anchors.exec(html)
  let key = ''
  let name = ''
  let page = ''
  while (anchor) {
    const attrs = ctAttributes(anchor[1])
    const label = ctName(attrs['title'] || '') || ctName(anchor[2])
    anchor = anchors.exec(html)
    const href = attrs['href'] || ''
    const target = /^(?:#\/|\/(?!\/))/.test(href) ? 'https://' + host + (href.startsWith('#') ? '/' : '') + href : href
    const path = /^https?:\/\/[a-z0-9.-]+\/(?:#\/)?(f|file|d|dir|s)\/([a-z0-9_-]{1,512})\/?(?:[?#]|$)/i.exec(target)
    const sub = /^\s*load_subdir\(\s*(\d{1,32})\s*,\s*(['"])[a-zA-Z0-9]{1,128}\2\s*\)\s*;?\s*$/.exec(attrs['onclick'] || '')
    let found = ''
    let grant = ''
    if (path && classify(hostOf(target)) === 'ctfile') {
      const prefix = path[1].toLowerCase().startsWith('f') ? 'f' : 'd'
      const segment = ctSlug(path[2])
      const id = /^[df]?\d+$/.test(segment) ? segment : hidden
      found = prefix + ctNumber(id, prefix)
      if (prefix === 'f') grant = 'https://' + hostOf(target) + '/' + path[1] + '/' + path[2]
    }
    if (sub) {
      if (!found && href && !/^(?:#|javascript:void\(0\);?)$/i.test(href)) throw new Error(BAD_LIST)
      const folder = 'd' + ctNumber(sub[1], 'd')
      if (found && found !== folder) throw new Error(BAD_LIST)
      found = folder
    }
    if (!found) continue
    if (hidden && hidden !== found || key && (key !== found || page !== grant)) throw new Error(BAD_LIST)
    key = found
    page = grant
    if (!name) name = label
  }
  if (!key) throw new Error(BAD_LIST)
  listing.add(key.slice(1), name, key[0] === 'd', '')
  if (page) listing.files[listing.files.length - 1].grant = page
}

export class ExtraShares {
  private static revisionSalt: string = ''
  private link: Link
  private skyLogin?: Login
  private readonly skyCurrent?: () => boolean
  private content?: ShareContent
  private stopped: boolean = false
  private client?: rcp.Session
  private device: string = util.generateRandomUUID().replace(/-/g, '')
  private pass: string = ''

  private account: string = ''
  private baiduState?: BaiduShare
  private baiduOwner?: CookieDrive
  private referer: string = ''
  private restoreId: string = ''
  private restoreToken: string = ''
  private restoreCode: string = ''
  private restoreDenied: boolean = false
  private restoreDetails: Map<DriveFile, RestoreDetail> = new Map()
  private members: Set<DriveFile> = new Set()

  private readonly restoreBinding?: CopyBinding
  private command?: MobileCommand
  private panPages?: Pan123Listing
  private lanPages?: LanzouPages
  private woLink?: WopanShare
  private ctSource: string = ''
  private ctRoot: string = ''
  private ctBusy: boolean = false
  private ctMembers: Map<string, CtMember> = new Map()

  constructor(link: Link, account: string = '', content?: ShareContent, restoreBinding?: CopyBinding, woLink?: WopanShare) {
    this.link = link
    this.content = content
    if (link.platform === 'tianyi') {
      this.restoreBinding = restoreBinding
      this.skyCurrent = restoreBinding ? restoreBinding.valid : AccountStore.watching('tianyi')
    }
    if (link.platform === 'c139') this.restoreBinding = restoreBinding
    if (link.platform === 'baidu') {
      this.restoreBinding = restoreBinding
      this.account = account
      this.baiduState = new BaiduShare()
    }
    this.pass = link.code || parameter(link.url, 'pass_code') || parameter(link.url, 'accessCode')
    if (link.platform === 'wopan') this.woLink = woLink ?? new WopanShare(link.url, this.pass)
    if (link.platform === 'feijipan' || link.platform === 'ilanzou') {
      this.pass = parameter(link.url, 'code') || this.pass || (/#([A-Za-z0-9]{4})$/.exec(link.url)?.[1] ?? '')
    }
    if (link.platform === 'ctfile') {
      this.pass = this.pass || parameter(link.url, 'p') || parameter(link.url, 'code') ||
        (/#([A-Za-z0-9]{1,12})$/.exec(link.url)?.[1] || '')
    }
  }

  cancel(): void {
    this.stopped = true
    this.command = undefined
    this.panPages?.close()
    this.lanPages = undefined
    this.account = ''
    this.ctSource = ''
    this.ctRoot = ''
    this.ctMembers.clear()
    this.skyLogin = undefined
    this.woLink?.cancel()
    this.baiduState = undefined
    this.baiduOwner?.close()
    this.members.clear()
    this.restoreDetails.clear()
    this.restoreToken = ''
    this.restoreCode = ''
    try { this.client?.cancel() } catch (_) {}
  }

  private async read(address: string, headers: Fields, body: string, guest?: WeiyunShare): Promise<string> {
    if (this.stopped) throw new Error('已停止')
    if (this.account) {
      if (!address.startsWith('https://pan.baidu.com/')) throw new Error('网盘地址异常')
      const current = await accountCookie('https://pan.baidu.com/api/', undefined, this.restoreBinding)
      if (this.stopped) throw new Error('已停止')
      if (this.account !== current) throw new Error('登录状态已变更，请重新打开分享')
    }
    const session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 9000, transferMs: 18000 } }
    } })
    this.client = session
    try {
      const request = new rcp.Request(address, body ? 'POST' : 'GET', headers, body || undefined)
      const storage = new Uint8Array(4 * 1024 * 1024)
      let used = 0
      let exceeded = false
      request.destination = (data: ArrayBuffer) => {
        if (used + data.byteLength > storage.length) {
          exceeded = true
          session.cancel()
          return
        }
        storage.set(new Uint8Array(data), used)
        used += data.byteLength
      }
      const result = await session.fetch(request)
      if (this.stopped) throw new Error('已停止')
      if (this.link.platform === 'tianyi' && skyShareEndpoint.test(address) && !exceeded &&
        (result.statusCode === 400 || result.statusCode === 401)) {
        const text = util.TextDecoder.create('utf-8').decodeToString(storage.subarray(0, used)).trim()
        if (result.statusCode === 401 && !text) return '{"errorCode":"UserNotLogin"}'
        const refusal = parseResponse(text)
        if (skyShareStatus(refusal) === 'login') return text
        if (result.statusCode === 401 && Object.keys(refusal).every((key: string) => ['http', 'status'].includes(key))) {
          return '{"errorCode":"UserNotLogin"}'
        }
        throw new Error(NOT_AVAILABLE)
      }
      if (result.statusCode === 401) {
        if (address.startsWith('https://api.feijipan.com/ws/file/download?')) {
          throw new Error(this.content?.usesAccount() ? '登录已过期，请重新登录' : '请先登录网盘')
        }
        if (this.account || headers['Authorization'] ||
          address.startsWith('https://cloud.189.cn/api/open/file/getFileDownloadUrl.action?')) {
          throw new Error('登录已过期，请重新登录')
        }
        if (address === 'https://api.guangyapan.com/userres/v1/get_share_download_url') throw new Error('请先登录网盘')
      }
      if (result.statusCode === 429 && this.link.platform === 'pan123' && !body &&
        address.startsWith('https://yun.123pan.cn/b/api/share/get?')) throw Pan123Listing.throttle(result.headers)
      if (result.statusCode === 429) throw new Error('服务限流，请稍后重试')
      if (result.statusCode !== 200 || exceeded) throw new Error(NOT_AVAILABLE)
      if (guest && address === guest.page) {
        for (const cookie of result.cookies ?? []) {
          if (cookie.maxAge !== 0) guest.accept(cookie.name, cookie.value ?? '')
        }
      }
      return util.TextDecoder.create('utf-8').decodeToString(storage.subarray(0, used))
    } catch (err) {
      // A network error can include the request URI (including a share code
      // or an account token). Only expose our explicit user-facing errors.
      const message = (err as Error).message
      if (this.link.platform === 'pan123') {
        if (err === Pan123Listing.limited) throw Pan123Listing.limited
        throw new Error(this.stopped ? '已停止' : NOT_AVAILABLE)
      }
      if (this.link.platform === 'lanzou' && ![NOT_AVAILABLE, '已停止', '服务限流，请稍后重试'].includes(message)) {
        throw new Error(this.stopped ? '已停止' : '蓝奏目录读取失败，请稍后重试')
      }
      if (['feijipan', 'tianyi', 'ctfile'].includes(this.link.platform) &&
        !['请先登录网盘', '登录已过期，请重新登录', '已停止', '服务限流，请稍后重试'].includes(message)) {
        throw new Error(NOT_AVAILABLE)
      }
      throw new Error(message)
    } finally {
      this.client = undefined
      session.close()
    }
  }

  private async fetch(address: string, headers: Fields, body: string = ''): Promise<Json> {
    const text = await this.read(address, headers, body)
    try {
      return parseResponse(text)
    } catch (_) {
      throw new Error(BAD_LIST)
    }
  }

  async direct(file: DriveFile): Promise<ShareTicket> {
    if (this.stopped || !this.content) throw new Error('请重新打开分享')
    if (this.link.platform === 'ctfile') return this.ctTicket(file, this.content)
    return this.content.direct(file, this.pass,
      (url: string, headers: Fields, body: string) => this.fetch(url, headers, body))
  }

  restore(request: RestoreRequest): void {
    if (this.stopped || request.platform !== this.link.platform || this.restoreDenied ||
      !request.items.length || request.items.some((row: DriveFile) => !this.members.has(row) || !!row.restoreBlocked)) {
      throw new Error('分享已变化或不允许转存')
    }
    request.code = this.restoreCode
    if (this.baiduState) {
      if (!this.account) throw new Error('请先登录百度网盘')
      this.baiduState.restore(request)
      return
    }
    if (!this.restoreId) throw new Error('请刷新分享后重试')
    request.shareId = this.restoreId
    request.token = this.restoreToken
    if (request.platform === 'pan123') {
      request.details = request.items.map((row: DriveFile): RestoreDetail => {
        const detail = this.restoreDetails.get(row)
        if (!detail || detail.id !== row.id || detail.folder !== row.folder) throw new Error('未取得转存所需的文件信息')
        return detail
      })
    }
  }

  private checkRestore(row: Json): void {
    if (!restoreAllowed(row)) this.restoreDenied = true
  }

  async list(folder: string): Promise<DriveFile[]> {
    this.lanPages = undefined
    this.members.clear()
    this.restoreDetails.clear()
    this.restoreId = ''
    this.restoreCode = this.pass
    this.restoreToken = ''
    this.restoreDenied = false
    const rows = await this.readDirectory(folder)
    if (this.stopped) throw new Error('已停止')
    if (this.restoreDenied) {
      for (const row of rows) row.restoreBlocked = true
    }
    this.members = new Set<DriveFile>(rows)
    return rows
  }

  private async readDirectory(folder: string, lanCurrent?: () => boolean): Promise<DriveFile[]> {
    if (this.stopped) throw new Error('已停止')
    if (this.link.platform !== classify(hostOf(this.link.url)) || !canList(this.link.platform)) {
      throw new Error('网盘地址与来源不一致')
    }
    if (!/^[A-Za-z0-9_-]{0,32}$/.test(this.pass) || folder.length > 512) throw new Error('请核对分享链接或提取码')
    const routed = this.link.platform === 'c139' || this.link.platform === 'feijipan'
    const share = routed ? publicShareRoute(this.link.url) : undefined
    if (routed && this.link.url.includes('#/') && !share) throw new Error('请核对分享链接或提取码')
    const route = this.link.url.replace(/^https?:\/\/[^/?#]+/i, '').replace(/^\/?#\//, '/').split(/[?#]/)[0]
    if (this.link.platform === 'pan115') {
      const code = /^\/s\/([a-z0-9]+)\/?$/i.exec(route)?.[1]
      if (!code || !/^\d*$/.test(folder)) throw new Error('请核对 115 分享地址')
      this.restoreId = code
      return this.pan115(code, folder || '0')
    }
    if (this.link.platform === 'c139') {
      if (/[?&]linkCode=/.test(this.link.url)) {
        if (!this.command) this.command = new MobileCommand(this.link, this.restoreBinding)
        const command = this.command
        const rows = await command.list(folder, (method: string, params: Json) => this.mobileCall(method, params, command))
        if (this.stopped) throw new Error('已停止')
        this.restoreId = command.id
        this.restoreCode = command.pass
        return rows
      }
      const id = share?.id || parameter(this.link.url, 'linkID') || /^\/w\/(?:i\/)?([A-Za-z0-9_-]+)\/?$/.exec(route)?.[1]
      if (!id) throw new Error('请使用移动云盘完整分享链接或口令')
      return this.mobile(id, folder)
    }
    if (this.link.platform === 'wopan') return this.unicom(folder)
    if (this.link.platform === 'weiyun') {
      const id = /^\/(?:s\/)?([a-zA-Z0-9_-]{1,128})\/?$/.exec(route)?.[1]
      if (hostOf(this.link.url) !== 'share.weiyun.com' || !id) throw new Error('请使用微云的完整分享地址')
      return this.weiyun(id, folder)
    }
    if (this.link.platform === 'ilanzou') {
      const id = /^\/s\/([a-zA-Z0-9_-]{2,128})\/?$/.exec(route)?.[1]
      if (!id || !/^\d{0,32}$/.test(folder)) throw new Error('请核对蓝奏云优享版分享地址')
      return this.recordList(id, folder)
    }
    if (this.link.platform === 'feijipan') {
      const id = share?.id || /^\/s\/([a-zA-Z0-9]{4,64})\/?$/.exec(route)?.[1]
      if (!id || (folder && !/^\d+$/.test(folder))) throw new Error('请核对小飞机分享地址')
      return this.recordList(id, folder)
    }
    if (this.link.platform === 'ctfile') {
      if (this.ctBusy) throw new Error('正在读取分享目录，请稍后再试')
      this.ctBusy = true
      try { return await this.ctfile(route, folder) }
      finally { this.ctBusy = false }
    }
    if (this.link.platform === 'lanzou') return this.lanzou(folder || route, lanCurrent)
    if (this.link.platform === 'baidu') {
      const shortId = parameter(this.link.url, 'surl') || /^\/s\/1([a-zA-Z0-9_-]+)\/?$/.exec(route)?.[1]
      if (!shortId || (folder && !folder.startsWith('/'))) throw new Error('请核对百度分享地址')
      return this.baidu(shortId, folder || '/')
    }
    if (this.link.platform === 'tianyi') {
      const address = tianyiShareRoute(this.link.url)
      if (!address || address.code && this.pass && address.code !== this.pass || !/^\d*$/.test(folder)) {
        throw new Error('请检查天翼分享编号或访问码')
      }
      if (address.code) this.pass = address.code
      return this.tianyi(address.id, folder)
    }
    if (this.link.platform === 'pan123') {
      const shareKey = /^\/(?:s|123pan)\/([a-zA-Z0-9_-]+)\/?$/.exec(route)?.[1] || parameter(this.link.url, 'sk')
      if (!shareKey || !/^\d*$/.test(folder)) throw new Error('请检查 123 网盘分享编号')
      return this.pan123(shareKey, folder)
    }
    const id = /^\/s\/([a-zA-Z0-9_-]+)\/?$/.exec(route)?.[1]
    if (!id) throw new Error('请使用网盘分享链接')
    if (this.link.platform === 'guangya') return this.guangya(id, folder)
    return this.pikpak(id, folder)
  }

  private async pan115(code: string, parent: string): Promise<DriveFile[]> {
    const result = new Directory()
    let allowed = true
    for (let page = 0; page < MAX_PAGES; page++) {
      const endpoint = buildUrl('https://115cdn.com/webapi/share/snap', {
        'share_code': code, 'receive_code': this.link.code, 'cid': parent,
        'offset': String(result.files.length), 'limit': '500', 'asc': '1', 'o': 'file_name'
      })
      const reply = await this.fetch(endpoint, { 'Referer': 'https://115.com/', 'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' })
      if (!isSet(reply['state']) || (reply['success'] !== undefined && !isSet(reply['success']))) throw new Error(NOT_AVAILABLE)
      for (const key of ['errno', 'errNo', 'error_code', 'code']) {
        const value = reply[key]
        if (value !== undefined && value !== 0 && value !== '0' &&
          !(key === 'code' && (value === 200 || value === '200'))) throw new Error(NOT_AVAILABLE)
      }
      const data = unpack(reply['data'])
      this.checkRestore(reply)
      this.checkRestore(data)
      const rows = array(data['list'])
      if (allowed && (!publicAllowed(reply) || !publicAllowed(data))) {
        allowed = false
        for (const seen of result.files) seen.downloadBlocked = true
      }
      for (const row of rows) {
        const file = field(row, ['fid', 'file_id'])
        const id = file || field(row, ['cid', 'category_id'])
        if (!/^\d+$/.test(id)) throw new Error(BAD_LIST)
        result.add(id, field(row, ['n', 'file_name', 'category_name']), !file, field(row, ['s', 'file_size']),
          field(row, ['te', 't']), 'pan115', row)
        const entry = result.files[result.files.length - 1]
        if (!allowed || !publicAllowed(row)) entry.downloadBlocked = true
        if (file) {
          if (row['s'] === undefined && row['file_size'] === undefined) entry.exactBytes = false
          if ((row['file_id'] !== undefined && field(row, ['file_id']) !== file) ||
            ['s', 'file_size'].some((key: string) => row[key] !== undefined && exactLength(row[key]) !== entry.bytes)) {
            entry.downloadBlocked = true
          }
        }
      }
      const count = Number(data['count'])
      if (Number.isSafeInteger(count) && count >= 0) {
        if (result.files.length === count) return result.files
        if (!rows.length || result.files.length > count) throw new Error(BAD_LIST)
      } else if (rows.length < 500) return result.files
    }
    throw new Error(BAD_LIST)
  }

  forkMobile(): ExtraShares {
    if (this.stopped || !this.command || !this.command.id) throw new Error('请重新打开移动云盘口令')
    const child = new ExtraShares(this.link)
    child.command = this.command.fork()
    return child
  }

  mobileId(): string { return this.command?.id ?? '' }

  private async mobileCall(method: string, params: Json, command?: MobileCommand): Promise<Json> {
    if (this.stopped) throw new Error('已停止')
    if (method !== 'getOutLinkGeneral' && method !== 'getOutLinkInfo') throw new Error(BAD_LIST)
    const body: Json = {}
    body[method + 'Req'] = params
    const endpoint = 'https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp/IOutLink/' +
      (method === 'getOutLinkInfo' ? method + 'V6' : method)
    const headers: Fields = { 'hcy-cool-flag': '1', 'Accept-Encoding': 'identity',
      'x-deviceinfo': '||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||', 'x-huawei-channelsrc': '10245500',
      'x-mm-source': '0002', 'Content-Type': 'application/json;charset=UTF-8',
      'Origin': 'https://yun.139.com', 'Referer': 'https://yun.139.com/' }
    const plain = JSON.stringify(body)
    const packet = await packShare(plain, true)
    if (command) {
      const signed = await command.headers(plain)
      headers['Authorization'] = signed['Authorization']
      headers['mcloud-sign'] = signed['mcloud-sign']
      headers['User-Agent'] = 'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Mobile Safari/537.36'
      headers['Accept'] = 'application/json, text/plain, */*'
    }
    let j: Json
    try {
      const value = (await this.read(endpoint, headers, packet)).trim()
      j = parseResponse(value.startsWith('{') ? value : (await unpackShare(value, true)).trim())
    } catch (err) {
      const reason = (err as Error).message
      if (['登录已过期，请重新登录', '服务限流，请稍后重试', '已停止'].includes(reason)) throw new Error(reason)
      throw new Error(NOT_AVAILABLE)
    }
    if (command) {
      await command.check()
      command.inspect(j)
    }
    if (field(j, ['resultCode']) !== '0') throw new Error(NOT_AVAILABLE)
    const data = unpack(j['data'])
    const result = unpack(data[method + 'Resp'] ?? data['getOutLinkRes'] ?? data)
    if (command) {
      command.inspect(data)
      if (result !== data) command.inspect(result)
    }
    return result
  }

  private async mobile(id: string, folder: string): Promise<DriveFile[]> {
    const result = new Directory()
    const general = await this.mobileCall('getOutLinkGeneral', { 'linkID': id, 'isPasswd': 1, 'account': '' })
    this.restoreId = id
    this.checkRestore(general)
    const first = array(general['outLinkGeneral'])[0]
    if (first) this.checkRestore(first)
    const pass = this.pass || (first ? field(first, ['passwd', 'password']) : '')
    this.restoreCode = pass
    for (let start = 1; start <= 19801; start += 200) {
      const data = await this.mobileCall('getOutLinkInfo', { 'account': '', 'linkID': id, 'passwd': pass,
        'caSrt': 1, 'coSrt': 1, 'srtDr': 0, 'bNum': start, 'pCaID': folder || 'root', 'eNum': start + 199 })
      this.checkRestore(data)
      if (!Array.isArray(data['caLst']) && !Array.isArray(data['coLst'])) throw new Error(BAD_LIST)
      const dirs: Json[] = data['caLst'] ? array(data['caLst']) : []
      const files: Json[] = data['coLst'] ? array(data['coLst']) : []
      for (const dir of dirs) result.add(field(dir, ['caID']), field(dir, ['caName']), true, '', undefined, 'c139', dir)
      for (const file of files) {
        result.add(field(file, ['coID']), field(file, ['coName']),
          isSet(file['isdir']) || Number(file['coType']) === 2, field(file, ['coSize']), undefined, 'c139', file)
      }
      if (dirs.length + files.length < 200) return result.files
    }
    throw new Error(BAD_LIST)
  }

  // Reopening a short link may resolve to a different share. A retry and a
  // cross-drive copy can compare this identity without retaining any grant.
  private markShare(shareId: string, parent: string, file: DriveFile, fid: string = ''): void {
    if (!ExtraShares.revisionSalt) ExtraShares.revisionSalt = util.generateRandomUUID(true)
    const identity: string[] = [this.link.platform, shareId, parent, file.folder ? 'folder' : 'file', file.id, fid]
    const digest = (values: string[]): string => {
      const value = hash.createHash('sha256')
      value.update(new util.TextEncoder().encodeInto(JSON.stringify(values)).buffer as ArrayBuffer)
      return value.digest().toLowerCase()
    }
    file.bookmarkRevision = digest(identity)
    file.contentRevision = digest([ExtraShares.revisionSalt].concat(identity))
  }

  private async unicom(folder: string): Promise<DriveFile[]> {
    if (!this.woLink) throw new Error('请重新打开联通分享')
    const route = await this.woLink.location()
    if (this.stopped) throw new Error('已停止')
    if (folder) {
      if (!this.content) throw new Error('请先登录网盘')
      return this.unicomFiles(await this.content.children(route.shareId, folder), route.shareId, folder)
    }
    const input: Fields = { 'shareId': route.shareId, 'shareCode': route.shareCode }
    const body: Json = { 'clientId': route.clientId, 'secret': true,
      'secretType': 'ClientSecret', 'param': await packShare(JSON.stringify(input), false) }
    const payload: Json = { 'header': await woHeader(), 'body': body }
    const origin = 'https://panservice.mail.wo.cn'
    const res = await this.fetch(origin + '/wohome/dispatcher', { 'Origin': origin,
      'Referer': origin + '/h5/wocloudshare/', 'Content-Type': 'application/json',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
        '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' }, JSON.stringify(payload))
    const rsp = unpack(res['RSP'])
    if (field(rsp, ['RSP_CODE']) === '130013') throw new Error('联通分享文件已删除或分享已取消，请使用有效链接')
    if (field(res, ['STATUS']) !== '200' || field(rsp, ['RSP_CODE']) !== '0000') throw new Error(NOT_AVAILABLE)
    const value = rsp['DATA']
    const rows = typeof value === 'string' ? JSON.parse((await unpackShare(value, false))
      .replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (token: string) => /^\d{16,}$/.test(token) ? '"' + token + '"' : token)) as Object : value
    return this.unicomFiles(array(rows), route.shareId, folder, publicAllowed(res) && publicAllowed(rsp))
  }

  private unicomFiles(rows: Json[], shareId: string, parent: string, allowed: boolean = true): DriveFile[] {
    const result = new Directory()
    for (const row of rows) {
      const type = field(row, ['type'])
      if (type !== '0' && type !== '1') throw new Error(BAD_LIST)
      result.add(field(row, ['id', 'fileId']), field(row, ['name', 'fileName']), type === '0', field(row, ['size', 'fileSize']), undefined, 'wopan', row)
      const file = result.files[result.files.length - 1]
      this.markShare(shareId, parent, file, file.grant)
      if (!allowed || !publicAllowed(row) || (!file.folder && !file.grant)) file.downloadBlocked = true
      if (!file.folder) {
        if (row['size'] === undefined && row['fileSize'] === undefined) file.exactBytes = false
        if (['size', 'fileSize'].some((key: string) => row[key] !== undefined && exactLength(row[key]) !== file.bytes)) {
          file.downloadBlocked = true
        }
        this.content?.unicomFile(file, row)
      }
    }
    return result.files
  }

  private async weiyun(id: string, folder: string): Promise<DriveFile[]> {
    if (folder && !/^[a-zA-Z0-9_.=-]{1,256}$/.test(folder)) throw new Error(BAD_LIST)
    const guest = new WeiyunShare(id, this.pass)
    await this.read(guest.page, { 'Referer': 'https://share.weiyun.com/' }, '', guest)
    const listing = new Directory()
    for (let page = folder ? 1 : 0; page <= MAX_PAGES; page++) {
      const view = page === 0
      const start = listing.files.length
      const request = guest.request(folder, start, view)
      const reply = await this.fetch(request.url, request.headers, request.body)
      const result = guest.result(reply, start, view)
      listing.restrict(result.permitted)
      // A truncated overview must be replaced by the paged directory from offset 0.
      if (view && (result.more || !result.folders.length && !result.files.length)) continue
      for (const entry of result.folders) {
        const key = field(entry, ['dir_key'])
        if (key === folder || !/^[a-zA-Z0-9_.=-]{1,256}$/.test(key)) throw new Error(BAD_LIST)
        listing.add(key, field(entry, ['dir_name']), true, '', field(entry, ['mtime', 'modify_time']))
      }
      for (const entry of result.files) {
        const file = field(entry, ['file_id'])
        if (!/^[a-zA-Z0-9_.=-]{1,256}$/.test(file)) throw new Error(BAD_LIST)
        listing.add(file, field(entry, ['file_name', 'filename']), false, field(entry, ['file_size', 'size']),
          field(entry, ['mtime', 'modify_time']), 'weiyun', entry)
      }
      if (!result.more) return listing.files
    }
    throw new Error(BAD_LIST)
  }

  // Both services expose a KiB-based record listing. Their hosts, request
  // timestamps and guest identifiers are distinct, with no shared account.
  private async recordList(id: string, folder: string): Promise<DriveFile[]> {
    const premium = this.link.platform === 'ilanzou'
    const origin = premium ? 'https://www.ilanzou.com' : 'https://www.feijipan.com'
    const base = premium ? 'https://api.ilanzou.com/unproved/' : 'https://api.feijipan.com/ws/'
    const headers: Fields = { 'Origin': origin, 'Referer': origin + '/',
      'Accept-Language': 'zh-CN', 'Content-Type': 'application/json' }
    const args: Fields = { 'devType': '6', 'devModel': 'Chrome', 'extra': '2' }
    if (premium) {
      args['uuid'] = util.generateRandomUUID().toLowerCase()
    } else {
      args['uuid'] = ''
      args['devCode'] = ''
      args['appVersion'] = ''
      this.content?.beginPlaneDirectory(folder)
      args['timestamp'] = await planeTime()
      // A user-initiated resolution uses one consistent browser profile for
      // the guest UUID, membership check, file grant and content request.
      ShareContent.planeProfile(args, headers)
      const device = await this.fetch(buildUrl(base + 'getUuid', args), headers)
      if (Number(device['code']) !== 200) throw new Error(NOT_AVAILABLE)
      const uuid = field(device, ['uuid'])
      if (!/^[A-Za-z0-9_-]{8,128}$/.test(uuid)) throw new Error(NOT_AVAILABLE)
      args['uuid'] = uuid
      args['devCode'] = uuid
    }
    args['shareId'] = id
    if (!premium) this.restoreId = id
    if (!premium || this.pass) args['code'] = this.pass
    args['limit'] = '60'
    const result = new Directory()
    for (let page = folder ? 0 : 1; page <= MAX_PAGES; page++) {
      const root = !folder || page === 0
      if (!root) args['folderId'] = folder
      args['offset'] = String(page || 1)
      args['timestamp'] = premium ? await recordField(Date.now().toString(), false) : await planeTime()
      const address = buildUrl(base + (root ? 'recommend/list?type=0' : 'share/list'), args)
      const data = await this.fetch(address, headers, '{}')
      if (Number(data['code']) !== 200 || [-1, 1, 2].includes(Number(data['status']))) throw new Error(NOT_AVAILABLE)
      result.restrict(publicAllowed(data))
      this.checkRestore(data)
      if (page === 0) {
        if (premium || this.content) {
          // A directory explicitly denied at the share root is not a grant.
          for (const top of array(data['list'])) {
            for (const row of Array.isArray(top['fileList']) ? array(top['fileList']) : [top]) {
              if (Number(row['fileType']) === 2 && field(row, ['folderId']) === folder &&
                (!publicAllowed(top) || !publicAllowed(row))) result.restrict(false)
            }
          }
        }
        continue
      }
      const start = result.files.length
      for (const top of array(data['list'])) {
        for (const row of Array.isArray(top['fileList']) ? array(top['fileList']) : [top]) {
          const type = Number(row['fileType'])
          if (type !== 1 && type !== 2) throw new Error(BAD_LIST)
          const dir = type === 2
          const key = field(row, [dir ? 'folderId' : 'fileId'])
          if (!/^\d{1,32}$/.test(key) || dir && folder === key) throw new Error(BAD_LIST)
          result.add(key, field(row, [dir ? 'folderName' : 'fileName']), dir,
            String(Math.round(Number(row['fileSize']) * 1024)), field(row, ['updTime', 'addTime']), this.link.platform, row, publicAllowed(top))
          if (!restoreAllowed(top)) result.files[result.files.length - 1].restoreBlocked = true
          if (premium && (!publicAllowed(top) || !publicAllowed(row))) result.files[result.files.length - 1].downloadBlocked = true
        }
      }
      const count = result.files.length - start
      const pages = Number(data['totalPage'])
      if (!count && (page > 1 || page < pages)) throw new Error(BAD_LIST)
      if (pages > 0 ? page >= pages : count < 60) {
        if (!premium && this.content) this.content.planeDirectory(folder, id, args['uuid'], result.files, result.planeRows())
        if (premium) result.checkRecordGrants()
        return result.files
      }
    }
    throw new Error(BAD_LIST)
  }

  forkBaidu(): ExtraShares {
    if (this.stopped || !this.baiduState) throw new Error('已停止')
    const copy = new ExtraShares(this.link, this.account)
    copy.baiduState = this.baiduState.fork()
    copy.referer = this.referer
    return copy
  }

  knowsBaidu(folder: string): boolean { return this.baiduState?.knows(folder) === true }

  publicBaidu(file: DriveFile): boolean {
    if (!this.baiduState || this.stopped || this.account || this.pass || file.folder || !file.download) return false
    return this.baiduState.require(file).folder === '/'
  }

  private baiduCookie(key: string = ''): string {
    const headers = baiduHeaders(this.account)
    const cookie = (headers['Cookie'] || '').split('; ').filter((part: string) => part && !part.startsWith('BDCLND='))
    if (key) cookie.push('BDCLND=' + encodeURIComponent(key))
    return cookie.join('; ')
  }

  baiduTransferHeaders(file: DriveFile): Fields {
    if (!this.baiduState) throw new Error('已停止')
    return baiduHeaders(this.baiduCookie(this.baiduState.require(file).key))
  }

  // Like upstream _ownsShare, this is only the user's *own* original.
  // A failed sharedownload or a refused grant must never take this path.
  async baiduOwned(file: DriveFile): Promise<DriveSource | undefined> {
    if (this.stopped || !this.baiduState) throw new Error('已停止')
    const grant = this.baiduState.require(file)
    const original = grant.personal.get(file.id)
    if (!this.account || file.download || !original || grant.sign || grant.timestamp ||
      !/^[1-9]\d{0,31}$/.test(grant.owner) || !/^[1-9]\d{0,31}$/.test(grant.shareId)) return undefined
    const drive = new CookieDrive('baidu', this.account)
    this.baiduOwner = drive
    try {
      const source = await drive.direct(original, grant.owner)
      if (this.stopped || this.baiduState.require(file) !== grant) throw new Error('分享内容已变化，请刷新目录')
      return source
    } finally {
      drive.close()
      if (this.baiduOwner === drive) this.baiduOwner = undefined
    }
  }

  async baiduDownload(file: DriveFile): Promise<string> {
    if (this.stopped || !this.baiduState || this.link.platform !== 'baidu' || file.folder || !/^\d{1,32}$/.test(file.id)) {
      throw new Error('请选择百度分享中的文件')
    }
    const grant = this.baiduState.require(file)
    if (baiduOriginal(file.download)) return file.download
    // Only submit a sharedownload grant explicitly issued with this listing.
    if (!this.account || !/^[a-zA-Z0-9_-]{1,256}$/.test(grant.sign) || !/^\d{1,16}$/.test(grant.timestamp) ||
      !/^\d{1,32}$/.test(grant.owner) || !/^\d{1,32}$/.test(grant.shareId)) {
      throw new Error('该分享未提供直链，请在百度网盘查看下载权限')
    }
    const params: Fields = { 'encrypt': '0', 'product': 'share', 'uk': grant.owner, 'primaryid': grant.shareId,
      'fid_list': '[' + file.id + ']' }
    if (grant.key) params['extra'] = JSON.stringify({ 'sekey': grant.key } as Fields)
    const reply = await this.fetch(buildUrl('https://pan.baidu.com/api/sharedownload',
      { 'sign': grant.sign, 'timestamp': grant.timestamp, 'app_id': '250528', 'clienttype': '0', 'web': '1' }),
      { 'Referer': this.referer, 'Cookie': this.baiduCookie(grant.key), 'Content-Type': 'application/x-www-form-urlencoded' },
      encodeForm(params))
    if (this.stopped || this.baiduState.require(file) !== grant) throw new Error('分享内容已变化，请刷新目录')
    if (Number(reply['errno']) === -6) throw new Error('登录已过期，请重新登录')
    if (String(reply['errno']) !== '0' || !BaiduShare.allowed(reply)) throw new Error('百度未允许直接下载该分享文件')
    BaiduShare.identity(grant, reply)
    const entries = array(reply['list'])
    if (entries.length !== 1) throw new Error('百度未返回匹配的下载地址')
    const item = entries[0]
    BaiduShare.identity(grant, item)
    if (item['path'] !== undefined) BaiduShare.checkPath(grant.folder, field(item, ['path']), file.name)
    if (!BaiduShare.allowed(item) || field(item, ['fs_id']) !== file.id || isSet(item['isdir']) ||
      (item['server_filename'] !== undefined && field(item, ['server_filename']) !== file.name) ||
      (item['size'] !== undefined && Number(item['size']) !== file.bytes) ||
      !baiduOriginal(field(item, ['dlink']))) throw new Error('百度未返回匹配的下载地址')
    return field(item, ['dlink'])
  }

  private async baidu(id: string, folder: string): Promise<DriveFile[]> {
    if (!this.baiduState) throw new Error('已停止')
    const grant = this.baiduState.start(folder)
    const origin = 'https://pan.baidu.com'
    const referer = origin + '/s/1' + id
    this.referer = referer
    const headers: Fields = { 'Referer': referer }
    if (this.account) headers['Cookie'] = this.baiduCookie()
    const args: Fields = { 'method': 'list', 'shorturl': id, 'num': '100', 'dlink': '1',
      'root': folder === '/' ? '1' : '0', 'dir': folder }
    if (this.pass) {
      const verify: Fields = { 'Referer': referer, 'Content-Type': 'application/x-www-form-urlencoded' }
      if (this.account) verify['Cookie'] = this.baiduCookie()
      const verified = await this.fetch(origin + '/share/verify?surl=' + encodeURIComponent(id), verify, encodeForm({ 'pwd': this.pass, 'vcode': '', 'vcode_str': '' }))
      if (this.account && Number(verified['errno']) === -6) throw new Error('登录已过期，请重新登录')
      if (String(verified['errno']) !== '0') throw new Error(NOT_AVAILABLE)
      BaiduShare.restrictRestore(grant, verified)
      if (!BaiduShare.allowed(verified)) grant.blocked = true
      const key = decodeURIComponent(field(verified, ['randsk']))
      if (!key || /[\x00-\x1f\x7f]/.test(key)) throw new Error(NOT_AVAILABLE)
      args['sekey'] = key
      grant.key = key
      headers['Cookie'] = this.baiduCookie(key)
    }
    const result = new Directory()
    for (let page = 1; page <= MAX_PAGES; page++) {
      args['page'] = page.toString()
      const response = await this.fetch(buildUrl(origin + '/rest/2.0/xpan/share', args), headers)
      if (this.account && Number(response['errno']) === -6) throw new Error('登录已过期，请重新登录')
      if (String(response['errno']) !== '0') throw new Error(NOT_AVAILABLE)
      BaiduShare.identity(grant, response)
      BaiduShare.restrictRestore(grant, response)
      if (!BaiduShare.allowed(response)) grant.blocked = true
      if (page === 1) {
        grant.sign = field(response, ['sign'])
        grant.timestamp = field(response, ['timestamp'])
      }
      const batch = array(response['list'])
      for (const item of batch) {
        const isDir = isSet(item['isdir'])
        const token = field(item, [isDir ? 'path' : 'fs_id'])
        const name = field(item, ['server_filename'])
        BaiduShare.identity(grant, item)
        if (!isDir && !/^\d{1,32}$/.test(token)) throw new Error(BAD_LIST)
        if (isDir || item['path'] !== undefined) BaiduShare.checkPath(folder, field(item, ['path']), name)
        const allowed = BaiduShare.allowed(item)
        result.add(token, name, isDir, field(item, ['size']), field(item, ['server_mtime']), 'baidu', item, allowed)
        const row = result.files[result.files.length - 1]
        this.baiduState.capture(grant, row, item)
        if (!allowed) row.downloadBlocked = true
        if (isDir && /^\d{1,32}$/.test(field(item, ['fs_id']))) row.grant = field(item, ['fs_id'])
      }
      if (batch.length < 100) {
        if (this.stopped) throw new Error('已停止')
        this.baiduState.finish(grant, result.files)
        return result.files
      }
    }
    throw new Error(BAD_LIST)
  }

  async firstLanzouPage(folder: string, current: () => boolean): Promise<DriveFile[]> {
    if (this.link.platform !== 'lanzou' || !current()) throw new Error(LAN_EXPIRED)
    this.lanPages = undefined
    return this.readDirectory(folder, current)
  }

  hasMoreLanzou(): boolean {
    const pages = this.lanPages
    if (!pages) return false
    if (!this.stopped && pages.current() && Date.now() < pages.expires) return true
    this.lanPages = undefined
    return false
  }

  async nextLanzouPage(): Promise<DriveFile[]> {
    const pages = this.lanPages
    if (!pages || !this.hasMoreLanzou()) throw new Error(LAN_EXPIRED)
    if (pages.busy) throw new Error('正在读取蓝奏目录，请稍候')
    pages.busy = true
    try {
      const done = await this.readLanzouPage(pages)
      if (this.lanPages !== pages || !this.hasMoreLanzou()) throw new Error(LAN_EXPIRED)
      if (done) this.lanPages = undefined
      return pages.files.slice()
    } finally {
      pages.busy = false
    }
  }

  private async lanzou(path: string, current?: () => boolean): Promise<DriveFile[]> {
    const host = hostOf(this.link.url)
    if (!lanzouHost(host) ||
      !/^\/[a-zA-Z0-9_-]{2,128}\/?$/.test(path)) throw new Error('该蓝奏地址请使用网页打开')
    const origin = 'https://' + host
    const pageUrl = origin + path
    const source = await this.read(pageUrl, { 'Referer': origin + '/' }, '')
    if (this.stopped || (current && !current())) throw new Error(LAN_EXPIRED)
    if (/取消分享|文件夹不存在|文件已失效/.test(source)) throw new Error(NOT_AVAILABLE)
    if (!this.pass && /(?:id\s*=\s*["'](?:pwdload|passwddiv)|type\s*=\s*["']password)/i.test(source)) {
      throw new Error('请填写蓝奏分享提取码')
    }
    const single = lanzouFile(source, path)
    if (single) return [single]
    const args = folderParams(source)
    args['pwd'] = this.pass
    const result = new Directory()
    const children = /class=["'][^"']*mbxfolder[^"']*["'][^>]*>[\s\S]{0,256}?<a\b([^>]+)>([\s\S]{0,2048}?)<\/a>/ig
    let child = children.exec(source)
    while (child) {
      const entry = /\bhref=["'](\/[\w-]{2,128})["']/i.exec(child[1])
      if (entry && entry[1] !== path) result.add(entry[1], ctName(child[2]), true, '')
      child = children.exec(source)
    }
    const pages: LanzouPages = { origin, referer: pageUrl, form: encodeForm(args),
      knownPageSize: /\.length\s*<\s*50\b/.test(source), files: result.files, seen: new Map<string, DriveFile>(),
      current: current ?? (() => true), page: 1, expires: Date.now() + LAN_LIFETIME, busy: false }
    // Scans, downloads and explicit full reads never consume a partial listing.
    while (!await this.readLanzouPage(pages)) {
      if (current) {
        if (this.stopped || !current()) throw new Error(LAN_EXPIRED)
        this.lanPages = pages
        break
      }
    }
    return pages.files.slice()
  }

  private async readLanzouPage(pages: LanzouPages): Promise<boolean> {
    const check = (): void => {
      if (this.stopped || !pages.current() || Date.now() >= pages.expires ||
        (pages.busy && this.lanPages !== pages)) throw new Error(LAN_EXPIRED)
    }
    if (pages.page > 1) await new Promise<void>((resolve) => setTimeout(resolve, 350))
    check()
    const reply = await this.fetch(pages.origin + '/filemoreajax.php', { 'Referer': pages.referer, 'Origin': pages.origin,
      'Content-Type': 'application/x-www-form-urlencoded' }, pages.form + '&pg=' + pages.page)
    check()
    const status = field(reply, ['zt'])
    if (status === '2') return true
    if (status === '4') throw new Error('服务限流，请稍后重试')
    if (status !== '1') throw new Error(NOT_AVAILABLE)
    const rows = array(reply['text'])
    if (!rows.length) return true
    if (rows.length > MAX_FILES) throw new Error(BAD_LIST)
    // A later row can invalidate the whole page. Stage additions so a retry
    // uses the same page number, order and original file objects.
    const staged = new Directory()
    const fresh = new Map<string, DriveFile>()
    for (const row of rows) {
      // A temporary query is not part of the stable file ID.
      const address = row['id']
      if (typeof address !== 'string' || address.length > 8192 || /%(?![a-f0-9]{2})/i.test(address)) throw new Error(BAD_LIST)
      const ref = /^([\w-]{1,128})(?:\?[^\s\x00-\x1f\x7f#]*)?$/.exec(address)?.[1]
      if (!ref) throw new Error(BAD_LIST)
      const name = field(row, ['name_all', 'name'])
      const size = sizeLabel(field(row, ['size']))
      const old = pages.seen.get(ref) ?? fresh.get(ref)
      if (old) {
        if (old.name !== name || old.bytes !== Number(size)) throw new Error('蓝奏目录内容已变化，请刷新后重试')
        continue
      }
      if (pages.files.length + staged.files.length >= MAX_FILES) throw new Error('目录过大，请在官网浏览')
      staged.add(ref, name, false, size, undefined, 'lanzou', row)
      fresh.set(ref, staged.files[staged.files.length - 1])
    }
    const done = pages.knownPageSize && rows.length < 50
    if (!staged.files.length || (!done && pages.page >= MAX_PAGES)) throw new Error(BAD_LIST)
    for (const file of staged.files) {
      pages.seen.set(file.id, file)
      pages.files.push(file)
    }
    pages.page++
    pages.expires = Date.now() + LAN_LIFETIME
    return done
  }

  private async pan123(key: string, folder: string): Promise<DriveFile[]> {
    const result = new Directory()
    let allowed = true
    this.restoreId = key
    if (!this.panPages) this.panPages = new Pan123Listing()
    const pages = this.panPages
    for (let page = 1; page <= MAX_PAGES; page++) {
      const args: Fields = { 'limit': '100', 'next': '0', 'orderBy': 'file_name', 'orderDirection': 'asc',
        'shareKey': key, 'ParentFileId': folder || '0', 'Page': page.toString() }
      if (this.pass) args['SharePwd'] = this.pass
      const response = await pages.page(async (): Promise<Json> => {
        const reply = await this.fetch(buildUrl('https://yun.123pan.cn/b/api/share/get', args),
          { 'Referer': 'https://www.123pan.com/', 'User-Agent': 'Dart/3.12 (dart:io)' })
        const code = field(reply, ['code'])
        if (code === '100011' || code === '429') throw Pan123Listing.limited
        return reply
      })
      if (this.stopped) throw new Error('已停止')
      if (field(response, ['code']) !== '0' || response['success'] === false || response['error']) throw new Error(NOT_AVAILABLE)
      const data = unpack(response['data'])
      if (isSet(data['Expired'])) throw new Error(NOT_AVAILABLE)
      const raw = data['InfoList'] ?? data['infoList']
      const items = array(Array.isArray(raw) ? raw : unpack(raw)['list'])
      if (!Array.isArray(raw)) this.checkRestore(unpack(raw))
      if (allowed && (!publicAllowed(data) || !publicAllowed(response))) {
        allowed = false
        result.restrict(false)
        for (const previous of result.files) {
          previous.downloadBlocked = true
          previous.md5 = undefined
          previous.contentRevision = undefined
        }
      }
      this.checkRestore(response)
      this.checkRestore(data)
      for (const item of items) {
        result.add(field(item, ['FileId']), field(item, ['FileName']), Number(item['Type']) === 1, field(item, ['Size']),
          field(item, ['UpdateAt']), 'pan123', item)
        const entry = result.files[result.files.length - 1]
        if (!allowed || !publicAllowed(item)) entry.downloadBlocked = true
        const digest = contentMd5(field(item, ['Etag']))
        if (!entry.folder && !entry.downloadBlocked && digest && field(item, ['Type']) === '0' &&
          panFileMatches(item, folder || '0', entry.id, entry.bytes, digest)) {
          entry.md5 = digest
          entry.contentRevision = digest
        }
        const s3 = field(item, ['S3KeyFlag', 's3KeyFlag', 's3keyFlag'])
        const etag = field(item, ['Etag', 'ETag', 'etag'])
        const storage = field(item, ['StorageNode', 'storageNode'])
        const type = entry.folder ? '1' : '0'
        const expected: Fields = { 'fileId': entry.id, 'fileID': entry.id, 'id': entry.id, 'type': type,
          'ParentFileId': folder || '0', 'parentFileId': folder || '0', 'parentFileID': folder || '0',
          'fileName': entry.name, 'S3KeyFlag': s3, 's3KeyFlag': s3, 's3keyFlag': s3, 'Etag': etag,
          'ETag': etag, 'etag': etag, 'StorageNode': storage, 'storageNode': storage }
        if (field(item, ['Type']) !== type || Object.keys(expected).some((key: string) =>
          item[key] !== undefined && ((typeof item[key] !== 'number' && typeof item[key] !== 'string') ||
            field(item, [key]) !== expected[key]))) entry.restoreBlocked = true
        this.restoreDetails.set(entry, { id: entry.id, folder: entry.folder, s3, etag, storage })
      }
      const next = field(data, ['Next'])
      if (!items.length || next === '-1' || (!next && items.length < 100)) return result.files
    }
    throw new Error(BAD_LIST)
  }

  skyAuthenticated(): boolean { return !!this.skyLogin }

  private async validateSky(): Promise<void> {
    if (!this.skyCurrent?.() || (this.skyLogin && !await AccountStore.confirm(this.skyLogin)) ||
      this.stopped || !this.skyCurrent?.()) throw new Error('登录状态已变更，请重新打开分享')
  }

  private async skyRead(url: string, headers: Fields): Promise<Json> {
    if (this.link.platform !== 'tianyi' || !skyShareEndpoint.test(url) || this.stopped) throw new Error(NOT_AVAILABLE)
    if (this.skyLogin) await this.validateSky()
    let data = await this.fetch(url, headers)
    if (this.skyLogin) await this.validateSky()
    if (skyShareStatus(data) === 'login') {
      await this.validateSky()
      const owner = this.skyLogin ?? (this.restoreBinding ? AccountStore.copyLogin(this.restoreBinding, 'tianyi') :
        AccountStore.active('tianyi'))
      if (owner?.platform !== 'tianyi' || !owner.cookie || !owner.access || /[\x00-\x1f\x7f]/.test(owner.access)) {
        throw new Error('请先登录网盘')
      }
      this.skyLogin = owner
      await this.validateSky()
      const cookie = owner.access.split(';').map((part: string) => part.trim())
        .filter((part: string) => !!part && !/^share_/i.test(part)).join('; ')
      if (!cookie) throw new Error('请先登录网盘')
      const signed: Fields = { 'Origin': 'https://cloud.189.cn', 'Referer': 'https://cloud.189.cn/web/',
        'Sign-Type': '1', 'Accept': 'application/json;charset=UTF-8', 'User-Agent': headers['User-Agent'],
        'Cookie': cookie + (headers['Cookie'] ? '; ' + headers['Cookie'] : '') }
      data = await this.fetch(url, signed)
      await this.validateSky()
      if (skyShareStatus(data) === 'login') throw new Error('登录已过期，请重新登录')
    }
    if (skyShareStatus(data)) throw new Error(NOT_AVAILABLE)
    return data
  }

  private async tianyi(code: string, folder: string): Promise<DriveFile[]> {
    if (!/^[a-zA-Z0-9]{1,128}$/.test(code) || !/^[a-zA-Z0-9]{0,12}$/.test(this.pass) ||
      (folder && !/^[1-9]\d{0,31}$/.test(folder))) throw new Error(NOT_AVAILABLE)
    const root = 'https://cloud.189.cn/api/open/share/'
    const headers: Fields = { 'Origin': 'https://cloud.189.cn', 'Referer': 'https://cloud.189.cn/web/',
      'Sign-Type': '1', 'Accept': 'application/json;charset=UTF-8', 'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36' }
    const info = await this.skyRead(buildUrl(root + 'getShareInfoByCodeV2.action',
      { 'shareCode': code, 'noCache': Date.now().toString() }), headers)
    const home = field(info, ['fileId'])
    let allowed = publicAllowed(info)
    const locked = Number(info['shareType']) === 3 || (Number(info['shareType']) !== 1 && isSet(info['needAccessCode']))
    if (!home || !['true', 'false', '0', '1'].includes(String(info['isFolder'])) ||
      (locked && !this.pass) || (folder && !isSet(info['isFolder']) && home !== folder)) throw new Error(NOT_AVAILABLE)
    let shareId = field(info, ['shareId'])
    if (this.pass || !shareId) {
      const access = await this.skyRead(buildUrl(root + 'checkAccessCode.action',
        { 'shareCode': code, 'accessCode': this.pass, 'noCache': Date.now().toString() }), headers)
      if (shareId && shareId !== '0' && field(access, ['shareId']) !== shareId) throw new Error(BAD_LIST)
      this.checkRestore(access)
      allowed = allowed && publicAllowed(access)
      shareId = field(access, ['shareId'])
    }
    if (!/^\d+$/.test(shareId)) throw new Error(NOT_AVAILABLE)
    this.restoreId = shareId
    this.checkRestore(info)
    if (this.pass) headers['Cookie'] = 'share_' + shareId + '=' + this.pass
    const isDir = isSet(info['isFolder'])
    const result = new Directory()
    for (let page = 1; page <= MAX_PAGES; page++) {
      const args: Fields = { 'pageNum': page.toString(), 'pageSize': '60', 'iconOption': '5', 'orderBy': 'lastOpTime',
        'descending': 'true', 'fileId': folder || home, 'isFolder': isDir.toString(), 'shareId': shareId,
        'shareMode': field(info, ['shareMode']) || '1', 'accessCode': this.pass, 'noCache': Date.now().toString() }
      if (isDir) args['shareDirFileId'] = folder || home
      const pageData = await this.skyRead(buildUrl(root + 'listShareDir.action', args), headers)
      const data = unpack(pageData['fileListAO'])
      this.checkRestore(pageData)
      this.checkRestore(data)
      allowed = allowed && publicAllowed(pageData) && publicAllowed(data)
      const before = result.files.length
      for (const kind of ['folderList', 'fileList']) {
        if (data[kind] === undefined || data[kind] === null) continue
        for (const row of array(data[kind])) {
          result.add(field(row, ['id', 'fileId']), field(row, ['name', 'fileName']),
            kind === 'folderList', field(row, ['size', 'fileSize']), field(row, ['lastOpTime', 'createDate']), 'tianyi', row)
          const file = result.files[result.files.length - 1]
          this.markShare(shareId, folder || home, file)
          if (!publicAllowed(row)) file.downloadBlocked = true
          if (!file.folder) {
            file.grant = shareId
            const size = field(row, ['size', 'fileSize'])
            if (!size) file.exactBytes = false
            else if (!/^\d+$/.test(size) || !Number.isSafeInteger(Number(size))) file.downloadBlocked = true
          }
        }
      }
      if (!isDir && (result.files.length !== 1 || result.files[0].id !== home)) throw new Error(BAD_LIST)
      const count = Number(data['count'])
      if (count === result.files.length || (Number.isNaN(count) && result.files.length - before < 60)) {
        if (!allowed) for (const file of result.files) file.downloadBlocked = true
        this.content?.tianyiDirectory(shareId, isDir, result.files)
        return result.files
      }
      if (before === result.files.length) throw new Error(BAD_LIST)
    }
    throw new Error(BAD_LIST)
  }

  private async guangRequest(method: string, args: Json): Promise<Json> {
    const response = await this.fetch('https://api.guangyapan.com/userres/v1/' + method,
      { 'Content-Type': 'application/json', 'did': this.device, 'dt': '4',
        'Origin': 'https://www.guangyapan.com', 'Referer': 'https://www.guangyapan.com/' }, JSON.stringify(args))
    if (response['success'] === false || response['error'] || Number(response['code'] ?? 0) !== 0) {
      throw new Error(NOT_AVAILABLE)
    }
    const data = response['data'] ? unpack(response['data']) : response
    if (!publicAllowed(response)) data['allow_download'] = false
    this.checkRestore(response)
    return data
  }

  private async guangya(id: string, folder: string): Promise<DriveFile[]> {
    const access = await this.guangRequest('get_share_access_token', { 'shareId': id, 'code': this.pass })
    const token = field(access, ['accessToken', 'access_token'])
    if (!token) throw new Error(NOT_AVAILABLE)
    this.restoreId = id
    this.restoreToken = token
    this.checkRestore(access)
    const args: Json = { 'parentId': folder, 'pageSize': 100, 'orderBy': 0, 'sortType': 0, 'accessToken': token }
    let restricted = !publicAllowed(access)
    const cursors = new Set<string>()
    const result = new Directory()
    for (let page = 0; page < MAX_PAGES; page++) {
      const data = await this.guangRequest('get_share_page_files_list', args)
      this.checkRestore(data)
      if (!publicAllowed(data)) restricted = true
      const items = array(data['list'] ?? data['files'] ?? data['items'] ?? data['records'] ?? data['content'])
      for (const item of items) {
        const name = field(item, ['fileName', 'name', 'filename', 'dirName', 'title'])
        const type = field(item, ['type', 'fileType']).toLowerCase()
        const kind = field(item, ['resType', 'res_type'])
        const dir = kind === '2' || (kind !== '1' && (isSet(item['isDir']) || isSet(item['isdir']) ||
          isSet(item['dir']) || isSet(item['isFolder']) || isSet(item['folder']) || !!item['dirName'] ||
          ['folder', 'dir', 'directory', '0'].includes(type)))
        result.add(field(item, ['fileId', 'file_id', 'id', 'resId', 'resourceId']), name, dir,
          field(item, ['fileSize', 'size', 'file_size']), undefined, 'guangya', item)
        const file = result.files[result.files.length - 1]
        if (!publicAllowed(item)) file.downloadBlocked = true
        if (!dir && file.bytes > 0 && !file.downloadBlocked) {
          const algorithm = field(item, ['contentHashAlgorithm', 'content_hash_name']).toLowerCase().replace(/-/g, '')
          const keys = algorithm === 'md5' ? ['md5', 'MD5', 'contentHash', 'content_hash'] : ['md5', 'MD5']
          const digest = contentMd5(field(item, keys))
          if (digest && duckFileMatches(item, folder || '0', file.id, file.bytes, digest)) {
            file.md5 = digest
            file.contentRevision = digest
          }
        }
      }
      const cursor = field(data, ['cursor'])
      const more = data['hasMore'] !== undefined ? isSet(data['hasMore']) : data['total'] !== undefined ?
        Number(cursor || result.files.length) < Number(data['total']) : items.length >= 100 && cursor.length > 0
      if (!more) {
        if (restricted) result.files.forEach((file: DriveFile) => { file.downloadBlocked = true })
        return result.files
      }
      if (!cursor || cursors.has(cursor)) throw new Error(BAD_LIST)
      cursors.add(cursor)
      args['cursor'] = data['cursor']
    }
    throw new Error(BAD_LIST)
  }

  private checkPikPak(response: Json): void {
    const status = field(response, ['share_status'])
    if (status === 'PASS_CODE_EMPTY') throw new Error('请填写 PikPak 分享提取码')
    if (status === 'PASS_CODE_ERROR') throw new Error('PikPak 分享提取码错误')
    if (['EXPIRED', 'NOT_FOUND', 'DELETED'].includes(status)) throw new Error('PikPak 分享已失效或被取消')
    if (response['error'] || Number(response['error_code'] ?? 0) !== 0 || status && status !== 'OK') {
      throw new Error('PikPak 暂未提供分享目录，请在官网查看')
    }
  }

  private async pikpak(id: string, folder: string): Promise<DriveFile[]> {
    const ancestors = folder ? folder.split('/') : []
    if (id.length > 128 || ancestors.some((key: string) => !/^[a-zA-Z0-9_-]{1,128}$/.test(key)) ||
      new Set(ancestors).size !== ancestors.length) throw new Error('请核对 PikPak 分享路径')
    // The public share profile in pikpak.dart uses a per-share device ID and no user account.
    const base = 'https://api-drive.mypikpak.com/drive/v1/share'
    const headers: Fields = { 'X-Client-Id': 'YNxT9w7GMdWvEOKa', 'X-Device-Id': this.device,
      'User-Agent': 'ANDROID-com.pikcloud.pikpak/1.21.0' }
    const args: Fields = { 'share_id': id, 'limit': '100', 'thumbnail_size': 'SIZE_SMALL' }
    if (this.pass) args['pass_code'] = this.pass
    const first = await this.fetch(buildUrl(base, args), headers)
    this.checkPikPak(first)
    const grant = field(first, ['pass_code_token'])
    if (!grant || grant.length > 8192 || /[\x00-\x1f\x7f]/.test(grant)) throw new Error(NOT_AVAILABLE)
    this.restoreId = id
    this.restoreToken = grant
    this.checkRestore(first)
    const params: Fields = { 'share_id': id, 'limit': '100', 'thumbnail_size': 'SIZE_SMALL', 'pass_code_token': grant }
    let restricted = !publicAllowed(first)
    if (ancestors.length) params['parent_id'] = ancestors[ancestors.length - 1]
    const result = new Directory()
    const cursors = new Set<string>()
    for (let page = 0; page < MAX_PAGES; page++) {
      const data = await this.fetch(buildUrl(base + '/detail', params), headers)
      this.checkPikPak(data)
      if (!publicAllowed(data)) restricted = true
      result.restrict(!restricted)
      this.checkRestore(data)
      for (const item of array(data['files'])) {
        const key = field(item, ['id'])
        const dir = item['kind'] === 'drive#folder'
        if (!/^[a-zA-Z0-9_-]{1,128}$/.test(key) || dir && ancestors.includes(key)) throw new Error(BAD_LIST)
        if (folder && item['parent_id'] !== undefined && item['parent_id'] !== params['parent_id']) throw new Error(BAD_LIST)
        result.add(dir && folder ? folder + '/' + key : key, field(item, ['name']), dir, field(item, ['size']),
          field(item, ['modified_time', 'created_time']), 'pikpak', item)
        const file = result.files[result.files.length - 1]
        if (!publicAllowed(item) || !publicAllowed(pikpakBinary(item))) file.downloadBlocked = true
        if (item['kind'] === 'drive#file' && file.bytes > 0 && exactLength(item['size']) === file.bytes) {
          const revision = pikpakRevision(item['hash'])
          if (revision) file.contentRevision = revision
        }
      }
      const cursor = field(data, ['next_page_token'])
      if (!cursor) {
        if (restricted) result.files.forEach((file: DriveFile) => { file.downloadBlocked = true })
        return result.files
      }
      if (cursor.length > 8192 || /[\x00-\x1f\x7f]/.test(cursor) || cursors.has(cursor)) throw new Error(BAD_LIST)
      cursors.add(cursor)
      params['page_token'] = cursor
    }
    throw new Error(BAD_LIST)
  }

  forkCtfile(): ExtraShares {
    if (this.stopped || this.ctBusy || this.link.platform !== 'ctfile') throw new Error('请重新打开分享')
    const copy = new ExtraShares(this.link)
    copy.ctRoot = this.ctRoot
    copy.ctSource = this.ctSource
    // Receipts are immutable. Refreshing or cancelling a fork only affects its own map.
    this.ctMembers.forEach((member: CtMember, key: string) => copy.ctMembers.set(key, member))
    return copy
  }

  checkCtPath(folder: string, path: DriveFile[]): void {
    if (path.length > 64 || folder && !this.ctMembers.has('d' + folder)) throw new Error(BAD_LIST)
    if (!path.length) return
    let parent = ''
    for (const step of path) {
      const entry = this.ctMembers.get('d' + step.id)
      if (!step.folder || !step.id || !entry || entry.parent !== parent ||
        entry.name !== step.name) throw new Error('分享目录已变化，请重新打开')
      parent = step.id
    }
    if (parent !== folder) throw new Error(BAD_LIST)
  }

  prepareCtfile(content: ShareContent, folder: string, path: DriveFile[], rows: DriveFile[]): void {
    if (this.stopped || this.ctBusy || this.link.platform !== 'ctfile') throw new Error('请重新打开分享')
    this.checkCtPath(folder, path)
    for (const row of rows) {
      if (row.downloadBlocked) throw new Error('该分享不允许下载')
      if (!this.ctSource) continue // A single-file share is checked against its original link.
      const member = this.ctMembers.get((row.folder ? 'd' : 'f') + row.id)
      if (!member || member.parent !== folder || member.name !== row.name ||
        member.page !== (row.grant || '')) throw new Error('分享内容已变化，请刷新目录后重新选择')
      if (member.blocked) throw new Error('该分享不允许下载')
    }
    this.content = content
  }

  private async ctTicket(file: DriveFile, content: ShareContent): Promise<ShareTicket> {
    if (file.folder || file.downloadBlocked) throw new Error('该分享不允许下载')
    const key = 'f' + ctNumber(file.id, 'f')
    const member = this.ctMembers.get(key)
    const changed = '分享内容已变化，请重新打开'
    let page = file.grant || ''
    if (this.ctSource) {
      if (!member || !page || member.page !== page || member.name !== file.name) throw new Error(changed)
    } else {
      const path = /^https?:\/\/[a-z0-9.-]+\/(?:#\/)?(file|f)\/([a-z0-9_-]{1,512})\/?(?:[?#]|$)/i.exec(this.link.url)
      if (!path || classify(hostOf(this.link.url)) !== 'ctfile') throw new Error(changed)
      ctSlug(path[2])
      page = 'https://' + hostOf(this.link.url) + '/' + path[1] + '/' + path[2]
      if (file.grant && file.grant !== page || this.ctMembers.size && !member) throw new Error(changed)
    }
    if (member?.blocked) throw new Error('该分享不允许下载')
    const original: DriveFile = { id: file.id, name: file.name, bytes: file.bytes, folder: false, grant: page, download: '' }
    const valid = (): void => {
      if (this.stopped || this.ctBusy || this.content !== content || this.ctMembers.get(key) !== member ||
        file.id !== original.id || file.name !== original.name || file.folder || file.downloadBlocked ||
        (this.ctSource || file.grant) && file.grant !== page) throw new Error(changed)
    }
    // The listing grants access only to a share page. ShareContent still rechecks
    // the file identity and time limits before requesting a fresh download ticket.
    const ticket = await content.direct(original, this.pass, async (url: string, headers: Fields, body: string) => {
      valid()
      const data = await this.fetch(url, headers, body)
      valid()
      if (Number(data['code']) === 200 && (!publicAllowed(data) || data['file'] && !publicAllowed(data['file']))) {
        throw new Error('该分享不允许下载')
      }
      return data
    })
    valid()
    if (file.bytes && file.bytes !== original.bytes) throw new Error(changed)
    file.bytes = original.bytes
    return ticket
  }

  private async ctfile(route: string, folder: string): Promise<DriveFile[]> {
    const match = /^\/(f|file|d|dir|s)\/([A-Za-z0-9_-]{1,512})\/?$/.exec(route)
    if (!match || folder && !/^[1-9]\d{0,31}$/.test(folder)) throw new Error('请核对城通分享链接')
    ctSlug(match[2])
    const headers: Fields = { 'Referer': 'https://www.ctfile.com/' }
    const result = new Directory()
    let address = this.ctSource
    let root = this.ctRoot
    let blocked = false
    if (!folder) {
      this.ctMembers.clear()
      this.ctSource = ''
      this.ctRoot = ''
      const kind = match[1][0]
      const args: Fields = { 'path': match[1], 'passcode': this.pass, 'url': this.link.url }
      args[kind] = match[2]
      const selected = kind === 'f' ? '' : ctRootArgs(this.link.url, args)
      const end = kind === 'f' ? '/getfile.php' : kind === 'd' ? '/getdir.php' : '/getshare.php'
      const info = await this.fetch(buildUrl(ctApi + end, args), headers)
      if (Number(info['code']) === 423) throw new Error('请在城通官网完成分享验证')
      if (Number(info['code']) !== 200) throw new Error(NOT_AVAILABLE)
      const file = unpack(info['file'])
      blocked = !publicAllowed(info) || !publicAllowed(file)
      if (kind === 'f') {
        const id = field(file, ['file_id'])
        const key = 'f' + ctNumber(id, 'f')
        result.add(id, field(file, ['file_name', 'name']), false,
          field(file, ['file_size_bytes', 'file_size', 'size']), undefined, 'ctfile', file)
        if (blocked) result.files[0].downloadBlocked = true
        if (this.link.url.includes('/#/')) {
          result.files[0].grant = 'https://' + hostOf(this.link.url) + '/' + match[1] + '/' + match[2]
        }
        this.ctMembers.set(key, { parent: '', name: result.files[0].name, page: result.files[0].grant || '', blocked })
        return result.files
      }
      if (typeof file['url'] !== 'string') throw new Error(BAD_LIST)
      address = ctAddress(field(file, ['url']))
      root = file['folder_id'] === undefined ? selected || '0' : ctNumber(field(file, ['folder_id']), 'd', true)
      if (selected && selected !== root) throw new Error(BAD_LIST)
    }
    const branch = this.ctMembers.get('d' + folder)
    if (folder) {
      if (!branch || !address || !root) throw new Error('分享目录已变化，请重新打开')
      blocked = branch.blocked
      // An incomplete refresh cannot leave older descendants authorized.
      const remove: string[] = branch.children?.slice() ?? []
      while (remove.length) {
        const key = remove.pop() ?? ''
        const children = this.ctMembers.get(key)?.children
        if (children) for (const child of children) remove.push(child)
        this.ctMembers.delete(key)
      }
      this.ctMembers.set('d' + folder, { parent: branch.parent, name: branch.name, page: '', blocked })
    }
    const parent = folder || root
    for (let page = 1; page <= MAX_PAGES; page++) {
      const params: Fields = { 'folder_id': parent, 'iDisplayStart': result.files.length.toString(),
        'iDisplayLength': '100', 'sEcho': page.toString() }
      const response = await this.fetch(buildUrl(address, params), headers)
      if (Number(response['code']) === 423) throw new Error('请在城通官网完成分享验证')
      if (Number(response['code'] ?? 200) !== 200) throw new Error(NOT_AVAILABLE)
      if (!publicAllowed(response)) blocked = true
      const rows = response['aaData'] ?? response['data']
      if (!Array.isArray(rows)) throw new Error(BAD_LIST)
      for (const cells of rows as Object[]) {
        if (!Array.isArray(cells)) throw new Error(BAD_LIST)
        ctEntry(cells as Object[], result, hostOf(this.link.url))
      }
      const total = Number(response['iTotalDisplayRecords'] ?? response['recordsFiltered'] ?? -1)
      if (!Number.isSafeInteger(total) || total < -1 || total >= 0 && result.files.length > total) throw new Error(BAD_LIST)
      if (total !== result.files.length && (rows as Object[]).length) continue
      if (total > result.files.length || this.stopped) throw new Error(BAD_LIST)
      // Publish only complete listings. Never derive a child address from its ID.
      const keys = result.files.map((row: DriveFile) => (row.folder ? 'd' : 'f') + row.id)
      if (keys.some((key: string) => key === 'd' + root || this.ctMembers.has(key))) throw new Error(BAD_LIST)
      this.ctSource = address
      this.ctRoot = root
      if (branch) {
        this.ctMembers.set('d' + folder, { parent: branch.parent, name: branch.name, page: '', blocked, children: keys })
      }
      result.files.forEach((row: DriveFile, index: number) => {
        if (blocked) row.downloadBlocked = true
        this.ctMembers.set(keys[index], { parent: folder, name: row.name, page: row.grant || '', blocked })
      })
      return result.files
    }
    throw new Error(BAD_LIST)
  }
}
