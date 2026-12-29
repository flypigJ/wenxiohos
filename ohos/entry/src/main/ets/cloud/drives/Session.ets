import { webview } from '@kit.ArkWeb'
import { accountFields } from '../AccountCookies'
import { Login, Json, field, record } from './Protocol'

// Only the dedicated, user-opened sign-in view may supply a session. Do not
// evaluate a script on a pasted link or read an unrelated origin's storage.
interface LoginPage {
  start: string
  sites: string[]
  client?: string
  cookie?: string
}

const pages: Record<string, LoginPage> = {
  'xunlei': { start: 'https://pan.xunlei.com/', sites: ['https://pan.xunlei.com'], client: 'Xqp0kJBXWhwaTpB6' },
  'pikpak': { start: 'https://mypikpak.com/drive/all', sites: ['https://mypikpak.com', 'https://www.mypikpak.com'],
    client: 'YUMx5nI8ZU8Ap8pm' },
  'pan123': { start: 'https://yun.123pan.cn/', sites: ['https://yun.123pan.cn'] },
  'guangya': { start: 'https://www.guangyapan.com/#/oauth/login', sites: ['https://www.guangyapan.com'],
    client: 'aMe-8VSlkrbQXpUR' },
  'aliyun': { start: 'https://www.alipan.com/drive/', sites: ['https://www.alipan.com'] },
  'ilanzou': { start: 'https://www.ilanzou.com/#/login', sites: ['https://www.ilanzou.com', 'https://ilanzou.com'] },
  'feijipan': { start: 'https://www.feijipan.com/console/files/0', sites: ['https://www.feijipan.com', 'https://feijipan.com'] },
  'wopan': { start: 'https://panservice.mail.wo.cn/h5/wocloud_ai/login',
    sites: ['https://panservice.mail.wo.cn', 'https://pan.wo.cn'] },
  'c139': { start: 'https://yun.139.com/w/', sites: ['https://yun.139.com'], cookie: 'https://yun.139.com/' },
  'tianyi': { start: 'https://cloud.189.cn/web/login.html', sites: ['https://cloud.189.cn'],
    cookie: 'https://cloud.189.cn/' },
  'weiyun': { start: 'https://www.weiyun.com/disk', sites: ['https://www.weiyun.com'], cookie: 'https://www.weiyun.com/' }
}

export function loginUrl(platform: string, original: string): string {
  if (platform === 'ctfile') return 'https://my.ctfile.com/login'
  return pages[platform]?.start ?? original
}

export function loginSites(platform: string): string[] {
  return pages[platform]?.sites.slice() ?? []
}

export function needsPage(platform: string): boolean {
  return !!pages[platform]
}

export function cookieValue(raw: string, name: string): string {
  for (const pair of raw.split(';')) {
    const pos = pair.indexOf('=')
    if (pos < 1 || pair.slice(0, pos).trim().toLowerCase() !== name.toLowerCase()) continue
    try {
      const value = decodeURIComponent(pair.slice(pos + 1).trim())
      return /[\x00-\x1f]/.test(value) ? '' : value
    } catch { return '' }
  }
  return ''
}

function signedIn(platform: string, raw: string): boolean {
  if (platform === 'tianyi') return !!(cookieValue(raw, 'COOKIE_LOGIN_USER') || cookieValue(raw, 'LOGIN_USER'))
  if (platform === 'weiyun') return !!(cookieValue(raw, 'weiyun_qq_openid') || cookieValue(raw, 'weiyun_wx_openid') ||
    cookieValue(raw, 'p_skey') && (cookieValue(raw, 'uin') || cookieValue(raw, 'p_uin')) ||
    cookieValue(raw, 'openid') && cookieValue(raw, 'access_token') && cookieValue(raw, 'wy_appid'))
  return platform === 'c139' && !!(cookieValue(raw, 'authorization') ||
    cookieValue(raw, 'auth_token') && cookieValue(raw, 'ORCHES-I-ACCOUNT-ENCRYPT'))
}

// Use just the active, short-lived web session fields of the corresponding
// upstream login target. Never return a password, refresh token or a whole store.
function readActive(platform: string, origin: string, client: string): string {
  const prelude = `(() => {
    if (window !== window.top || location.origin !== ${JSON.stringify(origin)}) return '';
    const read = (key) => {
      let v = sessionStorage.getItem(key) || localStorage.getItem(key);
      for (let n=0; typeof v==='string' && n<2; n++) {
        try { v = JSON.parse(v); } catch (_) { break; }
      }
      return v;
    };
    const getCookie = key => {
      const e = document.cookie.split(';').map(s=>s.trim()).find(s=>s.startsWith(key+'='));
      return e ? decodeURIComponent(e.slice(key.length+1)) : '';
    };
    let access='', device='', subject='', verification='';
  `
  let read = ''
  if (platform === 'pan123') {
    read = "access = read('authorToken');"
  } else if (platform === 'ilanzou' || platform === 'feijipan') {
    read = `const app = read('${platform === 'ilanzou' ? 'disk-pc-vuex' : 'vuex'}') || read('disk-vuex') || {};
      const state = app.common || {};
      access = state.appToken || getCookie('appToken');
      device = state.uuid || '';`
  } else if (platform === 'aliyun' || platform === 'wopan') {
    read = `const raw = read('token') || {};
      const data = raw.data || raw;
      access = data.access_token || data.accessToken || read('access_token') || read('accessToken') ||
        (typeof data==='string' ? data : '');
      subject = data.user_id || data.userId || '';
      device = data.device_id || read('device_id') || '';`
  } else if (client) {
    read = `const client = ${JSON.stringify(client)};
      const sub = read('current_sub');
      const key = 'credentials_' + client;
      const data = (sub && read(key + '@' + sub)) || read(key) || {};
      subject = data.sub || data.user_id || data.userId || '';
      if (sub && String(subject) !== String(sub)) return '';
      access = data.access_token || data.accessToken || '';
      device = data.device_id || read('swangpan_web_device_id') || read('deviceid') || getCookie('deviceid');
      const current = read('captcha_' + client);
      if (current && Date.parse(current.expires_at)>Date.now()) verification = current.token || '';`
  } else return ''
  return prelude + read + `
    if (typeof access!=='string' || !access) return '';
    return JSON.stringify({access, device, subject, verification});
  })()`
}

function pageOrigin(url: string): string {
  const m = /^https:\/\/[a-z0-9.-]+(?=\/|$)/.exec(url)
  return m ? m[0] : ''
}

export async function cookieSignal(platform: string): Promise<boolean | undefined> {
  const address = pages[platform]?.cookie
  if (!address) return undefined
  return signedIn(platform, await webview.WebCookieManager.fetchCookie(address))
}

export async function activeSession(platform: string, page: webview.WebviewController,
  isolated: boolean = false): Promise<Login | undefined> {
  const provider = pages[platform]
  const origin = pageOrigin(page.getUrl())
  if (!provider || !provider.sites.includes(origin)) return undefined
  if (provider.cookie) {
    const raw = accountFields(platform, await webview.WebCookieManager.fetchCookie(provider.cookie, isolated))
    if (!signedIn(platform, raw) || pageOrigin(page.getUrl()) !== origin) return undefined
    return { platform, access: raw, device: '', subject: '', client: '', cookie: true }
  }
  const client = provider.client ?? ''
  const script = readActive(platform, origin, client)
  if (!script) return undefined
  const raw = await page.runJavaScript(script)
  if (!raw || raw.length > 32768 || pageOrigin(page.getUrl()) !== origin) return undefined
  let values: Json
  try {
    const payload = JSON.parse(raw) as Object
    values = record(typeof payload === 'string' ? JSON.parse(payload) as Object : payload)
  } catch { return undefined }
  const access = field(values, ['access']).trim().replace(/^Bearer +/i, '')
  if (!access || /[\s\x00-\x1f]/.test(access)) return undefined
  return { platform, client, access, device: field(values, ['device']), subject: field(values, ['subject']),
    verification: field(values, ['verification']), cookie: false }
}
