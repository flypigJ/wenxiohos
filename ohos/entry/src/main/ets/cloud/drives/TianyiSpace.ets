// Family routes use the account's own short-lived read token, obtained via
// the same logged-in HTTPS exchange as lib/data/providers/tianyi.dart.
import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { Call, Fields, Json, Transport } from './Protocol'

const spaceApp = '600100422'

function spaceSignature(pairs: string[]): string {
  // Existing web protocol checksum, not a file integrity check.
  const digest = hash.createHash('md5')
  digest.update(new util.TextEncoder().encodeInto(pairs.sort().join('&')).buffer as ArrayBuffer)
  return digest.digest().toLowerCase()
}

function spaceValue(body: Json, name: string, maxLength: number): string {
  for (const key of ['errorCode', 'res_code', 'code']) {
    const status = String(body[key] ?? '')
    if (['401', 'UserNotLogin', 'InvalidSessionKey', 'CommonInvalidSessionKey', 'SafeAccessLoginTimeout'].includes(status)) {
      throw new Error('登录已过期，请重新登录')
    }
    if (!['', '0', 'success'].includes(status.toLowerCase())) throw new Error('天翼未开放该账号的家庭空间')
  }
  const value = body[name]
  if (typeof value !== 'string' || !value || value.length > maxLength || !/^[!-~]+$/.test(value) ||
    body['success'] === false) throw new Error('天翼未返回可用的家庭空间授权')
  return value
}

export class TianyiSpace {
  private token: string = ''

  private async authorize(http: Transport): Promise<string> {
    const session = await http.send({ method: 'GET', path: '/api/portal/v2/getUserBriefInfo.action?noCache=' + Date.now(),
      headers: { 'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/' } })
    const key = spaceValue(session, 'sessionKey', 4096)
    const time = String(Date.now())
    const url = '/api/open/oauth2/getAccessTokenBySsKey.action?sessionKey=' + encodeURIComponent(key) + '&noCache=' + time
    const result = await http.send({ method: 'GET', path: url, headers: {
      'AppKey': spaceApp, 'Timestamp': time, 'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/',
      'Signature': spaceSignature(['sessionKey=' + key, 'AppKey=' + spaceApp, 'Timestamp=' + time])
    } })
    return spaceValue(result, 'accessToken', 8192)
  }

  async headers(path: string, http: Transport): Promise<Fields> {
    if (!this.token) this.token = await this.authorize(http)
    const time = String(Date.now())
    const pairs = ['AccessToken=' + this.token, 'Timestamp=' + time]
    const raw = path.split('?')[1] ?? ''
    if (raw) {
      for (const pair of raw.split('&')) pairs.push(decodeURIComponent(pair))
    }
    return { 'AccessToken': this.token, 'Timestamp': time, 'Signature': spaceSignature(pairs),
      'Sign-Type': '1', 'Referer': 'https://cloud.189.cn/web/' }
  }
}
