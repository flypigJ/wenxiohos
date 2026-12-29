import { webview } from '@kit.ArkWeb'

// The only cookie endpoints that native adapters may request. Do not key by
// host suffix: a share page and another API on the same domain are different.
export interface SessionCheck {
  origin: string
  names: string[]
  extra: string[]
  domain: string
  web: string
}

const checks: Record<string, SessionCheck> = {
  'quark': { origin: 'https://drive-pc.quark.cn/1/clouddrive/', names: ['__pus', '__puus'],
    domain: 'quark.cn', web: 'https://pan.quark.cn', extra: ['__pugs', '__puuid'] },
  'uc': { origin: 'https://pc-api.uc.cn/1/clouddrive/', names: ['__pus', '__puus'],
    domain: 'uc.cn', web: 'https://drive.uc.cn', extra: ['__pugs', '__puuid'] },
  'pan115': { origin: 'https://webapi.115.com/', names: ['UID', 'CID', 'SEID'],
    domain: '115.com', web: 'https://115.com', extra: ['KID'] },
  'ctfile': { origin: 'https://api.ctfile.com/v4/', names: ['ctfile_session'],
    domain: 'ctfile.com', web: 'https://my.ctfile.com', extra: [] },
  'lanzou': { origin: 'https://pc.woozooo.com/', names: ['ylogin', 'phpdisk_info'],
    domain: 'woozooo.com', web: 'https://pc.woozooo.com', extra: [] },
  'baidu': { origin: 'https://pan.baidu.com/api/', names: ['BDUSS'],
    domain: 'baidu.com', web: 'https://pan.baidu.com', extra: ['STOKEN', 'BDUSS_BFESS', 'STOKEN_BFESS', 'BAIDUID', 'BAIDUID_BFESS'] }
}

const pageCookies: Record<string, SessionCheck> = {
  // Use the actual identity API path so ArkWeb includes /api and /webapp/json
  // cookies. Reading the browser's landing page can select a different account.
  'tianyi': { origin: 'https://cloud.189.cn/api/open/user/getUserInfoForPortal.action', names: [], web: 'https://cloud.189.cn',
    domain: '189.cn', extra: ['COOKIE_LOGIN_USER', 'LOGIN_USER', 'JSESSIONID'] },
  'c139': { origin: 'https://yun.139.com/', names: [], web: 'https://yun.139.com',
    domain: '139.com', extra: ['authorization', 'auth_token', 'ORCHES-I-ACCOUNT-ENCRYPT', 'mcloud-skey', 'skey', 'ud_id'] },
  'weiyun': { origin: 'https://www.weiyun.com/webapp/json/weiyunQdiskClient/DiskUserInfoGet', names: [], web: 'https://www.weiyun.com',
    domain: 'weiyun.com', extra: ['weiyun_qq_openid', 'weiyun_wx_openid', 'p_skey', 'p_uin', 'uin', 'skey',
      'openid', 'access_token', 'wy_appid', 'wyctoken', 'weiyun_qq_token', 'weiyun_wx_token'] }
}

export function checkFor(platform: string): SessionCheck | undefined {
  return Object.keys(checks).includes(platform) ? checks[platform] : undefined
}

function browserScope(platform: string): SessionCheck | undefined {
  return checkFor(platform) ?? (Object.keys(pageCookies).includes(platform) ? pageCookies[platform] : undefined)
}

export function cookieOwner(origin: string): string {
  return Object.keys(checks).find((platform: string) => checks[platform].origin === origin) ?? ''
}

export function accountFields(platform: string, raw: string): string {
  const check = browserScope(platform)
  if (!check || !raw || raw.length > 65536 || /[\x00-\x1f\x7f]/.test(raw)) return ''
  const keys = check.names.concat(check.extra).map((k: string) => k.toLowerCase())
  const seen = new Map<string, string>()
  for (const part of raw.split(';')) {
    const pos = part.indexOf('=')
    if (pos < 1) continue
    const name = part.slice(0, pos).trim().toLowerCase()
    const value = part.slice(pos + 1).trim()
    if (!keys.includes(name) || !value) continue
    if (seen.has(name)) return ''
    seen.set(name, part.trim())
  }
  if (check.names.some((name: string) => !seen.has(name.toLowerCase()))) return ''
  return keys.map((key: string) => seen.get(key) ?? '').filter((pair: string) => !!pair).join('; ')
}

export async function browserCookie(platform: string, isolated: boolean): Promise<string> {
  const check = browserScope(platform)
  if (!check) return ''
  return accountFields(platform, await webview.WebCookieManager.fetchCookie(check.origin, isolated))
}

// Revoke just the legacy provider in the default web context. A stored opt-out
// in AccountStore also prevents fallback to a stale browser cookie or token.
export function forgetWeb(platform: string, origins: string[]): void {
  const check = browserScope(platform)
  if (check) {
    const root = check.origin.split('/').slice(0, 3).join('/')
    const path = check.origin.slice(root.length)
    const routes = new Set<string>(['/', path])
    for (let i = 1; i < path.length; i++) {
      if (path[i] === '/') {
        routes.add(path.slice(0, i))
        routes.add(path.slice(0, i + 1))
      }
    }
    for (const site of new Set<string>([root, check.web])) {
      for (const name of check.names.concat(check.extra)) {
        for (const domain of ['', '; Domain=' + check.domain, '; Domain=' + site.slice(8)]) {
          for (const route of routes) {
            const value = name + '=; Max-Age=0; Path=' + route + domain + '; Secure'
            try { webview.WebCookieManager.configCookieSync(site + route, value, false, true) } catch {}
          }
        }
      }
    }
    origins = origins.concat([root, check.web])
  }
  for (const site of new Set<string>(origins)) {
    try { webview.WebStorage.deleteOrigin(site) } catch {}
  }
}
