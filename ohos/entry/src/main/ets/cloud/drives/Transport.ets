import { AccountStore } from '../AccountStore'
import { rcp } from '@kit.RemoteCommunicationKit'
import { Call, Json, Login, Transport, record } from './Protocol'

const sites: Record<string, string[]> = {
  'xunlei': ['https://api-pan.xunlei.com', 'https://pan.xunlei.com'],
  'pikpak': ['https://api-drive.mypikpak.com', 'https://mypikpak.com'],
  'guangya': ['https://api.guangyapan.com', 'https://www.guangyapan.com'],
  'pan123': ['https://yun.123pan.cn', 'https://yun.123pan.cn'],
  'aliyun': ['https://api.aliyundrive.com', 'https://www.alipan.com'],
  'ilanzou': ['https://apis.ilanzou.com', 'https://www.ilanzou.com'],
  'feijipan': ['https://api.feijipan.com', 'https://www.feijipan.com'],
  'tianyi': ['https://cloud.189.cn', 'https://cloud.189.cn'],
  'weiyun': ['https://www.weiyun.com', 'https://www.weiyun.com'],
  'wopan': ['https://panservice.mail.wo.cn', 'https://panservice.mail.wo.cn'],
  'c139': ['https://personal-kd-njs.yun.139.com', 'https://yun.139.com']
}

export class DriveTransport implements Transport {
  private login: Login
  private closed: boolean = false
  private client?: rcp.Session

  constructor(login: Login) { this.login = login }

  async send(call: Call): Promise<Json> {
    const site = sites[this.login.platform]
    if (!site || !/^\/[a-zA-Z0-9_-]/.test(call.path) || /[\r\n\\#]/.test(call.path) ||
      /(^|\/)\.\.(\/|$)/.test(call.path.split('?')[0]) || this.closed) throw new Error('操作已失效')
    if (!await AccountStore.confirm(this.login) || this.closed) throw new Error('登录状态已变更，请重新打开')
    const headers = call.headers
    if (this.login.cookie) {
      const current = this.login.access
      if (site[0] === site[1]) headers['Cookie'] = current
    }
    headers['Origin'] = site[1]
    headers['Referer'] = headers['Referer'] || (site[1] + '/')
    headers['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
      '(KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36'
    headers['Accept'] = 'application/json, text/plain, */*'
    if (call.body && !headers['Content-Type']) headers['Content-Type'] = 'application/json;charset=UTF-8'
    if (Object.keys(headers).some((key: string) => /[\r\n]/.test(headers[key]))) throw new Error('登录信息无效')
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 20000 } }
    } })
    this.client = client
    try {
      let origin = site[0]
      if (this.login.platform === 'aliyun' && call.path === '/v2/user/get') origin = 'https://user.aliyundrive.com'
      if (this.login.platform === 'c139' &&
        ['/user/disk/quota/detail', '/user/disk/getPersonalDiskInfo'].includes(call.path)) {
        origin = 'https://user-njs.yun.139.com'
      }
      const response = await client.fetch(new rcp.Request(origin + call.path, call.method, headers, call.body))
      if (this.closed) throw new Error('已关闭网盘')
      if (!AccountStore.valid(this.login)) throw new Error('登录状态已变更，请重新打开')
      if (call.location && [301, 302, 303, 307, 308].includes(response.statusCode)) {
        const address = response.headers['location'] ?? response.headers['Location']
        if (typeof address === 'string' && address.startsWith('https://')) return { 'url': address }
        throw new Error('网盘返回了无效下载地址')
      }
      if (response.statusCode === 401) throw new Error('登录已过期，请重新登录')
      if (response.statusCode === 403) throw new Error('网盘拒绝访问，请确认文件权限或完成验证')
      if (response.statusCode === 429) throw new Error('请求过于频繁，请稍后再试')
      if (response.statusCode < 200 || response.statusCode >= 300) throw new Error('网盘拒绝操作，请核对文件状态')
      const raw = response.toString() ?? ''
      if (!raw.trim() && (response.statusCode === 204 || this.login.platform === 'pikpak')) return {}
      if (raw.length > 8 * 1024 * 1024) throw new Error('网盘响应过大')
      // Do not round integer file identifiers returned as JSON numbers.
      return record(JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Object)
    } finally {
      if (this.client === client) this.client = undefined
      client.close()
    }
  }

  close(): void {
    this.closed = true
    try { this.client?.cancel() } catch {}
  }
}
