import { AccountStore } from '../AccountStore'
import { Pan123Listing } from '../Pan123Listing'
import { TianyiSpace } from './TianyiSpace'
import { TianyiProbe } from './TianyiProbe'
import { tianyiMobileAgent, tianyiTokenExpired, tianyiWebAgent } from './Tianyi'
import { util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { Call, Json, Login, Transport, record } from './Protocol'
import { recoverRead } from './ReadRetry'
import { aliyunFastError } from '../../core/Links'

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

// A create may also complete a rapid upload. Release its replay guard only
// for a definite rejection, never for a task/grant mixed with an error.
function onlyRejection(row: Json): boolean {
  for (const key of Object.keys(row)) {
    const value = row[key]
    if (['data', 'map', 'list'].includes(key)) {
      if (value !== null && (typeof value !== 'object' || Object.keys(value).length > 0)) return false
      continue
    }
    if (typeof value === 'object') return false
    if (key === 'success') {
      if (!['false', '0'].includes(String(value))) return false
    } else if (['code', 'error_code', 'errno', 'status'].includes(key)) {
      if (!/^-?[1-9]\d*$/.test(String(value)) || /^2\d\d$/.test(String(value))) return false
    } else if (!['error', 'error_description', 'message', 'msg', 'request_id', 'requestId', 'trace_id',
      'timestamp'].includes(key) || (typeof value !== 'string' && typeof value !== 'number')) return false
  }
  return true
}

function createDenial(platform: string, row: Json, unauthorized: boolean): string {
  const code = String(row['code'])
  const error = String(row['error'])
  const login = unauthorized || code === '401' || String(row['error_code']) === '401' ||
    error === 'unauthenticated' || error === 'invalid_token' ||
    (platform === 'pikpak' && (String(row['error_code']) === '4126' ||
      error === 'invalid_grant' || error === 'invalid_refresh_token')) ||
    (platform === 'ilanzou' && code === '-1') || (['ilanzou', 'feijipan'].includes(platform) && code === '-2')
  const captcha = ['pikpak', 'xunlei'].includes(platform) &&
    ['captcha_required', 'captcha_invalid', 'captcha_token_invalid'].includes(error)
  if (!login && !captcha) return ''
  if (!onlyRejection(row)) return 'receipt'
  return login ? 'upload-login' : 'upload-verification'
}

// Only the dedicated Aliyun download endpoint may be unavailable while
// /v2/file/get still carries an explicit original. A missing file, expired
// session, permission failure or redirect must never start another request.
function aliOriginalUnavailable(raw: string): boolean {
  if (raw.length > 16384) return false
  const text = raw.trim()
  if (!text || /^<(?:!doctype\s+html\b|html(?:\s|>))/i.test(text)) return true
  try {
    const reply = record(JSON.parse(text) as Object)
    const code = reply['code']
    return (code === undefined || typeof code === 'string' &&
      ['', 'NotFound', 'NotFound.Api', 'NotImplemented', 'InvalidResponse'].includes(code)) &&
      Object.keys(reply).every((key: string) => ['code', 'message', 'display_message', 'requestId', 'request_id'].includes(key))
  } catch { return false }
}

// Match only DriveV1.direct's normal single-file GET. In particular no
// list cursor, task query, challenge, signed share or alternate endpoint.
function v1Original(login: Login, call: Call): boolean {
  if (!['xunlei', 'pikpak'].includes(login.platform) || login.cookie || login.verification ||
    call.method !== 'GET' || call.body !== undefined || call.location || call.uploadCreate ||
    call.tianyiCookie !== undefined || call.headers['Authorization'] !== 'Bearer ' + login.access ||
    Object.keys(call.headers).some((key: string) => ['cookie', 'x-captcha-token'].includes(key.toLowerCase()))) return false
  const query = /^\/drive\/v1\/files\/[A-Za-z0-9_-]{1,256}\?([^?]+)$/.exec(call.path)?.[1]
  return query === (login.platform === 'pikpak' ? 'thumbnail_size=SIZE_SMALL' :
    '_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE&with=hdr10&with=subtitle_files&with=task&with=public_share_tag')
}

export class DriveTransport implements Transport {
  private login: Login
  private family?: TianyiSpace
  private skyProbes: Set<TianyiProbe> = new Set()
  private closed: boolean = false
  private client?: rcp.Session
  private waiting: Set<() => void> = new Set()

  constructor(login: Login) { this.login = login }

  private async original(client: rcp.Session, address: string, headers: Record<string, string>): Promise<rcp.Response> {
    const frozen: Record<string, string> = {}
    for (const name of Object.keys(headers)) frozen[name] = headers[name]
    const send = (): Promise<rcp.Response> => client.fetch(new rcp.Request(address, 'GET', frozen))
    let response: rcp.Response | undefined
    let failure: Error | undefined
    try { response = await send() }
    catch (error) {
      if (!(error as BusinessError)?.code) throw error as Error
      failure = error as Error
    }
    if (response && ![408, 425, 500, 502, 503, 504].includes(response.statusCode)) return response
    return recoverRead({
      budget: { attempts: 0, waited: 0, current: (): boolean => AccountStore.valid(this.login) },
      active: (): boolean => !this.closed && this.client === client && frozen['Authorization'] === 'Bearer ' + this.login.access,
      confirm: (): Promise<boolean> => AccountStore.confirm(this.login),
      waiting: this.waiting, send
    }, response, failure)
  }

  async send(call: Call): Promise<Json> {
    const site = sites[this.login.platform]
    if (!site || !/^\/[a-zA-Z0-9_-]/.test(call.path) || /[\r\n\\#]/.test(call.path) ||
      /(^|\/)\.\.(\/|$)/.test(call.path.split('?')[0]) || this.closed) throw new Error('操作已失效')
    if (!await AccountStore.confirm(this.login) || this.closed) throw new Error('登录状态已变更，请重新打开')
    const route = call.path.split('?')[0]
    const profile = route === '/v1/user/me'
    if (profile && (!['pikpak', 'guangya'].includes(this.login.platform) || this.login.cookie ||
      call.path !== route || call.method !== 'GET' || call.body !== undefined || call.location ||
      call.headers['Authorization'] !== 'Bearer ' + this.login.access ||
      Object.keys(call.headers).some((name: string) => name.toLowerCase() === 'cookie'))) {
      throw new Error('本人资料请求无效')
    }
    if (call.tianyiCookie !== undefined) {
      const share = /^share_([1-9]\d{0,31})=[A-Za-z0-9_-]{1,32}$/.exec(call.tianyiCookie)?.[1]
      const save = call.method === 'POST' && route === '/api/open/batch/createBatchTask.action' && !!call.body &&
        call.body.split('&').includes('type=SHARE_SAVE') && call.body.split('&').includes('shareId=' + share)
      const original = /^\/api\/open\/file\/getFileDownloadUrl\.action\?noCache=\d+&fileId=[1-9]\d{0,31}&dt=1&shareId=([1-9]\d{0,31})$/.exec(call.path)
      const video = /^\/api\/portal\/getNewVlcVideoPlayUrl\.action\?noCache=\d+&fileId=[1-9]\d{0,31}&type=4&shareId=([1-9]\d{0,31})(?:&dt=1)?$/.exec(call.path)
      const download = call.method === 'GET' && call.body === undefined && (original?.[1] === share || video?.[1] === share)
      if (this.login.platform !== 'tianyi' || !this.login.cookie || !share || call.location || (!save && !download)) {
        throw new Error('天翼分享授权无效')
      }
    }
    const sky = route.startsWith('/open/family/')
    const h5 = route === '/open/file/getFileDownloadUrl.action'
    if (h5 && (this.login.platform !== 'tianyi' || !this.login.cookie || call.method !== 'GET' ||
      call.body !== undefined || call.location || call.uploadCreate || call.tianyiCookie ||
      !/^\/open\/file\/getFileDownloadUrl\.action\?fileId=[1-9]\d{0,31}(?:&dt=1&shareId=[1-9]\d{0,31})?$/.test(call.path))) {
      throw new Error('天翼下载请求无效')
    }
    const skyRead = this.login.platform === 'tianyi' && call.method === 'GET' &&
      (h5 || route === '/api/open/file/getFileDownloadUrl.action' || route === '/api/portal/getNewVlcVideoPlayUrl.action')
    const mobile = route.startsWith('/orchestration/familyCloud-rebuild/')
    const outlink = route.startsWith('/orchestration/personalCloud-rebuild/')
    if (outlink && (this.login.platform !== 'c139' || !this.login.cookie || call.method !== 'POST' ||
      call.path !== '/orchestration/personalCloud-rebuild/outlink/v1.0/getOutLink' || !call.body ||
      call.headers['Cookie'] !== this.login.access)) throw new Error('移动云盘分享请求无效')
    if (sky && (this.login.platform !== 'tianyi' || !this.login.cookie || call.method !== 'GET' || call.body ||
      !['/open/family/manage/getFamilyList.action', '/open/family/file/listFiles.action',
        '/open/family/file/getFileDownloadUrl.action'].includes(route))) throw new Error('家庭空间请求无效')
    if (mobile && (this.login.platform !== 'c139' || call.method !== 'POST' ||
      !['/orchestration/familyCloud-rebuild/cloudManage/v1.0/queryFamilyCloud',
        '/orchestration/familyCloud-rebuild/content/v1.2/queryContentList',
        '/orchestration/familyCloud-rebuild/content/v1.0/getFileDownLoadURL'].includes(call.path))) {
      throw new Error('家庭空间请求无效')
    }
    let headers = call.headers
    if (sky || h5) {
      // Only the token exchange runs at the web origin. No caller headers or
      // login cookies are sent to the separate open API.
      if (!this.family) this.family = new TianyiSpace()
      headers = await this.family.headers(call.path, this)
      if (!await AccountStore.confirm(this.login) || this.closed) throw new Error('登录状态已变更，请重新打开')
    } else if (this.login.cookie) {
      const current = this.login.access
      if (site[0] === site[1]) headers['Cookie'] = current + (call.tianyiCookie ? '; ' + call.tianyiCookie : '')
    }
    headers['Origin'] = site[1]
    headers['Referer'] = headers['Referer'] || (site[1] + '/')
    headers['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
      '(KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36'
    headers['Accept'] = 'application/json, text/plain, */*'
    if (sky || skyRead) {
      headers['User-Agent'] = h5 ? tianyiMobileAgent : tianyiWebAgent
      headers['Accept'] = 'application/json;charset=UTF-8'
      if (h5) {
        headers['Origin'] = 'https://h5.cloud.189.cn'
        headers['Referer'] = 'https://h5.cloud.189.cn/share.html'
        headers['X-Request-ID'] = util.generateRandomUUID().replace(/-/g, '').toLowerCase()
      }
    }
    if (call.body && !headers['Content-Type']) headers['Content-Type'] = 'application/json;charset=UTF-8'
    if (Object.keys(headers).some((key: string) => /[\r\n]/.test(headers[key]))) throw new Error('登录信息无效')
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 20000 } }
    } })
    this.client = client
    try {
      let origin = sky || h5 ? 'https://api.cloud.189.cn' : mobile || outlink ? 'https://yun.139.com' : site[0]
      if (profile) origin = this.login.platform === 'pikpak' ? 'https://user.mypikpak.com' : 'https://account.guangyapan.com'
      if (this.login.platform === 'aliyun' && call.path === '/v2/user/get') origin = 'https://user.aliyundrive.com'
      if (this.login.platform === 'c139' &&
        ['/user/disk/quota/detail', '/user/disk/getPersonalDiskInfo'].includes(call.path)) {
        origin = 'https://user-njs.yun.139.com'
      }
      call.beforeSend?.()
      const response = v1Original(this.login, call) ? await this.original(client, origin + call.path, headers) :
        await client.fetch(new rcp.Request(origin + call.path, call.method, headers, call.body))
      if (this.closed) throw new Error('已关闭网盘')
      if (!AccountStore.valid(this.login)) throw new Error('登录状态已变更，请重新打开')
      if (call.location && ['feijipan', 'ilanzou'].includes(this.login.platform)) {
        const redirected = [301, 302, 303, 307, 308].includes(response.statusCode)
        if (redirected || response.statusCode >= 200 && response.statusCode < 300) {
          const names = Object.keys(response.headers).filter((key: string) => key.toLowerCase() === 'location')
          if (names.length === 1) {
            const field = response.headers[names[0]]
            const address = Array.isArray(field) && field.length === 1 ? field[0] : field
            if (typeof address === 'string' && address.trim()) return { 'url': address.trim() }
          }
          if (redirected || names.length > 0) throw new Error('网盘返回了无效下载地址')
        }
      }
      const creating = call.uploadCreate === true && call.method === 'POST'
      // The fast-transfer APIs also return HTTP 401 for a revoked share.
      // Only known provider codes qualify. Never surface the response body.
      if (response.statusCode >= 400 && this.login.platform === 'aliyun' && call.method === 'POST' &&
        ['/adrive/v1/share/getShareToken', '/adrive/v1/share/saveFile'].includes(call.path)) {
        const raw = response.toString() ?? ''
        let code = ''
        if (raw.length <= 16384) {
          try {
            const value = record(JSON.parse(raw) as Object)['code']
            if (typeof value === 'string') code = value
          } catch {}
        }
        const message = aliyunFastError(code)
        if (message) throw new Error(message)
      }
      if (response.statusCode === 401) {
        if (creating) {
          const message = response.toString()?.trim() ?? ''
          if (!message) throw new Error('upload-login')
          let body: Json
          if (message.length > 16384) throw new Error('receipt')
          try { body = record(JSON.parse(message) as Object) } catch { throw new Error('receipt') }
          throw new Error(createDenial(this.login.platform, body, true))
        }
        throw new Error('登录已过期，请重新登录')
      }
      if (response.statusCode === 403) throw new Error('网盘拒绝访问，请确认文件权限或完成验证')
      if (response.statusCode === 429 && this.login.platform === 'pan123' && route === '/b/api/file/list/new' &&
        call.method === 'GET' && call.body === undefined) throw Pan123Listing.throttle(response.headers)
      if (response.statusCode === 429) throw new Error('请求过于频繁，请稍后再试')
      // Mobile can return a structured "quota detail unavailable" with
      // HTTP 503. Preserve only this read-specific status for the adapter.
      if (response.statusCode === 503 && this.login.platform === 'c139' && call.method === 'POST' &&
        call.path === '/user/disk/quota/detail' && call.headers['Cookie'] === this.login.access) {
        const body = response.toString() ?? ''
        if (body.length <= 16384) {
          try {
            const refusal = record(JSON.parse(body) as Object)
            if (refusal['code'] === '04000013' && Object.keys(refusal).every((key: string) =>
              ['code', 'message', 'desc', 'requestId'].includes(key))) return { 'code': '04000013' }
          } catch {}
        }
      }
      if (this.login.platform === 'aliyun' && call.method === 'POST' && call.path === '/v2/file/get_download_url' &&
        [404, 405, 501].includes(response.statusCode) && aliOriginalUnavailable(response.toString() ?? '')) return {}
      // The Tianyi web and H5 clients receive FileTooLarge as HTTP 400.
      // An error body can only describe a rejection, never grant a URL.
      const skyErrorBody = skyRead && response.statusCode === 400
      if (!skyErrorBody && (response.statusCode < 200 || response.statusCode >= 300)) {
        throw new Error('网盘拒绝操作，请核对文件状态')
      }
      const raw = response.toString() ?? ''
      if (skyErrorBody && raw.length > 16384) throw new Error('天翼下载请求失败')
      if (!raw.trim() && (response.statusCode === 204 || this.login.platform === 'pikpak')) return {}
      if (raw.length > 8 * 1024 * 1024) throw new Error('网盘响应过大')
      // Do not round integer file identifiers returned as JSON numbers.
      const data = record(JSON.parse(raw.replace(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
        (s: string) => /^\d{16,}$/.test(s) ? '"' + s + '"' : s)) as Object)
      if (skyErrorBody && (data['fileDownloadUrl'] || data['normal'] ||
        !['errorCode', 'res_code', 'code'].some((key: string) => ['FileTooLarge', '401', 'UserNotLogin',
          'InvalidSessionKey', 'CommonInvalidSessionKey', 'SafeAccessLoginTimeout', 'InvalidAccessToken',
          'AccessTokenHasExpired', 'AccessTokenHasExired'].includes(String(data[key]))))) {
        throw new Error('天翼下载请求失败')
      }
      if (h5 && tianyiTokenExpired(data)) this.family = undefined
      if (creating) {
        const denial = createDenial(this.login.platform, data, false)
        if (denial) throw new Error(denial)
      }
      return data
    } finally {
      if (this.client === client) this.client = undefined
      client.close()
    }
  }

  async probeTianyi(url: string, bytes: number): Promise<void> {
    if (this.login.platform !== 'tianyi' || !this.login.cookie || !await AccountStore.confirm(this.login) ||
      this.closed) throw new Error('登录状态已变更，请重新打开')
    const probe = new TianyiProbe()
    this.skyProbes.add(probe)
    try {
      await probe.check(url, bytes)
      if (this.closed || !AccountStore.valid(this.login)) throw new Error('登录状态已变更，请重新打开')
    } finally { this.skyProbes.delete(probe) }
  }

  close(): void {
    this.closed = true
    this.waiting.forEach((resume: () => void) => resume())
    this.family = undefined
    this.skyProbes.forEach((probe: TianyiProbe) => probe.cancel())
    this.skyProbes.clear()
    try { this.client?.cancel() } catch {}
  }
}
