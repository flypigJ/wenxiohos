// Port of the anonymous browse flows in lib/data/providers. No account cookies are exported from ArkWeb.
import { ExtraShares, canList } from './ExtraShares'
import { http } from '@kit.NetworkKit'
import { Link, hostOf } from '../core/Links'
import { DriveFile, githubRoute } from './Files'

interface HubItem {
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
  shareId: string = ""
  parent: string = ""
  grant(): string { return this.token }
  private home: string = ''
  private request?: http.HttpRequest
  private disposed: boolean = false
  constructor(link: Link) { this.link = link }
  cancel(): void {
    this.extra?.cancel()
    this.disposed = true
    this.request?.destroy()
    this.request = undefined
  }
  private async read(url: string, headers: Record<string, string>, body: string = ''): Promise<string> {
    if (this.disposed) throw new Error('已停止')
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
        bytes: item.size || 0, download: hostOf(download) ? download : '' })
    }
    return out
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
          grant: f.share_fid_token, folder: f.dir === true || f.dir === 1 || f.isdir === 1, download: '' })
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
          download: hostOf(url) && url.startsWith('https://') ? url : '' })
      }
      marker = result.next_marker
      if (!marker) return out
      if (seen.has(marker)) break
      seen.add(marker)
    }
    throw new Error('分页异常，请在网页中继续')
  }
}
