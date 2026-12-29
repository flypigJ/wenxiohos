// Personal web endpoints from lib/data/providers/baidu.dart and pan115.dart.
// Only call after the user explicitly chooses the current sign-in. Never attach
// these credentials to share links or arbitrary download URLs.
import { webview } from '@kit.ArkWeb'
import { rcp } from '@kit.RemoteCommunicationKit'
import { DriveFile, fileTime } from './Files'

type Params = Record<string, string>
type Result = Record<string, Object>
interface FileOp { path: string, newname: string, dest?: string }

function form(input: Params): string {
  return Object.keys(input).map((k: string) => encodeURIComponent(k) + '=' + encodeURIComponent(input[k])).join('&')
}

function value(row: Result, key: string): string {
  const v = row[key]
  return typeof v === 'number' || typeof v === 'string' ? String(v) : ''
}

export class CookieDrive {
  private baidu: boolean
  private cookie: string = ''
  private closed: boolean = false
  private client?: rcp.Session
  private base: string
  private referer: string
  private query: string
  name: string
  used: number = 0
  total: number = 0

  constructor(platform: string) {
    if (platform !== 'baidu' && platform !== 'pan115') throw new Error('不支持的网盘')
    this.baidu = platform === 'baidu'
    this.name = this.baidu ? '百度网盘' : '115 网盘'
    this.base = this.baidu ? 'https://pan.baidu.com/api/' : 'https://webapi.115.com/'
    this.referer = this.baidu ? 'https://pan.baidu.com/disk/main' : 'https://115.com/'
    this.query = this.baidu ? 'channel=chunlei&clienttype=0&app_id=250528&web=1&' : ''
  }

  close(): void {
    this.closed = true
    this.cookie = ''
    try { this.client?.cancel() } catch {}
  }

  private async send(endpoint: string, params: Params, body?: Params): Promise<Result> {
    const session = await webview.WebCookieManager.fetchCookie(this.base)
    if (this.closed || !session || (this.cookie && session !== this.cookie)) throw new Error('登录状态已改变，请重新进入网盘')
    this.cookie = session
    const headers: Params = { 'Cookie': session, 'Referer': this.referer, 'Accept': 'application/json' }
    if (body) headers['Content-Type'] = 'application/x-www-form-urlencoded'
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.client = client
    try {
      const url = this.base + endpoint + '?' + this.query + form(params)
      const response = await client.fetch(new rcp.Request(url, body ? 'POST' : 'GET', headers, body ? form(body) : undefined))
      if (this.closed || response.statusCode !== 200) throw new Error('请求未完成，请回到官网核对')
      const raw = response.toString() ?? ''
      if (raw.length > 8 * 1024 * 1024) throw new Error('目录响应过大')
      const data = JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Result
      if (this.baidu ? value(data, 'errno') !== '0' : data['state'] !== true && data['state'] !== 1) {
        throw new Error('网盘拒绝操作，请在原网页核对授权和文件状态')
      }
      if (this.baidu && body && Array.isArray(data['info'])) {
        const info = data['info'] as Result[]
        if (info.some((row: Result) => value(row, 'errno') !== '0')) throw new Error('部分操作失败，请刷新后核对')
      }
      return data
    } finally { this.client = undefined; client.close() }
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

  async list(parent: string): Promise<DriveFile[]> {
    const out: DriveFile[] = []
    const seen = new Set<string>()
    const limit = this.baidu ? 100 : 500
    const dir = this.baidu && parent === '0' ? '/' : parent
    for (let page = 1; page <= 100; page++) {
      const data = this.baidu ?
        await this.send('list', { 'dir': dir, 'order': 'time', 'desc': '1', 'page': String(page), 'num': '100' }) :
        await this.send('files', { 'cid': dir, 'offset': String(out.length), 'limit': '500', 'asc': '1',
          'o': 'file_name', 'aid': '1', 'show_dir': '1', 'count_folders': '1', 'cur': '1', 'custom_order': '1' })
      if (!this.baidu && value(data, 'cid') && value(data, 'cid') !== dir) throw new Error('网盘返回了其他目录')
      const rows = data[this.baidu ? 'list' : 'data'] as Result[]
      if (!Array.isArray(rows)) throw new Error('目录格式异常')
      for (const row of rows) {
        const file = value(row, 'fid') || value(row, 'file_id')
        const folder = this.baidu ? Number(row['isdir']) === 1 : !file
        const id = this.baidu ? value(row, 'path') : file || value(row, 'cid') || value(row, 'category_id')
        const name = this.baidu ? value(row, 'server_filename') :
          value(row, 'n') || value(row, 'file_name') || value(row, 'category_name')
        if (!id || seen.has(id) || !name || /[\\/\x00-\x1f]/.test(name) || name === '.' || name === '..' ||
          (this.baidu ? id !== (dir === '/' ? '/' : dir + '/') + name : !/^\d+$/.test(id))) {
          throw new Error('目录不完整或已变化，请刷新')
        }
        seen.add(id)
        out.push({ id, name, folder, bytes: Number(row['size'] ?? row['s'] ?? row['file_size']) || 0, download: '',
          modified: fileTime(this.baidu ? value(row, 'server_mtime') : value(row, 'te') || value(row, 't')) })
      }
      const count = Number(data['count'])
      if (this.baidu || !Number.isFinite(count) || count < 0) {
        if (rows.length < limit) return out
      } else if (out.length >= count) return out
      if (!rows.length || out.length >= 10000) break
    }
    throw new Error('目录过大或分页中断，请回到官网核对')
  }

  private async manage(op: string, files: DriveFile[], dest?: string, name?: string): Promise<void> {
    const targets = files.map((file: DriveFile): FileOp => ({ path: file.id, newname: name ?? file.name, dest }))
    const list = op === 'delete' ? JSON.stringify(files.map((file: DriveFile) => file.id)) : JSON.stringify(targets)
    const args: Params = { 'opera': op, 'async': '0', 'onnest': 'fail' }
    if (op === 'delete') args['newVerify'] = '1'
    await this.send('filemanager', args, { 'filelist': list })
  }

  async writeName(parent: string, name: string, file?: DriveFile): Promise<void> {
    if (!this.baidu) {
      if (file) {
        const fields: Params = {}
        fields['files_new_name[' + file.id + ']'] = name
        await this.send('files/batch_rename', {}, fields)
      } else await this.send('files/add', {}, { 'pid': parent, 'cname': name })
    } else if (file) await this.manage('rename', [file], undefined, name)
    else {
      const path = (parent === '0' ? '' : parent) + '/' + name
      const result = await this.send('create', { 'a': 'commit', 'norename': '' },
        { 'path': path, 'isdir': '1', 'size': '0', 'block_list': '[]' })
      if (value(result, 'path') !== path) throw new Error('创建结果未知，请刷新核对')
    }
  }

  private ids(items: DriveFile[]): string {
    const ids = items.map((f: DriveFile) => f.id)
    if (this.baidu || !ids.length || ids.length > 100 || new Set(ids).size !== ids.length ||
      ids.some((id: string) => !/^\d+$/.test(id))) throw new Error('请选择 1 至 100 个不同的 115 文件或目录')
    return ids.join(',')
  }

  async receive(items: DriveFile[], share: string, code: string, destination: string = '0'): Promise<void> {
    if (!/^[a-z0-9]+$/i.test(share) || !/^[a-z0-9]{0,12}$/i.test(code)) throw new Error('分享信息不完整')
    await this.send('share/receive', {}, { 'share_code': share, 'receive_code': code,
      'file_id': this.ids(items), 'cid': destination })
  }

  async share(items: DriveFile[], pass: string, days: number): Promise<string> {
    if (!/^[a-z0-9]{4}$/i.test(pass) || ![1, 7, 30].includes(days)) throw new Error('请检查分享期限和提取码')
    const reply = await this.send('share/send', {}, { 'file_ids': this.ids(items), 'ignore_warn': '1',
      'is_asc': '1', 'order': 'file_name' })
    const code = value((reply['data'] as Result) ?? {}, 'share_code')
    if (!/^[a-z0-9]+$/i.test(code)) throw new Error('未返回分享标识，请在官网核对分享记录')
    try {
      await this.send('share/updateshare', {}, { 'share_code': code, 'share_duration': String(days),
        'receive_code': pass })
    } catch {
      throw new Error('分享已创建，但有效期和提取码未确认。请到 115 官网检查或取消分享。')
    }
    return 'https://115cdn.com/s/' + code + ' 提取码：' + pass
  }

  private indexed(items: DriveFile[]): Params {
    const fields: Params = {}
    items.forEach((file: DriveFile, i: number) => { fields['fid[' + i + ']'] = file.id })
    return fields
  }

  async move(items: DriveFile[], folder: string): Promise<void> {
    if (this.baidu) await this.manage('move', items, folder === '0' ? '/' : folder)
    else {
      const fields = this.indexed(items)
      fields['pid'] = folder
      await this.send('files/move', {}, fields)
    }
  }

  async remove(items: DriveFile[]): Promise<void> {
    if (this.baidu) await this.manage('delete', items)
    else await this.send('rb/delete', {}, this.indexed(items))
  }
}
