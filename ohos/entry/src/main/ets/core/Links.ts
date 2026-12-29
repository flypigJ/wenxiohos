// Link and password handling follows lib/domain/links.dart. No network I/O.
import { providers } from './Providers'

export interface Link {
  alias?: string
  url: string
  label: string
  platform: string
  code: string
  name: string
}
export function hostOf(url: string): string {
  const m = /^https?:\/\/([a-z0-9.-]+|\[[\da-f:]+\])(?::\d{1,5})?(?:[/?#]|$)/i.exec(url)
  if (!m || /[\s\\\x00-\x1f]/.test(url)) return ''
  return m[1].toLowerCase()
}
export function classify(host: string): string {
  if (/^(?:[a-z0-9-]+\.)*(?:lanzou[a-z0-9-]*|lan[zs]o[ux])\.(?:com|net|org|cn)$/.test(host)) return 'lanzou'
  if (/^(?:[a-z0-9-]+\.)*123\d+\.(?:com|cn)$/.test(host)) return 'pan123'
  for (const p of providers) {
    if (p.hosts.some((h: string) => host === h || host.endsWith('.' + h))) return p.id
  }
  return 'direct'
}
export function leaf(url: string): string {
  const raw = url.split(/[?#]/)[0].split('/').pop() || 'download'
  try { return decodeURIComponent(raw).replace(/[\\\/]/g, '_') } catch { return raw }
}
export function kind(name: string): string {
  if (/\.(mp4|mkv|mov|avi|ts|flv|m3u8|m4a|mp3|aac|ogg|flac|wav|webm|m4v|ape|opus|amr|3gp)$/i.test(name)) return 'media'
  if (/\.(txt|json|md|log|csv|srt|vtt|xml|yml|yaml|tsv|ini|m3u|js|ets|nfo|ass|html|css|py|dart|java|c|cpp)$/i.test(name)) return 'preview'
  if (/\.(png|bmp|gif|jpe?g|webp|heic|heif|avif|pdf|docx?|xlsx?|pptx?|ofd)$/i.test(name)) return 'preview'
  return 'file'
}

export interface PublicShareRoute {
  url: string
  id: string
  code: string
}

// These providers place a public ID in the fragment or in a bare /m/i?ID.
// Match the entire address. Trimming an unknown suffix could change which
// share is opened or accidentally preserve a private URL in the library.
export function publicShareRoute(url: string): PublicShareRoute | undefined {
  if (url.length > 560 || /[\s\\\x00-\x1f\x7f]/.test(url)) return undefined
  const pass = /([?&])(?:pwd|passcode|password|pass)=([A-Za-z0-9]{1,12})$/.exec(url)
  const path = pass ? url.slice(0, pass.index) : url
  const web = /^https:\/\/(?:yun|caiyun)\.139\.com\/shareweb\/#\/w\/i\/([A-Za-z0-9_-]+)\/?$/.exec(path)
  const mobile = /^https:\/\/(?:yun|caiyun)\.139\.com\/(?:shareweb\/#\/)?m\/i\?([A-Za-z0-9]+)$/.exec(path)
  if (web && (!pass || pass[1] === '?')) return { url: path, id: web[1], code: pass?.[2] ?? '' }
  if (mobile && (!pass || pass[1] === '&')) return { url: path, id: mobile[1], code: pass?.[2] ?? '' }
  const plane = /^(https:\/\/(?:www\.)?feijipan\.com\/?#\/s\/([A-Za-z0-9]{4,64})\/?)(?:\?(?:code|pwd|passcode|password|pass)=([A-Za-z0-9]{4}))?$/.exec(url)
  if (plane) return { url: plane[1], id: plane[2], code: plane[3] ?? '' }
  return undefined
}

export function parseLinks(raw: string): Link[] {
  const input = raw.slice(0, 32768).replace(/https?\\:\/\//gi, (s: string) => s.replace('\\', ''))
    .replace(/([a-z0-9.:/?&=_%-])(?:删|%e5%88%a0)+(?=[a-z0-9.:/?&=_%-])/ig, '$1')
  const re = /magnet:\?xt=urn:btih:[\da-z]+[^\s<>"，。]*|ed2k:\/\/(?:\|file\||%7cfile%7c)[^\s<>，。]+|(?:https?:\/\/|(?:[a-z0-9][a-z0-9.-]*\.[a-z]{2,})\/)[^\s<>"'，。；！、【】《》「」“”‘’\u200b]+/ig
  const links: Link[] = []
  let pos = 0
  let match = re.exec(input)
  while (match !== null && links.length < 100) {
    const token = match[0].replace(/[。.,;！!)）\]】}》]+$/, '')
    const start = match.index
    const end = re.lastIndex
    const before = input.slice(pos, start)
    pos = end
    match = re.exec(input)
    if (/[a-z0-9_@%/.\\-]$/i.test(before)) continue
    const after = input.slice(end, match ? match.index : input.length)
    const bare = !/^(https?:\/\/|magnet:|ed2k:)/i.test(token)
    const url = bare ? 'https://' + token : token
    const host = hostOf(url)
    let platform = classify(host)
    if (/^magnet:/i.test(url)) platform = 'magnet'
    else if (/^ed2k:/i.test(url)) platform = 'ed2k'
    else if (!host || (bare && platform === 'direct')) continue
    else if (host === 'raw.githubusercontent.com' || host === 'codeload.github.com' ||
      (host === 'github.com' && url.includes('/releases/download/'))) platform = 'direct'
    const pwd = /[?&#](?:pwd|passcode|password|pass)=([a-z0-9]{1,12})(?:[&#]|$)/i.exec(url) ??
      /(?:提取码|密码|访问码|口令|pwd)\s*[:：=]?\s*[\[【（(]?\s*([a-z0-9]{1,12})/i.exec(after)
    const provider = providers.find((p) => p.id === platform)
    const route = platform === 'c139' || platform === 'feijipan' ? publicShareRoute(url) : undefined
    const code = route?.code || (provider && pwd ? pwd[1] : '')
    const existing = links.find((v: Link) => v.url === url)
    if (existing) {
      if (!existing.code) existing.code = code
      continue
    }
    const label = provider ? provider.label : platform === 'magnet' ? '磁力' : platform === 'ed2k' ? 'ED2K' : '直链'
    links.push({ url, platform, label, code, name: route?.id || (host ? leaf(url) : label) })
  }
  return links
}

export function displayUrl(url: string): string {
  if (/^(magnet|ed2k):/i.test(url)) return url.slice(0, 56)
  if (!hostOf(url)) return ''
  const route = publicShareRoute(url)
  if (route) return route.url.slice(8)
  return url.split(/[?#]/)[0].replace(/^https?:\/\//, '')
}

// Store only a stable public address. Never strip arbitrary parameters from a
// signed URL. An explicit share passcode is the only permitted exception.
export function libraryLink(link: Link): Link | undefined {
  const route = publicShareRoute(link.url)
  if (route?.code && route.code !== link.code) return undefined
  const url = route ? route.url : link.code && /^[a-z0-9]{1,12}$/i.test(link.code) ?
    link.url.replace(/[?#](?:pwd|passcode|password|pass)=([a-z0-9]{1,12})$/i,
      (whole: string, code: string) => code === link.code ? '' : whole) : link.url
  if (!route && /[?#]/.test(url)) return undefined
  const entry: Link = { url, name: link.name, label: link.label, platform: link.platform, code: link.code }
  return publicHistory(entry) ? entry : undefined
}

// Deep links can carry a literal plus or percent sequence inside an already
// decoded JSON field. Never URL-decode that field a second time.
export function validShareCode(platform: string, code: string): boolean {
  if (typeof code !== 'string') return false
  return platform === 'quark' || platform === 'uc' ?
    /^[a-z0-9._+%~-]{1,128}$/i.test(code) : /^[a-z0-9]{1,12}$/i.test(code)
}

export function correctShareCode(link: Link, raw: string): Link | undefined {
  const clean = libraryLink(link)
  const code = raw.trim()
  if (!clean || clean.platform === 'github' || !validShareCode(clean.platform, code)) return undefined
  clean.code = code
  clean.alias = link.alias
  return clean
}

export function publicHistory(link: Link): boolean {
  const host = hostOf(link.url)
  if (!host || link.platform === 'direct' || classify(host) !== link.platform || link.url.length > 512) return false
  if ((link.platform === 'c139' || link.platform === 'feijipan') && /%(?:23|3f)/i.test(link.url)) return false
  if (!link.url.includes('?') && !link.url.includes('#')) return true
  return publicShareRoute(link.url)?.url === link.url
}
