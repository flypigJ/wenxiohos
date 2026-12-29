// AGPL-3.0-only. Personal-drive operations adapted from lib/data/providers/quark_uc.dart.
// The current app's ArkWeb session stays bound to a single HTTPS API origin.
import { webview } from '@kit.ArkWeb'
import { rcp } from '@kit.RemoteCommunicationKit'
import { DriveFile } from './Files'
import { hostOf } from '../core/Links'

interface CloudRow {
  fid: string
  file_name: string
  dir: boolean | number
  isdir: number
  size: number
  download_url?: string
  url?: string
}
interface Result {
  status?: number
  task_status?: number
  task_id?: string
  finished_at?: number
  finish?: boolean
  list?: CloudRow[]
  fid?: string
  nickname?: string
  use_capacity?: number
  total_capacity?: number
  share_id?: string
  share_url?: string
  passcode?: string
}
interface Envelope {
  status?: number
  code?: number
  data: Result
}
interface Mutation {
  fid?: string
  file_name?: string
  pdir_fid?: string
  dir_path?: string
  dir_init_lock?: boolean
  fids?: string[]
  filelist?: string[]
  exclude_fids?: string[]
  action_type?: number
  to_pdir_fid?: string
  fid_list?: string[]
  expired_type?: number
  title?: string
  url_type?: number
  public_search?: number
  support_error_code?: string[]
  share_id?: string
  passcode?: string
  pwd_id?: string
  stoken?: string
  fid_token_list?: string[]
  scene?: string
}

export class Personal {
  private readonly quark: boolean
  private readonly base: string
  private readonly origin: string
  private readonly query: string
  private closed: boolean = false
  private client?: rcp.Session
  private session: string = ''
  name: string = ''
  used: number = 0
  total: number = 0

  constructor(platform: string) {
    if (platform !== 'quark' && platform !== 'uc') throw new Error('未接入该网盘')
    this.quark = platform === 'quark'
    this.base = this.quark ? 'https://drive-pc.quark.cn/1/clouddrive/' : 'https://pc-api.uc.cn/1/clouddrive/'
    this.origin = this.quark ? 'https://pan.quark.cn' : 'https://drive.uc.cn'
    this.query = this.quark ? '?pr=ucpro&fr=pc' : '?pr=UCBrowser&fr=pc'
  }

  close(): void {
    this.closed = true
    this.session = ''
    try { this.client?.cancel() } catch {}
  }

  private async send(path: string, more: string = '', body?: Mutation): Promise<Result> {
    if (this.closed) throw new Error('操作已取消')
    const cookie = await webview.WebCookieManager.fetchCookie(this.base)
    if (!cookie || this.closed) throw new Error('请先在该网盘的官方网页登录')
    if (this.session && this.session !== cookie) throw new Error('登录状态已变更，请重新打开网盘')
    this.session = cookie
    const address = this.base + path + this.query + more
    const headers: Record<string, string> = { 'Origin': this.origin, 'Referer': this.origin + '/',
      'Content-Type': 'application/json;charset=UTF-8', 'Cookie': cookie }
    const session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 18000 } }
    } })
    this.client = session
    let raw = ''
    try {
      const response = await session.fetch(new rcp.Request(address, body ? 'POST' : 'GET', headers,
        body ? JSON.stringify(body) : undefined))
      if (response.statusCode === 200) raw = response.toString() ?? ''
    } catch {
      throw new Error('连接网盘失败，请检查操作结果后再试')
    } finally {
      this.client = undefined
      session.close()
    }
    if (this.closed) throw new Error('操作已取消')
    if (!raw || raw.length > 8 * 1024 * 1024) throw new Error('网盘未返回有效信息，请重新登录')
    const response = JSON.parse(raw) as Envelope
    if ((response.status ?? (response.code === 0 ? 200 : 0)) !== 200) throw new Error('网盘拒绝了请求，请检查登录状态和账号权限')
    return response.data ?? {}
  }

  async connect(): Promise<void> {
    const member = await this.send('member', '&fetch_subscribe=true&_ch=home')
    this.name = member.nickname ?? ''
    this.used = Number(member.use_capacity) || 0
    this.total = Number(member.total_capacity) || 0
  }

  async list(parent: string): Promise<DriveFile[]> {
    const files: DriveFile[] = []
    const ids = new Set<string>()
    const count = this.quark ? 100 : 50
    for (let page = 1; page <= 100; page++) {
      const data = await this.send('file/sort', '&pdir_fid=' + encodeURIComponent(parent || '0') +
        '&_page=' + page + '&_size=' + count + '&_fetch_total=1&_sort=file_type%3Aasc%2Cupdated_at%3Adesc')
      if (!Array.isArray(data.list)) throw new Error('无法读取网盘目录')
      const before = ids.size
      for (const row of data.list) {
        if (!row.fid || ids.has(row.fid)) continue
        ids.add(row.fid)
        files.push({ name: row.file_name, id: row.fid, bytes: row.size || 0, download: '',
          folder: row.dir === true || row.dir === 1 || row.isdir === 1 })
      }
      if (data.list.length < count || before === ids.size) return files
    }
    throw new Error('目录文件数超限，请使用网页')
  }

  private async finish(result: Result): Promise<Result> {
    if (result.finish || !result.task_id) return result
    for (let i = 0; i < 20; i++) {
      await new Promise<void>((resolve) => setTimeout(resolve, 750))
      const info = await this.send('task', '&task_id=' + encodeURIComponent(result.task_id) + '&retry_index=0')
      if ([3, 4].includes(info.status ?? 0) || [3, 4].includes(info.task_status ?? 0)) throw new Error('网盘操作失败')
      if (info.status === 2 || info.task_status === 2 || (info.finished_at ?? 0) > 0) return info
    }
    throw new Error('网盘仍在处理，请稍后刷新，勿重复提交')
  }

  async writeName(parent: string, name: string, target?: DriveFile): Promise<void> {
    name = name.trim()
    if (!name || /[\/\\\x00-\x1f]/.test(name) || name === '.' || name === '..') throw new Error('文件名无效')
    if (target) {
      await this.finish(await this.send('file/rename', '', { fid: target.id, file_name: name }))
    } else {
      const result = await this.send('file', '', { pdir_fid: parent || '0', file_name: name, dir_path: '', dir_init_lock: false })
      if (!result.fid) throw new Error('创建结果未知，请刷新目录确认')
    }
  }

  async move(item: DriveFile, folder: string): Promise<void> {
    if (item.folder) throw new Error('请在网页中移动文件夹')
    await this.finish(await this.send('file/move', '', { action_type: 1, to_pdir_fid: folder || '0',
      filelist: [item.id], exclude_fids: [] }))
  }

  async remove(item: DriveFile): Promise<void> {
    await this.finish(await this.send('file/delete', '', { action_type: 2, filelist: [item.id], exclude_fids: [] }))
  }

  async save(item: DriveFile, grant: string, share: string, parent: string): Promise<void> {
    if (!item.grant || !grant || !share) throw new Error('转存凭据缺失，请重新打开分享')
    const result = await this.send('share/sharepage/save', '', { pwd_id: share, stoken: grant, pdir_fid: parent,
      to_pdir_fid: '0', fid_list: [item.id], fid_token_list: [item.grant], scene: 'link' })
    if (!result.task_id) throw new Error('未收到任务号，请回到网盘核对')
    await this.finish(result)
  }

  async direct(item: DriveFile): Promise<string> {
    const data = await this.send('file/download', '&sys=win32&ve=' + (this.quark ? '3.23.2' : '1.6.1'), { fids: [item.id] })
    const rows = (Array.isArray(data) ? data : [data]) as CloudRow[]
    const row = rows.find((entry: CloudRow) => entry.fid === item.id) ?? (rows.length === 1 && !rows[0].fid ? rows[0] : undefined)
    const url = row?.download_url || row?.url || ''
    if (!url.startsWith('https://') || !hostOf(url)) throw new Error('网盘未返回可用的 HTTPS 直链')
    return url
  }

  async share(item: DriveFile, pass: string): Promise<string> {
    if (!/^[a-z0-9]{4}$/i.test(pass)) throw new Error('提取码需为四位字母或数字')
    const op: Mutation = { fid_list: [item.id], title: item.name, expired_type: 3, url_type: 2, passcode: pass }
    if (this.quark) op.support_error_code = ['41060']
    else op.public_search = 0
    const task = await this.finish(await this.send('share', '', op))
    if (!task.share_id) throw new Error('没有返回分享编号，请在网页中核对')
    const info = await this.send('share/password', '', { share_id: task.share_id })
    const link = info.share_url || this.origin + '/s/' + task.share_id
    if (!link.startsWith(this.origin + '/') || hostOf(link) !== hostOf(this.origin)) throw new Error('分享域名异常')
    return link + ' 提取码：' + (info.passcode || pass)
  }
}
