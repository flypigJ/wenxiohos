// Timed links, account-managed defaults and existing links require different
// user choices. Never substitute a public URL for a protected, expiring one.
import { DriveFile } from './Files'
import { parseLinks } from '../core/Links'

const shareHosts: Record<string, string[]> = {
  quark: ['pan.quark.cn'], uc: ['drive.uc.cn'], pan115: ['115cdn.com', '115.com'],
  baidu: ['pan.baidu.com'], aliyun: ['www.alipan.com', 'www.aliyundrive.com', 'alipan.com', 'aliyundrive.com'],
  pan123: ['www.123pan.com', 'www.123pan.cn', '123pan.com', '123pan.cn', 'yun.123pan.cn',
    'www.123684.com', '123684.com', 'www.123865.com', '123865.com',
    'www.123912.cn', '123912.cn', 'www.123912.com', '123912.com'],
  xunlei: ['pan.xunlei.com'], pikpak: ['mypikpak.com', 'www.mypikpak.com', 'mypikpak.net', 'www.mypikpak.net'],
  guangya: ['www.guangyapan.com', 'guangyapan.com'], feijipan: ['www.feijipan.com', 'feijipan.com'],
  c139: ['yun.139.com', 'caiyun.139.com'], tianyi: ['cloud.189.cn']
}

export function canCreateShare(platform: string): boolean {
  return platform === 'ctfile' || platform === 'lanzou' || Object.keys(shareHosts).includes(platform)
}

export function sharePeriods(platform: string): number[] {
  if (!Object.keys(shareHosts).includes(platform)) return []
  return platform === 'tianyi' ? [1, 7, 0] : [1, 7, 30, 0]
}

// Zero represents the explicit long-lived selection. The providers use
// different wire values, some even use a timestamp instead of a day count.
export function shareDuration(platform: string, days: number): number {
  if (days !== 0) return days
  if (platform === 'tianyi') return 2099
  return ['xunlei', 'pikpak', 'pan115'].includes(platform) ? -1 : 0
}

export type ShareAccess = 'private' | 'public' | 'server' | 'random'

export interface ShareOptions {
  access?: ShareAccess
  title?: string
}

export function serverShareCode(platform: string): boolean {
  return platform === 'tianyi' || platform === 'c139'
}

export function shareChoice(platform: string, alternative: boolean): ShareAccess {
  if (serverShareCode(platform)) return 'server'
  if (platform === 'baidu') return alternative ? 'private' : 'random'
  if (alternative && ['pan115', 'xunlei'].includes(platform)) return 'server'
  if (alternative && ['quark', 'uc', 'aliyun', 'pan123', 'guangya', 'feijipan', 'pikpak'].includes(platform)) {
    return 'public'
  }
  return 'private'
}

export function shareCodeValid(platform: string, pass: string): boolean {
  return typeof pass === 'string' &&
    (platform === 'pikpak' ? /^[A-Za-z0-9]{4,10}$/.test(pass) : /^[A-Za-z0-9]{4}$/.test(pass))
}

export function generatedShareCode(bytes: Uint8Array): string {
  if (bytes.length !== 4) throw new Error('无法生成提取码')
  const alphabet = 'abcdefghijkmnpqrstuvwxyz23456789'
  let code = ''
  for (const byte of bytes) code += alphabet.charAt(byte & 31)
  return code
}

export function remoteShareTitle(platform: string): boolean {
  return ['quark', 'uc', 'pan123', 'aliyun', 'c139', 'guangya', 'xunlei'].includes(platform)
}

export function shareName(items: DriveFile[], title: string = ''): string {
  const name = title.trim() || (items[0]?.name ?? '') + (items.length > 1 ? ' 等 ' + items.length + ' 项' : '')
  return name.replace(/[\x00-\x1f\x7f\u2028\u2029]+/g, ' ').trim()
}

export function shareText(title: string, link: string): string {
  const receipt = link.replace(' 提取码：', '\n提取码：')
  const text = title + '\n' + receipt
  // A file name can itself be a pasted URL or a password label. Keep the
  // verified link intact if including its title would change what is opened.
  const plain = parseLinks(receipt)
  const titled = parseLinks(text)
  if (plain.length !== 1 || titled.length !== 1 || plain[0].url !== titled[0].url ||
    plain[0].code !== titled[0].code) return receipt
  return text
}

export function shareLimit(platform: string): number {
  if (platform === 'ctfile' || platform === 'lanzou') return 1
  if (!canCreateShare(platform)) return 0
  return platform === 'feijipan' ? 5 : 100
}

export function checkShare(platform: string, items: DriveFile[], pass: string, days: number, options?: ShareOptions): void {
  if (!sharePeriods(platform).includes(days)) throw new Error('此网盘不支持所选分享期限')
  // Clearing a protected field must never turn it into an unprotected link.
  const access = options?.access ?? (serverShareCode(platform) ? 'server' : 'private')
  if (access !== shareChoice(platform, false) && access !== shareChoice(platform, true)) {
    throw new Error('此网盘不支持所选分享方式')
  }
  if (access === 'private') {
    if (!shareCodeValid(platform, pass)) {
      throw new Error(platform === 'pikpak' ? '提取码需为 4 至 10 位字母或数字' : '提取码需为四位字母或数字')
    }
  } else if (pass !== '') throw new Error('此分享方式不接受手动提取码')
  const limit = shareLimit(platform)
  if (!items.length || items.length > limit) throw new Error('请选择 1 至 ' + limit + ' 项')
  const ids = new Set<string>()
  for (const item of items) {
    const id = item.id
    if (item.space || item.readOnly || typeof id !== 'string' || !id || id === '0' || id === 'root' || id.startsWith('@') ||
      (platform !== 'aliyun' && item.spaceId && item.spaceId !== '0') || ids.has(id) ||
      /[\x00-\x1f\x7f\\]/.test(id)) throw new Error('请选择个人网盘中的不同文件或目录')
    if (platform === 'baidu') {
      if (!id.startsWith('/') || id.endsWith('/') || id.includes('//') || /\/\.{1,2}(?:\/|$)/.test(id)) {
        throw new Error('请刷新百度目录后重试')
      }
    } else if (platform === 'pan115' && !/^[1-9]\d*$/.test(id)) {
      throw new Error('请刷新 115 目录后重试')
    } else if (platform !== 'aliyun' && platform !== 'feijipan' && !/^[a-zA-Z0-9_-]{1,512}$/.test(id)) {
      throw new Error('请刷新目录后重新选择')
    }
    ids.add(id)
  }
}

interface ShareAck {
  url?: string
  id?: string
  password?: Object
  period?: Object
  invalid?: boolean
}

function shareRoute(platform: string, path: string): string {
  let match: RegExpExecArray | null
  switch (platform) {
    case 'baidu': match = /^\/s\/([A-Za-z0-9_-]{2,256})\/?$/.exec(path) ??
      /^\/share\/init\?surl=([A-Za-z0-9_-]{1,255})$/.exec(path); break
    case 'feijipan': match = /^\/(?:#\/)?s\/([A-Za-z0-9]{4,64})\/?$/.exec(path); break
    case 'pan123': match = /^\/(?:s|123pan)\/([A-Za-z0-9_-]+)\/?$/.exec(path); break
    case 'tianyi': match = /^\/(?:t\/|web\/share\?code=)([A-Za-z0-9]+)\/?$/.exec(path); break
    case 'c139': match = /^\/(?:shareweb\/#\/)?w\/i\/([A-Za-z0-9_-]+)\/?$/.exec(path) ??
      /^\/(?:shareweb\/#\/)?m\/i\?([A-Za-z0-9]+)$/.exec(path); break
    default: match = /^\/s\/([A-Za-z0-9_-]+)\/?$/.exec(path)
  }
  return match?.[1] ?? ''
}

// A successful write can still return the wrong object, a public link or
// unrelated redirect. Never expose an unconfirmed result or retry the write.
export function shareReceipt(platform: string, pass: string, days: number, ack: ShareAck, options?: ShareOptions): string {
  const failure = '分享结果未确认，请到网盘官网检查或取消分享，勿重复创建'
  const period = shareDuration(platform, days)
  if (!sharePeriods(platform).includes(days) || ack.invalid ||
    (ack.password !== undefined && typeof ack.password !== 'string' && typeof ack.password !== 'number') ||
    (ack.period !== undefined && ack.period !== period && ack.period !== String(period))) throw new Error(failure)
  const hosts = shareHosts[platform]
  let url = ack.url || ''
  if (!url && ack.id && ['aliyun', 'pan123', 'xunlei', 'guangya', 'pan115'].includes(platform)) {
    url = 'https://' + hosts[0] + '/s/' + ack.id
  }
  if (platform === 'tianyi') url = url.replace(/^http:\/\/cloud\.189\.cn\//, 'https://cloud.189.cn/')
  if (url.length > 768 || /[\s\\\x00-\x1f\x7f]/.test(url)) throw new Error(failure)
  const suffix = platform === 'tianyi' ? null : /[?#](?:pwd|pass_code|passcode|code|password)=([A-Za-z0-9]{1,12})#?$/.exec(url)
  if (suffix) url = url.slice(0, suffix.index)
  const parts = /^https:\/\/([a-z0-9.-]+)(\/.+)$/.exec(url)
  if (!parts || !hosts.includes(parts[1])) throw new Error(failure)
  const id = shareRoute(platform, parts[2])
  if (!id || (ack.id && id !== ack.id)) throw new Error(failure)
  const echoed = ack.password === undefined ? '' : String(ack.password)
  const access = options?.access ?? (serverShareCode(platform) ? 'server' : 'private')
  if (access !== shareChoice(platform, false) && access !== shareChoice(platform, true)) throw new Error(failure)
  if (access === 'public') {
    if (pass || echoed || suffix) throw new Error(failure)
    return url
  }
  const server = access === 'server'
  const code = server ? (echoed || (platform === 'xunlei' ? suffix?.[1] ?? '' : '')) : pass
  if (!/^[A-Za-z0-9]{1,12}$/.test(code) || (suffix && suffix[1] !== code) ||
    (!serverShareCode(platform) && !shareCodeValid(platform, code)) ||
    (!server && ack.password !== undefined && echoed !== pass) ||
    (['xunlei', 'pikpak'].includes(platform) && !echoed && !suffix)) throw new Error(failure)
  return url + ' 提取码：' + code
}

export function wrongExpiry(expected: string, actual?: Object): boolean {
  if (!expected) return actual !== undefined && actual !== ''
  return actual !== undefined && (typeof actual !== 'string' ||
    Math.floor(Date.parse(expected) / 1000) !== Math.floor(Date.parse(actual) / 1000))
}

export function wrongShareItems(ids: string[], actual?: Object): boolean {
  if (actual === undefined) return false
  if (!Array.isArray(actual) || actual.length !== ids.length) return true
  const rows = actual as Object[]
  if (rows.some((v: Object) => typeof v !== 'string' && (typeof v !== 'number' || !Number.isSafeInteger(v)))) return true
  const values = rows.map((value: Object) => String(value))
  return new Set<string>(values).size !== ids.length || ids.some((id: string) => !values.includes(id))
}
