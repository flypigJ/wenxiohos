// AGPL-3.0-only. Anonymous listing logic adapted from z7786/wenxi a2d9f03
// lib/data/providers/{pan123,tianyi,guangya,pikpak,ctfile,baidu,lanzou,pan115,c139,wopan,feijipan}.dart.
// Do not forward WebView login credentials or fabricate direct download URLs.
import { planeTime, packShare, unpackShare, woHeader } from './ShareCodec'
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { Link, hostOf, classify } from '../core/Links'
import { DriveFile, fileTime } from './Files'

type Json = Record<string, Object>
type Fields = Record<string, string>
const MAX_PAGES: number = 100
const MAX_FILES: number = 10000
const NOT_AVAILABLE: string = '分享需要验证、已失效或提取码有误，请在官网查看'
const BAD_LIST: string = '网盘未返回完整目录，请刷新或在官网查看'

export function canList(id: string): boolean {
  return ['pan123', 'tianyi', 'guangya', 'pikpak', 'ctfile', 'baidu', 'lanzou', 'feijipan', 'c139', 'wopan', 'pan115'].includes(id)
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

class Directory {
  files: DriveFile[] = []
  private seen: Set<string> = new Set<string>()
  add(id: string, name: string, folder: boolean, size: string, time?: string): void {
    if (!id || !name.trim() || id.length > 512 || name.length > 4096) throw new Error(BAD_LIST)
    const key = (folder ? 'd:' : 'f:') + id
    if (this.seen.has(key)) throw new Error('目录内容重复，请刷新后重试')
    if (this.files.length >= MAX_FILES) throw new Error('目录过大，请在官网浏览')
    this.seen.add(key)
    const bytes = Number(size)
    this.files.push({ id, name, folder, modified: fileTime(time),
      bytes: !folder && Number.isSafeInteger(bytes) && bytes > 0 ? bytes : 0, download: '' })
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
    if (link.platform === 'feijipan') {
      this.pass = parameter(link.url, 'code') || this.pass || (/#([A-Za-z0-9]{4})$/.exec(link.url)?.[1] ?? '')
    }
    if (link.platform === 'ctfile') {
      this.pass = this.pass || parameter(link.url, 'p') || parameter(link.url, 'code') ||
        (/#([A-Za-z0-9]{1,12})$/.exec(link.url)?.[1] || '')
    }
  }

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch (_) {}
  }

  private async read(address: string, headers: Fields, body: string): Promise<string> {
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
      return util.TextDecoder.create('utf-8').decodeToString(storage.subarray(0, used))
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

  async list(folder: string): Promise<DriveFile[]> {
    if (this.stopped) throw new Error('已停止')
    if (this.link.platform !== classify(hostOf(this.link.url)) || !canList(this.link.platform)) {
      throw new Error('网盘地址与来源不一致')
    }
    if (!/^[A-Za-z0-9_-]{0,32}$/.test(this.pass) || folder.length > 512) throw new Error('请核对分享链接或提取码')
    const route = this.link.url.replace(/^https?:\/\/[^/?#]+/i, '').replace(/^\/?#\//, '/').split(/[?#]/)[0]
    if (this.link.platform === 'pan115') {
      const code = /^\/s\/([a-z0-9]+)\/?$/i.exec(route)?.[1]
      if (!code || !/^\d*$/.test(folder)) throw new Error('请核对 115 分享地址')
      return this.pan115(code, folder || '0')
    }
    if (this.link.platform === 'c139') {
      const id = parameter(this.link.url, 'linkID') || /^\/w\/(?:i\/)?([A-Za-z0-9_-]+)\/?$/.exec(route)?.[1] ||
        /\/m\/i\?([A-Za-z0-9]+)(?:&|$)/.exec(this.link.url)?.[1]
      if (!id) throw new Error('请使用移动云盘完整分享链接，口令需要在网页登录')
      return this.mobile(id, folder)
    }
    if (this.link.platform === 'wopan') return this.unicom(folder)
    if (this.link.platform === 'feijipan') {
      const id = /^\/s\/([a-zA-Z0-9]{4,64})\/?$/.exec(route)?.[1]
      if (!id || (folder && !/^\d+$/.test(folder))) throw new Error('请核对小飞机分享地址')
      return this.plane(id, folder)
    }
    if (this.link.platform === 'ctfile') return this.ctfile(route, folder)
    if (this.link.platform === 'lanzou') return this.lanzou(folder || route)
    if (this.link.platform === 'baidu') {
      const shortId = parameter(this.link.url, 'surl') || /^\/s\/1([a-zA-Z0-9_-]+)\/?$/.exec(route)?.[1]
      if (!shortId || (folder && !folder.startsWith('/'))) throw new Error('请核对百度分享地址')
      return this.baidu(shortId, folder || '/')
    }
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

  private async pan115(code: string, parent: string): Promise<DriveFile[]> {
    const result = new Directory()
    for (let page = 0; page < MAX_PAGES; page++) {
      const endpoint = buildUrl('https://115cdn.com/webapi/share/snap', {
        'share_code': code, 'receive_code': this.link.code, 'cid': parent,
        'offset': String(result.files.length), 'limit': '500', 'asc': '1', 'o': 'file_name'
      })
      const reply = await this.fetch(endpoint, { 'Referer': 'https://115cdn.com/' })
      if (!isSet(reply['state'])) throw new Error(NOT_AVAILABLE)
      const data = unpack(reply['data'])
      const rows = array(data['list'])
      for (const row of rows) {
        const file = field(row, ['fid', 'file_id'])
        const id = file || field(row, ['cid', 'category_id'])
        if (!/^\d+$/.test(id)) throw new Error(BAD_LIST)
        result.add(id, field(row, ['n', 'file_name', 'category_name']), !file, field(row, ['s', 'file_size']),
          field(row, ['te', 't']))
      }
      const count = Number(data['count'])
      if (Number.isSafeInteger(count) && count >= 0) {
        if (result.files.length === count) return result.files
        if (!rows.length || result.files.length > count) throw new Error(BAD_LIST)
      } else if (rows.length < 500) return result.files
    }
    throw new Error(BAD_LIST)
  }

  private async mobileCall(method: string, params: Json): Promise<Json> {
    const body: Json = {}
    body[method + 'Req'] = params
    const endpoint = 'https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp/IOutLink/' +
      (method === 'getOutLinkInfo' ? method + 'V6' : method)
    const value = await this.read(endpoint, { 'hcy-cool-flag': '1', 'Accept-Encoding': 'identity',
      'x-deviceinfo': '||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||', 'x-huawei-channelsrc': '10245500',
      'x-mm-source': '0002', 'Content-Type': 'application/json;charset=UTF-8',
      'Origin': 'https://yun.139.com', 'Referer': 'https://yun.139.com/' }, await packShare(JSON.stringify(body), true))
    const j = parseResponse(value.trim().startsWith('{') ? value : await unpackShare(value, true))
    if (field(j, ['resultCode']) !== '0') throw new Error(NOT_AVAILABLE)
    const data = unpack(j['data'])
    return unpack(data[method + 'Resp'] ?? data['getOutLinkRes'] ?? data)
  }

  private async mobile(id: string, folder: string): Promise<DriveFile[]> {
    const result = new Directory()
    const general = await this.mobileCall('getOutLinkGeneral', { 'linkID': id, 'isPasswd': 1, 'account': '' })
    const first = array(general['outLinkGeneral'])[0]
    const pass = this.pass || (first ? field(first, ['passwd', 'password']) : '')
    for (let start = 1; start <= 19801; start += 200) {
      const data = await this.mobileCall('getOutLinkInfo', { 'account': '', 'linkID': id, 'passwd': pass,
        'caSrt': 1, 'coSrt': 1, 'srtDr': 0, 'bNum': start, 'pCaID': folder || 'root', 'eNum': start + 199 })
      if (!Array.isArray(data['caLst']) && !Array.isArray(data['coLst'])) throw new Error(BAD_LIST)
      const dirs: Json[] = data['caLst'] ? array(data['caLst']) : []
      const files: Json[] = data['coLst'] ? array(data['coLst']) : []
      for (const dir of dirs) result.add(field(dir, ['caID']), field(dir, ['caName']), true, '')
      for (const file of files) {
        result.add(field(file, ['coID']), field(file, ['coName']),
          isSet(file['isdir']) || Number(file['coType']) === 2, field(file, ['coSize']))
      }
      if (dirs.length + files.length < 200) return result.files
    }
    throw new Error(BAD_LIST)
  }

  private async unicom(folder: string): Promise<DriveFile[]> {
    if (folder) throw new Error('浏览联通云盘子目录需要在网页登录')
    const url = this.link.url
    const id = parameter(url, 'shareId') || parameter(url, 'surl')
    if (!id) throw new Error('请使用带分享编号的联通完整链接')
    const client = parameter(url, 'clientId')
    const input: Fields = { 'shareId': id, 'shareCode': this.pass || parameter(url, 'shareCode') }
    const body: Json = { 'clientId': /^\d{10}$/.test(client) ? client : '1001000021', 'secret': true,
      'secretType': 'ClientSecret', 'param': await packShare(JSON.stringify(input), false) }
    const payload: Json = { 'header': await woHeader(), 'body': body }
    const origin = 'https://panservice.mail.wo.cn'
    const res = await this.fetch(origin + '/wohome/dispatcher', { 'Origin': origin,
      'Referer': origin + '/h5/wocloudshare/', 'Content-Type': 'application/json' }, JSON.stringify(payload))
    const rsp = unpack(res['RSP'])
    if (field(res, ['STATUS']) !== '200' || field(rsp, ['RSP_CODE']) !== '0000') throw new Error(NOT_AVAILABLE)
    const value = rsp['DATA']
    const rows = typeof value === 'string' ? JSON.parse(await unpackShare(value, false)) as Object : value
    const result = new Directory()
    for (const row of array(rows)) {
      const type = field(row, ['type'])
      if (type !== '0' && type !== '1') throw new Error(BAD_LIST)
      result.add(field(row, ['id', 'fileId']), field(row, ['name', 'fileName']), type === '0', field(row, ['size', 'fileSize']))
    }
    return result.files
  }

  private async plane(id: string, folder: string): Promise<DriveFile[]> {
    const base = 'https://api.feijipan.com/ws/'
    const headers: Fields = { 'Origin': 'https://www.feijipan.com', 'Referer': 'https://www.feijipan.com/',
      'Accept-Language': 'zh-CN', 'Content-Type': 'application/json' }
    const args: Fields = { 'uuid': '', 'devType': '6', 'devCode': '', 'devModel': 'Chrome',
      'devVersion': '150.0.0.0', 'appVersion': '', 'timestamp': await planeTime(), 'extra': '2' }
    const uuid = field(await this.fetch(buildUrl(base + 'getUuid', args), headers), ['uuid'])
    if (!/^[A-Za-z0-9_-]{8,128}$/.test(uuid)) throw new Error(NOT_AVAILABLE)
    args['uuid'] = uuid
    args['devCode'] = uuid
    args['shareId'] = id
    args['code'] = this.pass
    args['limit'] = '60'
    const result = new Directory()
    for (let page = folder ? 0 : 1; page <= MAX_PAGES; page++) {
      const root = !folder || page === 0
      if (!root) args['folderId'] = folder
      args['offset'] = String(page || 1)
      args['timestamp'] = await planeTime()
      const address = buildUrl(base + (root ? 'recommend/list?type=0' : 'share/list'), args)
      const data = await this.fetch(address, headers, '{}')
      if (Number(data['code']) !== 200 || [-1, 1, 2].includes(Number(data['status']))) throw new Error(NOT_AVAILABLE)
      if (page === 0) continue
      const start = result.files.length
      for (const top of array(data['list'])) {
        for (const row of Array.isArray(top['fileList']) ? array(top['fileList']) : [top]) {
          const type = Number(row['fileType'])
          if (type !== 1 && type !== 2) throw new Error(BAD_LIST)
          const dir = type === 2
          result.add(field(row, [dir ? 'folderId' : 'fileId']), field(row, [dir ? 'folderName' : 'fileName']),
            dir, String(Math.round(Number(row['fileSize']) * 1024)))
        }
      }
      const count = result.files.length - start
      const pages = Number(data['totalPage'])
      if (page > 1 && !count) throw new Error(BAD_LIST)
      if (pages > 0 ? page >= pages : count < 60) return result.files
    }
    throw new Error(BAD_LIST)
  }

  private async baidu(id: string, folder: string): Promise<DriveFile[]> {
    const origin = 'https://pan.baidu.com'
    const referer = origin + '/s/1' + id
    const headers: Fields = { 'Referer': referer }
    const args: Fields = { 'method': 'list', 'shorturl': id, 'num': '100',
      'root': folder === '/' ? '1' : '0', 'dir': folder }
    if (this.pass) {
      const verified = await this.fetch(origin + '/share/verify?surl=' + encodeURIComponent(id), {
        'Referer': referer, 'Content-Type': 'application/x-www-form-urlencoded'
      }, encodeForm({ 'pwd': this.pass, 'vcode': '', 'vcode_str': '' }))
      if (Number(verified['errno']) !== 0) throw new Error(NOT_AVAILABLE)
      const key = decodeURIComponent(field(verified, ['randsk']))
      if (!key || /[\x00-\x1f\x7f]/.test(key)) throw new Error(NOT_AVAILABLE)
      args['sekey'] = key
      headers['Cookie'] = 'BDCLND=' + encodeURIComponent(key)
    }
    const result = new Directory()
    for (let page = 1; page <= MAX_PAGES; page++) {
      args['page'] = page.toString()
      const response = await this.fetch(buildUrl(origin + '/rest/2.0/xpan/share', args), headers)
      if (Number(response['errno']) !== 0) throw new Error(NOT_AVAILABLE)
      const batch = array(response['list'])
      for (const item of batch) {
        const isDir = isSet(item['isdir'])
        const token = field(item, [isDir ? 'path' : 'fs_id'])
        if (isDir && !token.startsWith('/')) throw new Error(BAD_LIST)
        result.add(token, field(item, ['server_filename']), isDir, field(item, ['size']), field(item, ['server_mtime']))
      }
      if (batch.length < 100) return result.files
    }
    throw new Error(BAD_LIST)
  }

  private async lanzou(path: string): Promise<DriveFile[]> {
    const host = hostOf(this.link.url)
    if (!/^(?:[a-z0-9-]+\.)*lanzou(?:s|x|u|i|t|j|w|y|l|e|b|o)?\.com$/.test(host) ||
      !/^\/[a-zA-Z0-9_-]{2,128}\/?$/.test(path)) throw new Error('该蓝奏地址请使用网页打开')
    const origin = 'https://' + host
    const pageUrl = origin + path
    const source = await this.read(pageUrl, { 'Referer': origin + '/' }, '')
    if (/取消分享|文件夹不存在|文件已失效/.test(source)) throw new Error(NOT_AVAILABLE)
    if (!this.pass && /(?:id\s*=\s*["'](?:pwdload|passwddiv)|type\s*=\s*["']password)/i.test(source)) {
      throw new Error('请填写蓝奏分享提取码')
    }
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
    const knownPageSize = /\.length\s*<\s*50\b/.test(source)
    const seen = new Set<string>()
    for (let page = 1; page <= MAX_PAGES; page++) {
      args['pg'] = page.toString()
      if (page > 1) await new Promise<void>((resolve) => setTimeout(resolve, 350))
      const reply = await this.fetch(origin + '/filemoreajax.php', { 'Referer': pageUrl, 'Origin': origin,
        'Content-Type': 'application/x-www-form-urlencoded' }, encodeForm(args))
      const status = Number(reply['zt'])
      if (status === 2) return result.files
      if (status !== 1) throw new Error(NOT_AVAILABLE)
      const rows = array(reply['text'])
      if (!rows.length) return result.files
      const previous = seen.size
      for (const row of rows) {
        const ref = field(row, ['id']).split('?')[0]
        if (!/^[\w-]{1,128}$/.test(ref)) throw new Error(BAD_LIST)
        if (!seen.has(ref)) {
          seen.add(ref)
          result.add(ref, field(row, ['name_all', 'name']), false, sizeLabel(field(row, ['size'])))
        }
      }
      if (seen.size === previous) throw new Error(BAD_LIST)
      if (knownPageSize && rows.length < 50) return result.files
    }
    throw new Error(BAD_LIST)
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
        result.add(field(item, ['FileId']), field(item, ['FileName']), Number(item['Type']) === 1, field(item, ['Size']),
          field(item, ['UpdateAt']))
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
            kind === 'folderList', field(row, ['size', 'fileSize']), field(row, ['lastOpTime', 'createDate']))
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
        result.add(field(item, ['id']), field(item, ['name']), item['kind'] === 'drive#folder', field(item, ['size']),
          field(item, ['modified_time']))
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
