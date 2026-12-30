// Link and password handling follows lib/domain/links.dart. No network I/O.
import { providers } from './Providers'

export interface Link {
  alias?: string
  // A blank manual value deliberately bypasses a saved favorite code.
  // libraryLink rebuilds the public record without this transient flag.
  manualCode?: boolean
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

export interface AliyunShareRoute extends PublicShareRoute {
  fast: boolean
}

// The /t/ service transfers a whole package. It never accepts a passcode or
// an ID taken from a redirect parameter. Keep its namespace separate from /s/.
export function aliyunShareRoute(url: string): AliyunShareRoute | undefined {
  if (url.length > 560 || /[\s\\\x00-\x1f\x7f]/.test(url)) return undefined
  const root = /^(https:\/\/(?:www\.)?(?:alipan|aliyundrive)\.com)(?:\/?#)?\/(s|t)\/(.+)$/.exec(url)
  if (!root) return undefined
  const fast = root[2] === 't'
  const tail = fast ? /^([A-Za-z0-9]{1,128})\/?(?:\?from=copy)?$/.exec(root[3]) :
    /^([A-Za-z0-9_-]{1,128})\/?(?:\?from=copy|[?#](?:pwd|passcode|pass_code|password|pass|accessCode)=([A-Za-z0-9]{1,12}))?$/.exec(root[3])
  if (!tail) return undefined
  return { url: root[1] + '/' + root[2] + '/' + tail[1], id: tail[1], code: tail[2] ?? '', fast }
}

export function aliyunFastError(code: string): string {
  switch (code) {
    case 'ShareExpired': return '阿里快传链接已过期，请让分享者重新发送'
    case 'ShareNotFound': return '阿里快传链接不存在或已取消'
    case 'SharePunished': return '阿里快传文件暂不可访问'
    case 'ShareMaxSaveUserCountExceed': return '阿里快传保存人数已达上限'
    case 'ShareNoValidFile': return '阿里快传中已没有可保存的文件'
    case 'ShareTokenExpired':
    case 'ShareTokenInvalid':
    case 'ShareTokenlnvalid': return '阿里快传凭据已失效，请刷新链接后重试'
    default: return ''
  }
}

// Tianyi's desktop query parameter "code" names the share. The access
// code is separate and must never displace the ID from an H5 fragment.
export function tianyiShareRoute(url: string): PublicShareRoute | undefined {
  if (url.length > 560 || /[\s\\\x00-\x1f\x7f]/.test(url)) return undefined
  const pass = /([?&#])(?:accessCode|pass_code|pwd|pass|passcode|password)=([A-Za-z0-9]{1,12})$/i.exec(url)
  const path = pass ? url.slice(0, pass.index) : url
  const desktop = /^https:\/\/cloud\.189\.cn\/web\/share\?code=([A-Za-z0-9]{1,128})\/?$/.exec(path)
  if (desktop && (!pass || pass[1] === '&')) return { url: path, id: desktop[1], code: pass?.[2] ?? '' }
  const share = /^https:\/\/(?:cloud\.189\.cn(?:\/?#)?|h5\.cloud\.189\.cn\/share\.html#)\/t\/([A-Za-z0-9]{1,128})\/?$/.exec(path)
  if (!share || pass && pass[1] !== '?' && (pass[1] !== '#' || path.includes('#'))) return undefined
  return { url: path, id: share[1], code: pass?.[2] ?? '' }
}

// Some copy actions append “（访问码：xxxx）” directly to the URL. Decode
// only that bounded label, once, after establishing the full public route.
export function tianyiCopyLabel(url: string): PublicShareRoute | undefined {
  const start = url.search(/[（(访提密口%]/)
  if (start < 0 || url.length - start > 192) return undefined
  const share = tianyiShareRoute(url.slice(0, start))
  if (!share) return undefined
  let text = ''
  try { text = decodeURIComponent(url.slice(start)) } catch { return undefined }
  if (/[\x00-\x1f\x7f]/.test(text)) return undefined
  const label = /^[（(]?\s*(?:访问码|提取码|密码|口令)\s*[为是]?\s*[:：=]?\s*([A-Za-z0-9]{4})\s*[）)]?$/.exec(text)
  return label ? { url: url.slice(0, start), id: share.id, code: label[1] } : undefined
}

// The Unicom desktop and H5 pages put the public ID in the query or hash.
// Preserve the route and client ID. Only a separately stored code may be removed.
function wopanShareRoute(url: string): PublicShareRoute | undefined {
  const match = /^(https:\/\/(?:pan\.wo\.cn|panservice\.mail\.wo\.cn)(?:\/s\/([a-z0-9_-]{1,200})\/?|(?:\/h5\/wocloudshare)?\/?(?:#\/share_code)?))\?([^?#]+)$/i.exec(url)
  if (!match) return undefined
  const kept: string[] = []
  let id = match[2] ?? ''
  let code = ''
  let client = false
  let from = false
  for (const pair of match[3].split('&')) {
    if (!code && /^shareCode=[a-z0-9_-]{1,32}$/i.test(pair)) {
      code = pair.slice(pair.indexOf('=') + 1)
      continue
    }
    if (!id && /^(?:shareId|surl)=[a-z0-9_-]{1,200}$/i.test(pair)) id = pair.slice(pair.indexOf('=') + 1)
    else if (!client && /^clientId=\d{10}$/i.test(pair)) client = true
    else if (!from && pair === 'from=copy') from = true
    else return undefined
    kept.push(pair)
  }
  if (!id) return undefined
  return { url: match[1] + (kept.length ? '?' + kept.join('&') : ''), id, code }
}

// These readers accept a public ID in the URL. Only keep the exact ID
// parameter (and CTFile's numeric folder). A second ID, passcode or unknown
// field makes the URL unsuitable for history, even if browsing could work.
function directoryShareRoute(url: string): PublicShareRoute | undefined {
  if (!/[?#]/.test(url)) return undefined
  const parts = /^(https:\/\/([a-z0-9.-]+))((?:\/?#)?\/[a-zA-Z0-9_/-]*)?(?:([?#])([^?#]+))?$/.exec(url)
  if (!parts) return undefined
  const host = parts[2]
  const platform = classify(host)
  const path = parts[3] ?? ''
  const fragment = path.includes('#')
  const route = path.replace(/^\/?#\//, '/')
  if (fragment && (platform !== 'ctfile' || parts[4] === '#')) return undefined
  let idKey = ''
  let id = ''
  if (host === 'pan.baidu.com' && /^\/share\/(?:init|link)\/?$/.test(route)) {
    idKey = 'surl'
  } else if (host === 'pan.baidu.com') {
    id = /^\/s\/1([\w-]{1,128})\/?$/.exec(route)?.[1] ?? ''
  } else if (platform === 'pan123' && /^(?:\/(?:s|123pan))?\/?$/.test(route)) {
    idKey = 'sk'
  } else if ((host === 'yun.139.com' || host === 'caiyun.139.com') && /^\/share(?:web)?\/?$/.test(route)) {
    idKey = 'linkid'
  } else if (host === 'yun.139.com' || host === 'caiyun.139.com') {
    id = /^\/w\/(?:i\/)?([\w-]{1,128})\/?$/.exec(route)?.[1] ?? ''
  } else if (host === 'share.weiyun.com') {
    id = /^\/(?:s\/)?([\w-]{1,128})\/?$/.exec(route)?.[1] ?? ''
  } else if (platform === 'ctfile') {
    id = /^\/(?:f|file|d|dir|s)\/([a-zA-Z0-9]+(?:[-_][a-zA-Z0-9]+)*)\/?$/.exec(route)?.[1] ?? ''
  } else if (platform === 'pan123') {
    id = /^\/(?:s|123pan)\/([\w-]{1,128})\/?$/.exec(route)?.[1] ?? ''
  } else if (/^(?:pan\.)?xunlei\.com$/.test(host) || /^(?:www\.)?(?:mypikpak\.(?:com|net)|guangyapan\.com)$/.test(host)) {
    id = /^\/s\/([\w-]{1,128})\/?$/.exec(route)?.[1] ?? ''
  } else if (/^(?:(?:www|share)\.)?feijipan\.com$/.test(host)) {
    id = /^\/s\/([a-zA-Z0-9]{4,64})\/?$/.exec(route)?.[1] ?? ''
  } else if (/^(?:www\.)?ilanzou\.com$/.test(host)) {
    id = /^\/s\/([\w-]{2,128})\/?$/.exec(route)?.[1] ?? ''
  }
  if (idKey ? parts[4] !== '?' : !id) return undefined
  let kept = ''
  let code = ''
  for (const pair of parts[5] ? parts[5].split('&') : []) {
    const at = pair.indexOf('=')
    const key = at < 0 ? '' : pair.slice(0, at).toLowerCase()
    const value = pair.slice(at + 1)
    if (idKey && key === idKey && !id && /^[\w-]{1,128}$/.test(value)) {
      kept = pair
      id = value
    } else if (platform === 'ctfile' && !kept && parts[4] === '?' && key === 'd' && /^\d{1,32}$/.test(value)) {
      kept = pair
    } else {
      const special = ['ctfile', 'feijipan', 'ilanzou'].includes(platform)
      const named = /^(?:pwd|pass|passcode|password|pass_code|accesscode)$/.test(key) ||
        special && key === 'code' || platform === 'ctfile' && key === 'p'
      if (code || (!named && !(at < 0 && special && parts[4] === '#'))) return undefined
      try { code = decodeURIComponent(value) } catch { return undefined }
      if (!/^[a-zA-Z0-9]{1,12}$/.test(code) || /^https?$/i.test(code)) return undefined
      if ((platform === 'feijipan' || platform === 'ilanzou') && code.length !== 4) return undefined
      if (platform === 'pikpak' && (code.length < 4 || code.length > 10)) return undefined
    }
  }
  if (!id) return undefined
  return { url: parts[1] + path + (kept ? '?' + kept : ''), id, code }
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
  return aliyunShareRoute(url) ?? tianyiShareRoute(url) ?? wopanShareRoute(url) ?? directoryShareRoute(url)
}

interface PastedLink {
  start: number
  end: number
  link?: Link
  embedded: boolean
}

interface PastedCode {
  start: number
  end: number
  value: string
}

function pastedCodes(input: string): PastedCode[] {
  const codes: PastedCode[] = []
  const labels = /(?:提取码|访问密码|密码|访问码|口令|pwd)\s*(?:[为是]\s*)?(?:[:：=]\s*)?(?:[\[【（(]\s*)?([a-z0-9]{1,12})(?![a-z0-9])/ig
  let match = labels.exec(input)
  while (match) {
    const param = /^pwd/i.test(match[0]) && /[a-z0-9_?&#]/i.test(input.charAt(match.index - 1))
    const context = input.slice(Math.max(0, match.index - 12), match.index)
    const unrelated = /^(?:密码|口令)/.test(match[0]) &&
      /(?:账号|帐号|账户|登录|登陆|支付|用户|邮箱|解压|压缩包|开机|wi-?fi)的?[ \t]*$/i.test(context)
    // An explicit code can itself be "http". An adjacent URL is never a code.
    const scheme = /^https?$/i.test(match[1]) && (!/^提取码\s*[:：=]/.test(match[0]) ||
      /^\s*[:：/]/.test(input.slice(labels.lastIndex)))
    if (!param && !unrelated && !scheme) {
      codes.push({ start: match.index, end: labels.lastIndex, value: match[1] })
    }
    match = labels.exec(input)
  }
  return codes
}

function allowsLabel(platform: string, value: string, url: string = ''): boolean {
  if (['direct', 'magnet', 'ed2k'].includes(platform)) return false
  if (platform === 'lanzou' || platform === 'ctfile') return true
  if (platform === 'pikpak') return value.length >= 4 && value.length <= 10
  if (platform === 'c139' && url.startsWith('https://yun.139.com/shareweb/?linkCode=')) {
    return value.length >= 4 && value.length <= 8
  }
  return value.length === 4
}

// Split only after a complete public share path. Never carve a label out
// of an arbitrary query parameter, signed download or custom Unicode name.
function beforeLabel(platform: string, url: string): boolean {
  if (platform === 'aliyun') return !!aliyunShareRoute(url)
  if (platform === 'tianyi') return !!tianyiShareRoute(url)
  if (publicShareRoute(url)) return true
  if (/[?#]/.test(url)) return false
  if (platform === 'weiyun') return /^https?:\/\/share\.weiyun\.com\/(?:s\/)?[\w-]+\/?$/i.test(url)
  if (platform === 'c139') return /^https?:\/\/[^/]+\/w\/(?:i\/)?[\w-]+\/?$/i.test(url)
  if (platform === 'lanzou') return /^https?:\/\/[^/]+\/[\w-]+$/i.test(url)
  return /^https?:\/\/[^/]+\/(?:s|t|123pan|d|f|file|dir)\/[\w-]+\/?$/i.test(url)
}

// Some providers read their own query keys in ExtraShares. A nearby
// label must not replace those values before the provider sees the URL.
function providerCode(platform: string, url: string): boolean {
  if (platform === 'quark' || platform === 'uc' || platform === 'pan115') return false
  if (platform === 'xunlei') return /[?&#]pass_code=[^&#]/i.test(url)
  if (/[?&#](?:pass_code|accessCode)=[^&#]/.test(url)) return true
  if (platform === 'wopan') return /[?&#]shareCode=[^&#]/.test(url)
  if (platform === 'ctfile' && /[?&#]p=[^&#]/.test(url)) return true
  return ['ctfile', 'feijipan', 'ilanzou'].includes(platform) && /[?&#]code=[^&#]|#[a-z0-9]{1,12}$/i.test(url)
}

function attachCodes(text: string, entries: PastedLink[], codes: PastedCode[]): void {
  let i = 0
  let leading = false
  for (const code of codes) {
    while (i < entries.length && entries[i].end <= code.start) i++
    const before = i > 0 ? entries[i - 1] : undefined
    const after = entries[i]
    if (after && code.end > after.start) continue
    if (!before) leading = true
    let owner = before ?? after
    if (before && after) {
      const left = text.slice(before.end, code.start)
      const right = text.slice(code.end, after.start)
      const blank = /\r?\n[ \t]*\r?\n/
      if (!left.includes('\n')) owner = before
      else if (!right.includes('\n')) owner = after
      else if (blank.test(left) !== blank.test(right)) owner = blank.test(left) ? after : before
      else owner = leading ? after : before
    }
    if (owner?.link && !owner.embedded && allowsLabel(owner.link.platform, code.value, owner.link.url)) owner.link.code = code.value
  }
}

export function parseLinks(raw: string): Link[] {
  const input = raw.slice(0, 32768).replace(/https?\\:\/\//gi, (s: string) => s.replace('\\', ''))
    .replace(/([a-z0-9.:/?&=_%-])(?:删|%e5%88%a0)+(?=[a-z0-9.:/?&=_%-])/ig, '$1')
    .replace(/\[(https:\/\/[^\s\[\]()]{1,552})\]\(\1\)/g,
      (whole: string, address: string) => publicShareRoute(address) ? address : whole)
    .replace(/\[(https:\/\/(?:h5\.)?cloud\.189\.cn\/[^\s\[\]()]{1,520})\]\(\1\)/g, '$1')
  const re = /magnet:\?xt=urn:btih:[\da-z]+[^\s<>"，。]*|ed2k:\/\/(?:\|file\||%7cfile%7c)[^\s<>，。]+|(?:https?:\/\/|(?:[a-z0-9][a-z0-9.-]*\.[a-z]{2,})\/)[^\s<>"'，。；！、【】《》「」“”‘’\u200b]+/ig
  const codes = pastedCodes(input)
  const entries: PastedLink[] = []
  let nextCode = 0
  let pos = 0
  let match = re.exec(input)
  while (match !== null) {
    const token = match[0].replace(/[。.,;！!)）\]】}》]+$/, '')
    const start = match.index
    const end = re.lastIndex
    // Rejected URL candidates are still boundaries between codes. Never
    // forward a label attached to an invalid address to a different host.
    const entry: PastedLink = { start, end: start + token.length, embedded: false }
    entries.push(entry)
    const before = input.slice(pos, start)
    pos = end
    match = re.exec(input)
    if (/[a-z0-9_@%/.\\-]$/i.test(before)) continue
    const bare = !/^(https?:\/\/|magnet:|ed2k:)/i.test(token)
    let url = bare ? 'https://' + token : token
    const host = hostOf(url)
    let platform = classify(host)
    if (/^magnet:/i.test(url)) platform = 'magnet'
    else if (/^ed2k:/i.test(url)) platform = 'ed2k'
    else if (!host || (bare && platform === 'direct')) continue
    else if (/(^|\.)(github\.com|githubusercontent\.com)$/i.test(host)) continue
    while (nextCode < codes.length && codes[nextCode].start < start) nextCode++
    const attached = codes[nextCode]
    if (attached && attached.start < entry.end && allowsLabel(platform, attached.value)) {
      const prefix = url.slice(0, url.length - (entry.end - attached.start)).replace(/[(（]+$/, '')
      if (beforeLabel(platform, prefix) && !/[?#&/%]/.test(input.slice(attached.start, entry.end))) {
        url = prefix
        entry.end = attached.start
      }
    }
    const copied = platform === 'tianyi' ? tianyiCopyLabel(url) : undefined
    if (copied) url = copied.url
    const pwd = /[?&#](?:pwd|passcode|password|pass)=([a-z0-9]{1,12})(?:[&#]|$)/i.exec(url)
    const provider = providers.find((p) => p.id === platform)
    const ali = platform === 'aliyun' ? aliyunShareRoute(url) : undefined
    if (platform === 'aliyun' && !ali) continue
    if (ali) url = ali.url
    const route = ali ?? publicShareRoute(url)
    const blocked = ali?.fast === true || platform === 'tianyi' && !route
    const embedded = blocked ? '' : route?.code || (provider && pwd ? pwd[1] : '')
    const code = embedded || copied?.code || ''
    entry.embedded = blocked || !!embedded || providerCode(platform, url)
    const label = provider ? provider.label : platform === 'magnet' ? '磁力' : platform === 'ed2k' ? 'ED2K' : '直链'
    entry.link = { url, platform, label, code, name: route?.id || (host ? leaf(url) : label) }
  }
  attachCodes(input, entries, codes)
  const links: Link[] = []
  for (const candidate of entries) {
    const link = candidate.link
    if (!link) continue
    const existing = links.find((v: Link) => v.url === link.url)
    if (!existing) {
      if (links.length < 100) links.push(link)
    } else if (!existing.code) existing.code = link.code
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
  if (link.platform === 'aliyun') {
    const ali = aliyunShareRoute(link.url)
    if (!ali || (ali.fast && link.code)) return undefined
  }
  const route = publicShareRoute(link.url)
  if (link.platform === 'tianyi' && !route && /[%(（访提密口]/.test(link.url)) return undefined
  if (route?.code && route.code !== link.code) return undefined
  const url = route ? route.url : link.code && /^[a-z0-9]{1,12}$/i.test(link.code) ?
    link.url.replace(/[?#](?:pwd|passcode|password|pass)=([a-z0-9]{1,12})$/i,
      (whole: string, code: string) => code === link.code ? '' : whole) : link.url
  if (!route && (/[?#]/.test(url) || url !== link.url && !beforeLabel(link.platform, url))) return undefined
  const entry: Link = { url, name: link.name, label: link.label, platform: link.platform, code: link.code }
  return publicHistory(entry) ? entry : undefined
}

// Deep links can carry a literal plus or percent sequence inside an already
// decoded JSON field. Never URL-decode that field a second time.
export function validShareCode(platform: string, code: string): boolean {
  if (typeof code !== 'string') return false
  if (platform === 'wopan') return /^[a-z0-9_-]{1,32}$/i.test(code)
  return platform === 'quark' || platform === 'uc' ?
    /^[a-z0-9._+%~-]{1,128}$/i.test(code) : /^[a-z0-9]{1,12}$/i.test(code)
}

export function correctShareCode(link: Link, raw: string, manual: boolean = false): Link | undefined {
  const clean = libraryLink(link)
  const code = raw.trim()
  if (clean && (aliyunShareRoute(clean.url)?.fast || clean.platform === 'tianyi' && !tianyiShareRoute(clean.url))) return undefined
  if (!clean || !(manual && !code) && !validShareCode(clean.platform, code)) return undefined
  clean.code = code
  clean.alias = link.alias
  if (manual) clean.manualCode = true
  return clean
}

// A corrected URL no longer contains its original ?pwd=. Match the input
// address, not the shortened display label or the position in the list.
export function retainShareCodes(links: Link[], addresses: string[], previous: Link[]): Link[] {
  const edits = new Map<string, Link>()
  previous.forEach((item: Link, i: number) => {
    if (item.manualCode && addresses[i]) edits.set(addresses[i], item)
  })
  return links.map((item: Link) => {
    const edited = edits.get(item.url)
    if (!edited || edited.platform !== item.platform) return item
    const clean = correctShareCode(item, edited.code, true)
    return clean?.url === edited.url ? clean : item
  })
}

export function publicHistory(link: Link): boolean {
  const host = hostOf(link.url)
  if (!host || link.platform === 'direct' || classify(host) !== link.platform || link.url.length > 512) return false
  // A literal escaped "#" in an ID is fine. A hidden query or fragment
  // assignment is not a public ID and cannot go to preferences or backups.
  if (/%(?:25)*(?:3f|23|26)(?:[a-z0-9_.+-]|%[a-f0-9]{2}){1,64}(?:=|%(?:25)*3d)/i.test(link.url)) return false
  if (link.platform === 'aliyun') {
    const route = aliyunShareRoute(link.url)
    return !!route && route.url === link.url && (!route.fast || !link.code)
  }
  if ((link.platform === 'c139' || link.platform === 'feijipan') && /%(?:23|3f)/i.test(link.url)) return false
  if (!link.url.includes('?') && !link.url.includes('#')) return true
  return publicShareRoute(link.url)?.url === link.url
}
