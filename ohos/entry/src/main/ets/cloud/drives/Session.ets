import { webview } from '@kit.ArkWeb'
import { browserCookie } from '../AccountCookies'
import { Login, Json, field, record } from './Protocol'

// Only the dedicated, user-opened sign-in view may supply a session. Do not
// evaluate a script on a pasted link or read an unrelated origin's storage.
interface LoginPage {
  start: string
  sites: string[]
  client?: string
  cookie?: boolean
}

const pages: Record<string, LoginPage> = {
  // The account center redirects to the drive. It must never supply the
  // credentials for api-pan, even when the user logs in successfully there.
  'xunlei': { start: 'https://i.xunlei.com/center/account/personal/login/?redirect_url=https%3A%2F%2Fpan.xunlei.com%2F',
    sites: ['https://pan.xunlei.com'], client: 'Xqp0kJBXWhwaTpB6' },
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
  'c139': { start: 'https://yun.139.com/w/', sites: ['https://yun.139.com'], cookie: true },
  'tianyi': { start: 'https://cloud.189.cn/web/login.html', sites: ['https://cloud.189.cn'], cookie: true },
  'weiyun': { start: 'https://www.weiyun.com/disk', sites: ['https://www.weiyun.com'], cookie: true }
}

function loginPage(platform: string): LoginPage | undefined {
  return Object.keys(pages).includes(platform) ? pages[platform] : undefined
}

export function loginUrl(platform: string, original: string): string {
  if (platform === 'ctfile') return 'https://my.ctfile.com/login'
  if (platform === 'quark') return 'https://pan.quark.cn/?fr=pc&platform=pc'
  if (platform === 'pan115') return 'https://115.com/?cid=0&offset=0&tab=&mode=wangpan'
  if (platform === 'lanzou') return 'https://pc.woozooo.com/account.php?action=login'
  return loginPage(platform)?.start ?? original
}

export function loginSites(platform: string): string[] {
  return loginPage(platform)?.sites.slice() ?? []
}

export function needsPage(platform: string): boolean {
  return !!loginPage(platform)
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

// Only the three matching cloud clients use this storage shape. PikPak also
// nests the short-lived credential in token/credentials wrappers, while the
// other providers have no reason to inspect those keys.
function driveClient(platform: string, client: string): string {
  return `const client = ${JSON.stringify(client)}, platform = ${JSON.stringify(platform)};
    const subOf = value => text(value.sub || value.user_id || value.userId);
    const clientOk = value => [value.client_id,value.clientId].every(v => v == null || v === client);
    const current = [from(localStorage,'current_sub'),from(sessionStorage,'current_sub')].filter(Boolean);
    const sub = text(current[0]);
    if (current.some(v => !sub || text(v) !== sub)) return '';
    const prefix = 'credentials_' + client;
    const keys = sub ? [prefix + '@' + sub, prefix] : [prefix];
    if (platform === 'pikpak') {
      if (sub) keys.push('credentials@' + sub);
      keys.push('credentials','token');
    }
    for (const store of [localStorage,sessionStorage]) {
      for (const key of keys) {
        let data = from(store,key);
        if (platform === 'pikpak') {
          for (let depth=0; data && depth<5 && !data.access_token && !data.accessToken; depth++) {
            if (!clientOk(data) || sub && subOf(data) && subOf(data) !== sub) return '';
            data = decode(data.credentials || data.token || data.data);
          }
        }
        if (!data || typeof data !== 'object' || Array.isArray(data)) continue;
        const value = data.access_token || data.accessToken;
        if (!value || typeof value !== 'string') continue;
        subject = subOf(data);
        if (!clientOk(data) || sub && subject !== sub) return '';
        access = value;
        device = text(data.device_id || data.deviceId);
        if (platform === 'xunlei') {
          const id = getCookie('deviceid');
          if (id) device = id.includes('.') && id.length>32 ? id.split('.')[1].slice(0,32) : id;
        } else if (platform === 'pikpak' && !device) {
          const id = text(from(store,'deviceid') || from(store,'_deviceid'));
          device = id.split('.').pop().slice(0,32);
        } else if (platform === 'guangya') {
          device = text(from(store,'swangpan_web_device_id')) || device;
        }
        const proof = from(store,'captcha_' + client);
        if (proof && clientOk(proof) && (!subOf(proof) || subOf(proof) === subject) &&
          Date.parse(proof.expires_at || proof.expiresAt) > Date.now()) {
          verification = text(proof.captcha_token || proof.token);
        }
        break;
      }
      if (access) break;
    }`
}

// Use just the active, short-lived web session fields of the corresponding
// upstream login target. Never return a password, refresh token or a whole store.
function readActive(platform: string, origin: string, client: string): string {
  const prelude = `(() => {
    if (window !== window.top || location.origin !== ${JSON.stringify(origin)}) return '';
    const text = v => typeof v === 'string' || Number.isSafeInteger(v) ? String(v).trim() : '';
    const decode = v => {
      for (let n=0; typeof v==='string' && n<3; n++) {
        if (!['"','{','['].includes(v.trim().charAt(0))) break;
        try { v = JSON.parse(v); } catch (_) { break; }
      }
      return v;
    };
    const from = (store,key) => {
      try { return decode(store.getItem(key)); } catch (_) { return null; }
    };
    const read = key => from(sessionStorage,key) || from(localStorage,key);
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
    const keys = platform === 'ilanzou' ? ['disk-pc-vuex', 'vuex', 'disk-vuex'] : ['vuex', 'disk-pc-vuex', 'disk-vuex']
    read = `for (const key of ${JSON.stringify(keys)}) {
        for (const store of [localStorage,sessionStorage]) {
          const state = (from(store,key) || {}).common;
          if (!state) continue;
          if (!device) device = text(state.uuid);
          if (!state.appToken) continue;
          access = state.appToken;
          device = text(state.uuid);
          break;
        }
        if (access) break;
      }
      if (!access) access = getCookie('appToken');`
  } else if (platform === 'aliyun' || platform === 'wopan') {
    read = `for (const store of [sessionStorage,localStorage]) {
        const raw = from(store,'token') || {};
        const data = raw.data || raw;
        const paired = data.access_token || data.accessToken;
        access = paired || from(store,'access_token') || from(store,'accessToken') || (typeof data==='string' ? data : '');
        if (!access) continue;
        subject = paired ? text(data.user_id || data.userId) : '';
        device = text((paired && data.device_id) || from(store,'device_id'));
        break;
      }`
  } else if (client) {
    read = driveClient(platform, client)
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
  if (!loginPage(platform)?.cookie) return undefined
  return signedIn(platform, await browserCookie(platform, false))
}

export async function activeSession(platform: string, page: webview.WebviewController,
  isolated: boolean = false): Promise<Login | undefined> {
  const provider = loginPage(platform)
  const origin = pageOrigin(page.getUrl())
  if (!provider || !provider.sites.includes(origin)) return undefined
  if (provider.cookie) {
    const raw = await browserCookie(platform, isolated)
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
  for (const key of Object.keys(values)) {
    const value = values[key]
    if (!['access', 'device', 'subject', 'verification'].includes(key) ||
      typeof value !== 'string' || /[\x00-\x1f\x7f]/.test(value)) return undefined
  }
  const access = field(values, ['access']).trim().replace(/^Bearer +/i, '')
  if (!access || /[\s\x00-\x1f]/.test(access)) return undefined
  return { platform, client, access, device: field(values, ['device']), subject: field(values, ['subject']),
    verification: field(values, ['verification']), cookie: false }
}
