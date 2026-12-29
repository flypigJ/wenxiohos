// Browse anonymously. A download tap can use the provider's current ArkWeb session.
import { ExtraShares, canList } from './ExtraShares'
import { webview } from '@kit.ArkWeb'
import { rcp } from '@kit.RemoteCommunicationKit'
import { http } from '@kit.NetworkKit'
import { Link, hostOf } from '../core/Links'
import { DriveFile, githubRoute, fileTime } from './Files'

interface HubItem {
  updated_at?: string
  type?: string
  name: string
  path: string
  size: number
  download_url?: string
  browser_download_url?: string
}
interface Release {
  assets: HubItem[]
}
interface QuarkFile {
  updated_at?: number
  mtime?: number
  share_fid_token?: string
  fid: string
  file_name: string
  fname: string
  dir: number | boolean
  isdir: number
  size: number
  fsize: number
}
interface QuarkList { list: QuarkFile[] }
interface QuarkData {
  stoken: string
  first_fid: string
  list: QuarkFile[]
  detail_info?: QuarkList
}
interface QuarkResponse { data: QuarkData }
interface AliFile {
  updated_at?: string
  file_id: string
  name: string
  size: number
  type: string
  url?: string
}
interface AliList {
  items: AliFile[]
  next_marker: string
  share_token: string
}
interface AliRequest {
  share_id: string
  share_pwd?: string
  parent_file_id?: string
  limit?: number
  order_by?: string
  order_direction?: string
  marker?: string
  fields?: string
}
interface ShareDownload {
  url: string
  headers: Record<string, string>
}
interface GuestRequest {
  fids: string[]
  fids_token: string[]
  pwd_id: string
  stoken: string
  speedup_session?: string
  token?: string
}
interface GuestFile { fid: string, size: number, download_url: string }
interface GuestResponse { data: GuestFile[], code?: number, status?: number }

interface QuarkRequest {
  pwd_id: string
  passcode: string
  support_visit_limit_private_share?: boolean
  share_for_transfer?: boolean
}

export class ShareSession {
  private extra?: ExtraShares
  private link: Link
  private token: string = ''
  private identity: string = ''
  loginRequired: boolean = false
  private shareClient?: rcp.Session
  private sessionCookies: Map<string, string> = new Map<string, string>()
  shareId: string = ""
  parent: string = ""
  grant(): string { return this.token }
  private home: string = ''
  private request?: http.HttpRequest
  private disposed: boolean = false
  constructor(link: Link) { this.link = link }
  // Directory scans must not change the parent used for a later save.
  fork(): ShareSession {
    const copy = new ShareSession(this.link)
    copy.token = this.token
    this.sessionCookies.forEach((v: string, k: string) => copy.sessionCookies.set(k, v))
    copy.shareId = this.shareId
    copy.home = this.home
    return copy
  }
  cancel(): void {
    this.extra?.cancel()
    this.disposed = true
    this.sessionCookies.clear()
    this.identity = ''
    try { this.shareClient?.cancel() } catch {}
    this.request?.destroy()
    this.request = undefined
  }
  private cookieHeader(): string {
    const parts: string[] = []
    this.sessionCookies.forEach((value: string, key: string) => { parts.push(key + '=' + value) })
    return parts.join('; ')
  }

  // Resolve only for a user-selected share file or directory.
  // Start with fresh share grants and recheck the original selection before enqueue.
  private async loginPair(optional: boolean = false): Promise<string> {
    if (this.link.platform !== 'quark' && this.link.platform !== 'uc') throw new Error('该网盘不支持账号直下')
    const base = this.link.platform === 'quark' ? 'https://drive-pc.quark.cn/' : 'https://pc-api.uc.cn/'
    const raw = await webview.WebCookieManager.fetchCookie(base + '1/clouddrive/')
    if (this.disposed) throw new Error('已停止')
    const pus = /(?:^|;\s*)__pus=([^;\s]+)/.exec(raw)?.[1] ?? ''
    const puus = /(?:^|;\s*)__puus=([^;\s]+)/.exec(raw)?.[1] ?? ''
    if (optional && (!pus || !puus)) return ''
    if (!pus || !puus) throw new Error('请先在网盘官网登录后再试')
    return pus + ';' + puus
  }

  async prepareDownload(parent: string, selected: DriveFile[], afterLogin: boolean): Promise<DriveFile[]> {
    if (this.disposed) throw new Error('已停止')
    if (this.link.platform !== 'quark' && this.link.platform !== 'uc') return selected
    const current = await this.loginPair(!afterLogin)
    if (!current) return selected
    // A guest token and its per-file grants cannot be reused as account grants.
    this.token = ''
    this.sessionCookies.clear()
    return this.reloadForAccount(parent, selected, current)
  }

  private async reloadForAccount(parent: string, selected: DriveFile[], current: string): Promise<DriveFile[]> {
    if (this.token || this.identity || this.disposed) throw new Error('请重新打开分享')
    this.identity = current
    const pair = this.identity.split(';')
    this.sessionCookies.set('__pus', pair[0])
    this.sessionCookies.set('__puus', pair[1])
    const refreshed = await this.list(parent)
    return selected.map((original: DriveFile) => {
      const found = refreshed.filter((f: DriveFile) => f.id === original.id && f.folder === original.folder)
      if (found.length !== 1 || found[0].bytes !== original.bytes || found[0].name !== original.name) {
        throw new Error('分享内容已变化，请刷新目录后重新选择')
      }
      return found[0]
    })
  }

  private async checkLogin(): Promise<void> {
    if (this.identity && await this.loginPair() !== this.identity) throw new Error('登录状态已变更，请重新打开分享')
  }

  // Requests with share credentials must never be redirected.
  private async shareRequest(url: string, headers: Record<string, string>, body: string): Promise<string> {
    const base = this.link.platform === 'quark' ? 'https://drive-pc.quark.cn/' : 'https://pc-api.uc.cn/'
    if (!url.startsWith(base)) throw new Error('网盘服务地址不匹配')
    await this.checkLogin()
    if (this.disposed) throw new Error('已停止')
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 9000, transferMs: 18000 } }
    } })
    this.shareClient = client
    try {
      const sent: Record<string, string> = {}
      for (const key of Object.keys(headers)) sent[key] = headers[key]
      if (this.sessionCookies.size) sent['Cookie'] = this.cookieHeader()
      const req = new rcp.Request(url, body ? 'POST' : 'GET', sent, body || undefined)
      const response = await client.fetch(req)
      if (this.disposed) throw new Error('已停止')
      if (response.statusCode === 401 || response.statusCode === 403) {
        this.loginRequired = response.statusCode === 401 || !this.identity
        throw new Error(this.identity ? '当前账号没有下载权限，请核对登录或在原网页下载' : '游客无法直接下载此文件，请登录后直下')
      }
      if (response.statusCode === 429) throw new Error('请求过于频繁，请稍后重试')
      if (response.statusCode !== 200) throw new Error('网盘拒绝请求，状态码 ' + response.statusCode)
      for (const cookie of response.cookies ?? []) {
        if (['__pus', '__puus', '__pugs'].includes(cookie.name)) {
          if (!cookie.value || cookie.maxAge === 0) this.sessionCookies.delete(cookie.name)
          else if (/^[!-~]{1,4096}$/.test(cookie.value) && !cookie.value.includes(';')) {
            this.sessionCookies.set(cookie.name, cookie.value)
          }
        }
      }
      const text = response.toString() ?? ''
      if (text.length > 8 * 1024 * 1024) throw new Error('目录响应过大')
      return text
    } finally {
      this.shareClient = undefined
      client.close()
    }
  }

  private async read(url: string, headers: Record<string, string>, body: string = ''): Promise<string> {
    if (this.disposed) throw new Error('已停止')
    if (this.link.platform === 'quark' || this.link.platform === 'uc') return this.shareRequest(url, headers, body)
    const client = http.createHttp()
    this.request = client
    try {
      const result = await client.request(url, {
        method: body.length > 0 ? http.RequestMethod.POST : http.RequestMethod.GET, header: headers,
        extraData: body.length > 0 ? body : undefined, expectDataType: http.HttpDataType.STRING,
        usingCache: false, connectTimeout: 9000, readTimeout: 18000, maxLimit: 8 * 1024 * 1024
      })
      if (result.responseCode !== 200) throw new Error('服务返回 HTTP ' + result.responseCode)
      return result.result as string
    } finally {
      if (this.request === client) {
        this.request = undefined
        client.destroy()
      }
    }
  }
  async list(folder: string): Promise<DriveFile[]> {
    if (this.disposed) throw new Error('已停止')
    if (canList(this.link.platform)) {
      if (this.link.platform === 'pan115') {
        this.shareId = /\/s\/([a-z0-9]+)(?:[/?#]|$)/i.exec(this.link.url)?.[1] ?? ''
      }
      this.extra = new ExtraShares(this.link)
      return this.extra.list(folder)
    }
    if (this.link.platform === 'github') return this.github(folder)
    const share = /\/s\/([a-z0-9_-]+)/i.exec(this.link.url)
    if (!share) throw new Error('此地址需在网盘网页中打开')
    if (this.link.platform === 'aliyun') return this.ali(share[1], folder)
    if (this.link.platform === 'quark' || this.link.platform === 'uc') return this.quark(share[1], folder)
    throw new Error('请使用网盘网页打开')
  }
  private async github(dir: string): Promise<DriveFile[]> {
    const route = githubRoute(this.link.url)
    const folder = (dir || route.root).split('/').map((part: string) => encodeURIComponent(part)).join('/')
    const url = route.release ? route.base + '/releases/' + route.root :
      route.base + '/contents/' + folder + (route.ref ? '?ref=' + encodeURIComponent(route.ref) : '')
    const result = await this.read(url, { 'User-Agent': 'WenxiOHOS', 'Accept': 'application/vnd.github+json' })
    let items: HubItem[] = []
    if (route.release) items = (JSON.parse(result) as Release).assets
    else if (result.trim().startsWith('[')) items = JSON.parse(result) as HubItem[]
    else items.push(JSON.parse(result) as HubItem)
    const out: DriveFile[] = []
    for (const item of items) {
      const download = item.browser_download_url || item.download_url || ''
      out.push({ name: item.name, id: item.path || item.name, folder: item.type === 'dir',
        bytes: item.size || 0, modified: fileTime(item.updated_at), download: hostOf(download) ? download : '' })
    }
    return out
  }
  // Resolving a download never calls a save API.
  async direct(file: DriveFile): Promise<ShareDownload> {
    const q = this.link.platform === 'quark'
    if ((!q && this.link.platform !== 'uc') || file.folder || !file.id || !file.grant || !this.shareId || !this.token) {
      throw new Error('缺少分享凭据，请刷新目录')
    }
    const host = q ? 'drive-pc.quark.cn' : 'pc-api.uc.cn'
    const origin = q ? 'https://pan.quark.cn' : 'https://drive.uc.cn'
    const query = q ? 'pr=ucpro&fr=pc&sys=win32&ve=6.9.7.761' : 'pr=UCBrowser&fr=pc&sys=win32&ve=1.8.8'
    const body: GuestRequest = { fids: [file.id], fids_token: [file.grant], pwd_id: this.shareId, stoken: this.token }
    if (q) {
      body.speedup_session = ''
      body.token = ''
    }
    const agent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
      (q ? 'Chrome/130.0.0.0 Safari/537.36 QuarkPC/6.9.7.761 QuarkCloudDrivePC/6.9.7.761 quark-cloud-drive/2.5.40' :
        'uc-cloud-drive/1.8.8 Chrome/100.0.4896.160 Electron/18.3.5.16-b62cf9c50d Safari/537.36 Channel/ucpan_other_ch')
    const headers: Record<string, string> = { 'User-Agent': agent, 'Referer': origin + '/' }
    if (!q) headers['Sec-Ch-Ua'] = '"Not=A?Brand";v="99", "Chromium";v="100", "Google Chrome";v="100"'
    const requestHeaders: Record<string, string> = { 'Content-Type': 'application/json;charset=UTF-8', 'Origin': origin }
    for (const key of Object.keys(headers)) requestHeaders[key] = headers[key]
    const raw = await this.read('https://' + host + '/1/clouddrive/file/download?' + query, requestHeaders, JSON.stringify(body))
    const reply = JSON.parse(raw) as GuestResponse
    if ((reply.code ?? 0) !== 0 || (reply.status ?? 200) !== 200 || !Array.isArray(reply.data) || reply.data.length !== 1) {
      const code = Number(reply.code ?? reply.status)
      this.loginRequired = code === 401 || reply.status === 401 || (!this.identity && (code === 403 || reply.status === 403))
      const suffix = Number.isInteger(code) ? '，错误码 ' + code : ''
      throw new Error((this.identity ? '当前账号未获得下载地址' : '网盘未提供游客直链') + suffix)
    }
    const row = reply.data[0]
    const url = row.download_url || ''
    if (row.fid !== file.id || (file.bytes > 0 && Number(row.size) !== file.bytes) ||
      !/^https:\/\/[a-z0-9.-]+(?::443)?\//i.test(url) || !hostOf(url).endsWith(q ? '.quark.cn' : '.uc.cn')) {
      throw new Error('下载地址或文件信息不匹配，请刷新后重试')
    }
    await this.checkLogin()
    if (this.sessionCookies.size) headers['Cookie'] = this.cookieHeader()
    return { url, headers }
  }

  private async quark(id: string, folder: string): Promise<DriveFile[]> {
    const q = this.link.platform === 'quark'
    const base = (q ? 'https://drive-pc.quark.cn' : 'https://pc-api.uc.cn') + '/1/clouddrive/'
    const query = '?pr=' + (q ? 'ucpro' : 'UCBrowser') + '&fr=pc'
    const origin = q ? 'https://pan.quark.cn' : 'https://drive.uc.cn'
    const headers: Record<string, string> = { 'Content-Type': 'application/json;charset=UTF-8',
      'Origin': origin, 'Referer': origin + '/', 'User-Agent': 'Mozilla/5.0 AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36' }
    if (!this.token) {
      const req: QuarkRequest = { pwd_id: id, passcode: this.link.code }
      if (q) req.support_visit_limit_private_share = true
      else req.share_for_transfer = true
      const raw = await this.read(base + 'share/sharepage/token' + query, headers, JSON.stringify(req))
      const auth = (JSON.parse(raw) as QuarkResponse).data
      if (!auth?.stoken) throw new Error('分享不可用或需要登录，请核对提取码')
      this.token = auth.stoken
      this.home = auth.first_fid || (q ? '' : '0')
    }
    if (!q) {
      headers['Origin'] = 'https://fast.uc.cn'
      headers['Referer'] = 'https://fast.uc.cn/'
    }
    this.shareId = id
    this.parent = folder || this.home
    const limit = q ? 100 : 50
    const url = base + (q ? 'share/sharepage/detail' : 'transfer_share/detail') + query +
      '&pwd_id=' + id + '&stoken=' + encodeURIComponent(this.token) + '&pdir_fid=' + encodeURIComponent(folder || this.home) +
      (q ? '&ver=2&_sort=file_type%3Aasc%2Cfile_name%3Aasc' : '&entry=ft&fetch_file_list=1&passcode=&_fetch_task=1&_fetch_share=1') +
      '&_fetch_total=1&_size=' + limit + '&_page='
    const out: DriveFile[] = []
    const seen = new Set<string>()
    for (let page = 1; page <= 100; page++) {
      const data = (JSON.parse(await this.read(url + page, headers)) as QuarkResponse).data
      const entries = data?.list ?? data?.detail_info?.list
      if (!Array.isArray(entries)) throw new Error('网盘未返回目录，请通过网页核对分享状态')
      const count = out.length
      for (const f of entries) {
        if (!f.fid || seen.has(f.fid)) continue
        seen.add(f.fid)
        out.push({ id: f.fid, name: f.file_name || f.fname, bytes: f.size || f.fsize || 0,
          modified: fileTime(f.updated_at ?? f.mtime), grant: f.share_fid_token,
          folder: f.dir === true || f.dir === 1 || f.isdir === 1, download: '' })
      }
      if (entries.length < limit || count === out.length) return out
    }
    throw new Error('目录过大，请在网页中继续')
  }
  private async ali(id: string, folder: string): Promise<DriveFile[]> {
    const base = 'https://api.aliyundrive.com/'
    const headers: Record<string, string> = { 'Content-Type': 'application/json', 'Referer': 'https://www.alipan.com/' }
    if (!this.token) {
      const req: AliRequest = { share_id: id, share_pwd: this.link.code }
      const raw = await this.read(base + 'v2/share_link/get_share_token', headers, JSON.stringify(req))
      this.token = (JSON.parse(raw) as AliList).share_token
      if (!this.token) throw new Error('请核对分享链接和提取码')
    }
    headers['x-share-token'] = this.token
    const out: DriveFile[] = []
    const seen = new Set<string>()
    let marker = ''
    for (let page = 0; page < 100; page++) {
      const req: AliRequest = { share_id: id, parent_file_id: folder || 'root', limit: 200,
        marker, fields: '*', order_by: 'name', order_direction: 'ASC' }
      const raw = await this.read(base + 'adrive/v2/file/list_by_share', headers, JSON.stringify(req))
      const result = JSON.parse(raw) as AliList
      if (!Array.isArray(result.items)) throw new Error('目录不可用，请在网页中打开')
      for (const f of result.items) {
        const url = f.url ?? ''
        out.push({ id: f.file_id, name: f.name, folder: f.type === 'folder', bytes: f.size || 0,
          modified: fileTime(f.updated_at), download: hostOf(url) && url.startsWith('https://') ? url : '' })
      }
      marker = result.next_marker
      if (!marker) return out
      if (seen.has(marker)) break
      seen.add(marker)
    }
    throw new Error('分页异常，请在网页中继续')
  }
}
