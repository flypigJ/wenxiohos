// AGPL-3.0-only. Anonymous listing logic adapted from z7786/wenxi a2d9f03
// lib/data/providers/{pan123,tianyi,guangya,pikpak,ctfile}.dart.
// Do not forward WebView login credentials or fabricate direct download URLs.
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { Link, hostOf, classify } from '../core/Links'
import { DriveFile } from './Files'

type Json = Record<string, Object>
type Fields = Record<string, string>
const MAX_PAGES: number = 100
const MAX_FILES: number = 10000
const NOT_AVAILABLE: string = '分享需要验证、已失效或提取码有误，请在官网查看'
const BAD_LIST: string = '网盘未返回完整目录，请刷新或在官网查看'

export function canList(id: string): boolean {
  return ['pan123', 'tianyi', 'guangya', 'pikpak', 'ctfile'].includes(id)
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
  const pairs = Object.keys(params).map((key: string) => encodeURIComponent(key) + '=' + encodeURIComponent(params[key]))
  return base + (base.includes('?') ? '&' : '?') + pairs.join('&')
}

function parameter(address: string, key: string): string {
  const match = new RegExp('[?&#]' + key + '=([A-Za-z0-9_-]{1,128})(?:[&#]|$)', 'i').exec(address)
  return match ? match[1] : ''
}

class Directory {
  files: DriveFile[] = []
  private seen: Set<string> = new Set<string>()
  add(id: string, name: string, folder: boolean, size: string): void {
    if (!id || !name.trim() || id.length > 512 || name.length > 4096) throw new Error(BAD_LIST)
    const key = (folder ? 'd:' : 'f:') + id
    if (this.seen.has(key)) throw new Error('目录内容重复，请刷新后重试')
    if (this.files.length >= MAX_FILES) throw new Error('目录过大，请在官网浏览')
    this.seen.add(key)
    const bytes = Number(size)
    this.files.push({ id, name, folder, bytes: !folder && Number.isSafeInteger(bytes) && bytes > 0 ? bytes : 0, download: '' })
  }
}

function ctName(value: string): string {
  return value.replace(/<[^>]{1,512}>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&').trim()
}

function ctEntry(cells: Object[], listing: Directory): void {
  const html = cells.join(' ')
  const anchor = /<a\s+([^>]{1,4096})>([\s\S]{1,4096}?)<\/a>/i.exec(html)
  if (!anchor) throw new Error(BAD_LIST)
  const title = /\btitle\s*=\s*["']([^"']+)["']/i.exec(anchor[1])
  const name = ctName(title ? title[1] : anchor[2])
  const sub = /\bload_subdir\(\s*(\d+)\s*,\s*['"][a-z0-9]+['"]\s*\)/i.exec(anchor[1])
  if (sub) {
    listing.add(sub[1], name, true, '')
    return
  }
  const href = /\bhref\s*=\s*["']([^"']+)["']/i.exec(anchor[1])
  if (!href) throw new Error(BAD_LIST)
  const path = /\/(f|file|d|dir|s)\/([a-zA-Z0-9_-]+)(?:[/?#]|$)/.exec(href[1])
  if (!path) throw new Error(BAD_LIST)
  const folder = !path[1].startsWith('f')
  const hidden = /<input\s+[^>]*?\bvalue\s*=\s*["']([df])(\d+)["']/i.exec(html)
  const parts = path[2].split('-')
  const fileId = hidden && hidden[1] === (folder ? 'd' : 'f') ? hidden[2] : (parts[1] || parts[0])
  if (!/^\d+$/.test(fileId)) throw new Error(BAD_LIST)
  listing.add(fileId, name, folder, '')
}

export class ExtraShares {
  private link: Link
  private stopped: boolean = false
  private client?: rcp.Session
  private device: string = util.generateRandomUUID().replace(/-/g, '')
  private pass: string = ''

  constructor(link: Link) {
    this.link = link
    this.pass = link.code || parameter(link.url, 'pass_code') || parameter(link.url, 'accessCode')
    if (link.platform === 'ctfile') {
      this.pass = this.pass || parameter(link.url, 'p') || parameter(link.url, 'code') ||
        (/#([A-Za-z0-9]{1,12})$/.exec(link.url)?.[1] || '')
    }
  }

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch (_) {}
  }

  private async fetch(address: string, headers: Fields, body: string = ''): Promise<Json> {
    if (this.stopped) throw new Error('已停止')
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
      if (result.statusCode === 429) throw new Error('服务限流，请稍后重试')
      if (result.statusCode !== 200 || exceeded) throw new Error(NOT_AVAILABLE)
      try {
        return parseResponse(util.TextDecoder.create('utf-8').decodeToString(storage.subarray(0, used)))
      } catch (_) {
        throw new Error(BAD_LIST)
      }
    } finally {
      this.client = undefined
      session.close()
    }
  }

  async list(folder: string): Promise<DriveFile[]> {
    if (this.stopped) throw new Error('已停止')
    if (this.link.platform !== classify(hostOf(this.link.url)) || !canList(this.link.platform)) {
      throw new Error('网盘地址与来源不一致')
    }
    if (!/^[A-Za-z0-9_-]{0,32}$/.test(this.pass) || folder.length > 512) throw new Error('请核对分享链接或提取码')
    const route = this.link.url.replace(/^https?:\/\/[^/?#]+/i, '').replace(/^\/?#\//, '/').split(/[?#]/)[0]
    if (this.link.platform === 'ctfile') return this.ctfile(route, folder)
    if (this.link.platform === 'tianyi') {
      const code = /^\/t\/([A-Za-z0-9]+)\/?$/.exec(route)?.[1] || parameter(this.link.url, 'code')
      if (!code || !/^\d*$/.test(folder)) throw new Error('请检查天翼分享编号')
      return this.tianyi(code, folder)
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

  private async pan123(key: string, folder: string): Promise<DriveFile[]> {
    const result = new Directory()
    for (let page = 1; page <= MAX_PAGES; page++) {
      const args: Fields = { 'limit': '100', 'next': '0', 'orderBy': 'file_name', 'orderDirection': 'asc',
        'shareKey': key, 'ParentFileId': folder || '0', 'Page': page.toString() }
      if (this.pass) args['SharePwd'] = this.pass
      if (page > 1) await new Promise<void>((resolve) => setTimeout(resolve, 250))
      const response = await this.fetch(buildUrl('https://yun.123pan.cn/b/api/share/get', args),
        { 'Referer': 'https://www.123pan.com/' })
      if (Number(response['code']) !== 0) throw new Error(NOT_AVAILABLE)
      const data = unpack(response['data'])
      if (isSet(data['Expired'])) throw new Error(NOT_AVAILABLE)
      const raw = data['InfoList'] ?? data['infoList']
      const items = array(Array.isArray(raw) ? raw : unpack(raw)['list'])
      for (const item of items) {
        result.add(field(item, ['FileId']), field(item, ['FileName']), Number(item['Type']) === 1, field(item, ['Size']))
      }
      const next = field(data, ['Next'])
      if (!items.length || next === '-1' || (!next && items.length < 100)) return result.files
    }
    throw new Error(BAD_LIST)
  }

  private async tianyi(code: string, folder: string): Promise<DriveFile[]> {
    const root = 'https://cloud.189.cn/api/open/share/'
    const headers: Fields = { 'Origin': 'https://cloud.189.cn', 'Referer': 'https://cloud.189.cn/web/',
      'Sign-Type': '1', 'Accept': 'application/json;charset=UTF-8' }
    const info = await this.fetch(buildUrl(root + 'getShareInfoByCodeV2.action',
      { 'shareCode': code, 'noCache': Date.now().toString() }), headers)
    const home = field(info, ['fileId'])
    const locked = Number(info['shareType']) === 3 || (Number(info['shareType']) !== 1 && isSet(info['needAccessCode']))
    if (!home || info['isFolder'] === undefined || (locked && !this.pass)) throw new Error(NOT_AVAILABLE)
    let shareId = field(info, ['shareId'])
    if (this.pass || !shareId) {
      const access = await this.fetch(buildUrl(root + 'checkAccessCode.action',
        { 'shareCode': code, 'accessCode': this.pass, 'noCache': Date.now().toString() }), headers)
      shareId = field(access, ['shareId'])
    }
    if (!/^\d+$/.test(shareId)) throw new Error(NOT_AVAILABLE)
    if (this.pass) headers['Cookie'] = 'share_' + shareId + '=' + this.pass
    const isDir = isSet(info['isFolder'])
    const result = new Directory()
    for (let page = 1; page <= MAX_PAGES; page++) {
      const args: Fields = { 'pageNum': page.toString(), 'pageSize': '60', 'iconOption': '5', 'orderBy': 'lastOpTime',
        'descending': 'true', 'fileId': folder || home, 'isFolder': isDir.toString(), 'shareId': shareId,
        'shareMode': field(info, ['shareMode']) || '1', 'accessCode': this.pass, 'noCache': Date.now().toString() }
      if (isDir) args['shareDirFileId'] = folder || home
      const data = unpack((await this.fetch(buildUrl(root + 'listShareDir.action', args), headers))['fileListAO'])
      const before = result.files.length
      for (const kind of ['folderList', 'fileList']) {
        if (data[kind] === undefined || data[kind] === null) continue
        for (const row of array(data[kind])) {
          result.add(field(row, ['id', 'fileId']), field(row, ['name', 'fileName']),
            kind === 'folderList', field(row, ['size', 'fileSize']))
        }
      }
      if (!isDir && (result.files.length !== 1 || result.files[0].id !== home)) throw new Error(BAD_LIST)
      const count = Number(data['count'])
      if (count === result.files.length) return result.files
      if (before === result.files.length) throw new Error(BAD_LIST)
      if (Number.isNaN(count) && result.files.length - before < 60) return result.files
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
    return response['data'] ? unpack(response['data']) : response
  }

  private async guangya(id: string, folder: string): Promise<DriveFile[]> {
    const access = await this.guangRequest('get_share_access_token', { 'shareId': id, 'code': this.pass })
    const token = field(access, ['accessToken', 'access_token'])
    if (!token) throw new Error(NOT_AVAILABLE)
    const args: Json = { 'parentId': folder, 'pageSize': 100, 'orderBy': 0, 'sortType': 0, 'accessToken': token }
    const cursors = new Set<string>()
    const result = new Directory()
    for (let page = 0; page < MAX_PAGES; page++) {
      const data = await this.guangRequest('get_share_page_files_list', args)
      const items = array(data['list'] ?? data['files'] ?? data['items'] ?? data['records'] ?? data['content'])
      for (const item of items) {
        const name = field(item, ['fileName', 'name', 'filename', 'dirName', 'title'])
        const type = field(item, ['type', 'fileType']).toLowerCase()
        const kind = field(item, ['resType', 'res_type'])
        const dir = kind === '2' || (kind !== '1' && (isSet(item['isDir']) || isSet(item['isdir']) ||
          isSet(item['dir']) || isSet(item['isFolder']) || isSet(item['folder']) || !!item['dirName'] ||
          ['folder', 'dir', 'directory', '0'].includes(type)))
        result.add(field(item, ['fileId', 'file_id', 'id', 'resId', 'resourceId']), name, dir,
          field(item, ['fileSize', 'size', 'file_size']))
      }
      const cursor = field(data, ['cursor'])
      const more = data['hasMore'] !== undefined ? isSet(data['hasMore']) : data['total'] !== undefined ?
        Number(cursor || result.files.length) < Number(data['total']) : items.length >= 100 && cursor.length > 0
      if (!more) return result.files
      if (!cursor || cursors.has(cursor)) throw new Error(BAD_LIST)
      cursors.add(cursor)
      args['cursor'] = data['cursor']
    }
    throw new Error(BAD_LIST)
  }

  private async pikpak(id: string, folder: string): Promise<DriveFile[]> {
    const base = 'https://api-drive.mypikpak.com/drive/v1/share'
    const headers: Fields = { 'Origin': 'https://mypikpak.com', 'Referer': 'https://mypikpak.com/',
      'X-Device-Id': this.device }
    const args: Fields = { 'share_id': id, 'limit': '100', 'thumbnail_size': 'SIZE_SMALL' }
    if (this.pass) args['pass_code'] = this.pass
    const first = await this.fetch(buildUrl(base, args), headers)
    const grant = field(first, ['pass_code_token'])
    if (!grant || first['error'] || (first['share_status'] && first['share_status'] !== 'OK')) {
      throw new Error(NOT_AVAILABLE)
    }
    const params: Fields = { 'share_id': id, 'limit': '100', 'thumbnail_size': 'SIZE_SMALL', 'pass_code_token': grant }
    if (folder) params['parent_id'] = folder
    const result = new Directory()
    const cursors = new Set<string>()
    for (let page = 0; page < MAX_PAGES; page++) {
      const data = await this.fetch(buildUrl(base + '/detail', params), headers)
      if (data['error'] || (data['share_status'] && data['share_status'] !== 'OK')) throw new Error(NOT_AVAILABLE)
      for (const item of array(data['files'])) {
        result.add(field(item, ['id']), field(item, ['name']), item['kind'] === 'drive#folder', field(item, ['size']))
      }
      const cursor = field(data, ['next_page_token'])
      if (!cursor) return result.files
      if (cursors.has(cursor)) throw new Error(BAD_LIST)
      cursors.add(cursor)
      params['page_token'] = cursor
    }
    throw new Error(BAD_LIST)
  }

  private async ctfile(route: string, folder: string): Promise<DriveFile[]> {
    const match = /^\/(f|file|d|dir|s)\/([A-Za-z0-9_-]+)\/?$/.exec(route)
    if (!match || !/^\d*$/.test(folder)) throw new Error('请核对城通分享链接')
    const kind = match[1][0]
    const base = 'https://webapi.ctfile.com'
    const headers: Fields = { 'Referer': 'https://www.ctfile.com/' }
    const args: Fields = { 'path': match[1], 'passcode': this.pass, 'url': this.link.url }
    args[kind] = match[2]
    const selected = parameter(this.link.url, 'd')
    const fk = parameter(this.link.url, 'fk')
    if (selected && /^\d+$/.test(selected)) args['folder_id'] = selected
    if (fk) args['fk'] = fk
    const end = kind === 'f' ? '/getfile.php' : kind === 'd' ? '/getdir.php' : '/getshare.php'
    const info = await this.fetch(buildUrl(base + end, args), headers)
    if (Number(info['code']) !== 200) throw new Error(NOT_AVAILABLE)
    const file = unpack(info['file'])
    const result = new Directory()
    if (kind === 'f') {
      result.add(field(file, ['file_id']), field(file, ['file_name', 'name']), false,
        field(file, ['file_size_bytes', 'file_size', 'size']))
      return result.files
    }
    const source = field(file, ['url'])
    const absolute = source.startsWith('/') && !source.startsWith('//') ? base + source : source
    if (!absolute.startsWith(base + '/') || hostOf(absolute) !== 'webapi.ctfile.com') throw new Error(BAD_LIST)
    const parts = absolute.split('#')[0].split('?')
    const query = (parts[1] || '').split('&').filter((part: string) =>
      !!part && !/^(folder_id|iDisplayStart|iDisplayLength|sEcho)=/.test(part))
    const address = parts[0] + (query.length > 0 ? '?' + query.join('&') : '')
    const parent = folder || field(file, ['folder_id']).replace(/^d/, '') || '0'
    for (let page = 1; page <= MAX_PAGES; page++) {
      const params: Fields = { 'folder_id': parent, 'iDisplayStart': result.files.length.toString(),
        'iDisplayLength': '100', 'sEcho': page.toString() }
      const response = await this.fetch(buildUrl(address, params), headers)
      if (Number(response['code'] ?? 200) !== 200) throw new Error(NOT_AVAILABLE)
      const rows = response['aaData'] ?? response['data']
      if (!Array.isArray(rows)) throw new Error(BAD_LIST)
      for (const cells of rows as Object[]) {
        if (!Array.isArray(cells)) throw new Error(BAD_LIST)
        ctEntry(cells as Object[], result)
      }
      const total = Number(response['iTotalDisplayRecords'] ?? response['recordsFiltered'] ?? -1)
      if (total >= 0 && result.files.length >= total) return result.files
      if ((rows as Object[]).length === 0) {
        if (total > result.files.length) throw new Error(BAD_LIST)
        return result.files
      }
    }
    throw new Error(BAD_LIST)
  }
}
