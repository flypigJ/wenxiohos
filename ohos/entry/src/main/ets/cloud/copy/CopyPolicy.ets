import { baiduMedia, providerContent } from '../ContentLinks'
import { DriveFile } from '../Files'
import { validName } from '../uploads/UploadFile'

// Preserve a provider's explicit throttle signal through all source readers.
// A timeout or generic "retry later" is still an ordinary read error.
export function copyRateLimited(message: string): boolean {
  return ['rate-limit', 'HTTP 429', '服务返回 HTTP 429', '请求过于频繁，请稍后重试', '请求过于频繁，请稍后再试',
    '123 请求过于频繁，请稍后重试', '服务限流，请稍后重试', '网盘请求过于频繁，请稍后核对目标目录'].includes(message)
}

// Only an already-authorized original returned by Personal.direct can enter
// the reader. Login cookies have a stricter host policy than anonymous CDNs.
function cookieTarget(platform: string, url: string): boolean {
  if (platform === 'quark') return providerContent(url, ['quark.cn'])
  if (platform === 'uc') return providerContent(url, ['uc.cn'])
  if (platform === 'baidu') return baiduMedia(url)
  if (platform === 'pan115') return providerContent(url, ['115.com', '115cdn.com', '115cdn.net', '115cdn.cn'])
  if (platform === 'weiyun') return providerContent(url, ['weiyun.com', 'weiyun.cn', 'qq.com', 'qq.net', 'gtimg.com'])
  return false
}

export function checkCopyTarget(platform: string, url: string, headers: Record<string, string>): void {
  const host = /^https:\/\/([a-z0-9.-]{1,253})(?::443)?\//i.exec(url)?.[1]?.toLowerCase() ?? ''
  if (!/\.[a-z]{2,24}$/.test(host) || /\.(?:internal|local|localhost|lan|home|arpa|invalid)$/.test(host) ||
    !providerContent(url, [host])) throw new Error('copy-reply')
  let decoded = ''
  try { decoded = decodeURIComponent(url) } catch { throw new Error('copy-reply') }
  if (/[\x00-\x1f\x7f\\]|[?&](?:authorization|cookie|apptoken|access_token|refresh_token|bduss|stoken|__puus?)=/i.test(decoded) ||
    /\.(?:m3u8|mpd)(?:$|[?#])/i.test(decoded)) throw new Error('copy-reply')
  for (const key of Object.keys(headers)) {
    if (!/^(?:user-agent|origin|referer|cookie|accept|accept-language|accept-encoding|content-transfer-encoding)$/i.test(key) ||
      /[\x00-\x1f\x7f]/.test(headers[key]) || (/^cookie$/i.test(key) && !cookieTarget(platform, url))) {
      throw new Error('copy-reply')
    }
  }
}

function copyEntry(file: DriveFile): boolean {
  return !file.space && !file.readOnly && !file.downloadBlocked && !!file.id && !file.id.startsWith('@') &&
    file.id.length <= 8192 && !/[\x00-\x1f\x7f]/.test(file.id) && validName(file.name)
}

// The scoped ID is only a local locator. The copy reader must enumerate
// @spaces and every ancestor again before handing it back to the adapter.
function familyNode(platform: string, space: string, item: DriveFile, root: boolean, folder: boolean): boolean {
  if (item.readOnly !== true || !!item.space !== root || item.folder !== folder || item.spaceId !== space ||
    item.downloadBlocked || item.restoreBlocked || item.download || !item.name || item.name.length > 1024 ||
    /[\x00-\x1f\x7f]/.test(item.name)) return false
  if (root) return item.id === space
  const prefix = space + (folder ? ':d:' : ':f:')
  if (!item.id || !item.id.startsWith(prefix)) return false
  const raw = item.id.slice(prefix.length)
  return platform === 'tianyi' ? /^[1-9]\d{0,31}$/.test(raw) : /^[a-zA-Z0-9_-]{1,256}$/.test(raw) && raw !== '0'
}

export function familyCopyPath(platform: string, path: DriveFile[]): boolean {
  if (!['c139', 'tianyi', 'wopan'].includes(platform) || !path.length || path.length > 64) return false
  const space = path[0].id
  const prefix = '@' + platform + ':'
  if (!space || !space.startsWith(prefix)) return false
  const home = space.slice(prefix.length)
  if (platform === 'tianyi' ? !/^[1-9]\d{0,31}$/.test(home) : !/^[a-zA-Z0-9_-]{1,128}$/.test(home) || home === '0') {
    return false
  }
  const seen = new Set<string>()
  for (let i = 0; i < path.length; i++) {
    const step = path[i]
    if (!familyNode(platform, space, step, i === 0, true) || seen.has(step.id)) return false
    seen.add(step.id)
  }
  return true
}

// A family locator only lives as long as its original listing and account.
export function familySnapshot(path: DriveFile[]): DriveFile[] {
  return path.map((dir: DriveFile): DriveFile => ({
    id: dir.id, name: dir.name, folder: true, space: dir.space, spaceId: dir.spaceId,
    bytes: 0, modified: dir.modified, readOnly: true, download: ''
  }))
}

export async function recheckFamilyPath(platform: string, path: DriveFile[],
  list: (parent: string) => Promise<DriveFile[]>): Promise<void> {
  if (!familyCopyPath(platform, path)) throw new Error('copy-denied')
  let parent = '@spaces'
  for (const dir of path) {
    const rows = await list(parent)
    const found = rows.filter((row: DriveFile) => row.id === dir.id)
    if (found.length !== 1 || found[0].name !== dir.name || found[0].modified !== dir.modified) throw new Error('copy-changed')
    if (!familyNode(platform, path[0].id, found[0], parent === '@spaces', true)) throw new Error('copy-denied')
    parent = dir.id
  }
}

// Shares and cold-start recovery deliberately use the two-argument form.
export function copySelection(file: DriveFile, platform: string = '', familyPath?: DriveFile[]): boolean {
  if (familyPath?.length && (familyPath[0].id.startsWith('@') || familyPath[0].spaceId?.startsWith('@'))) {
    if (!familyCopyPath(platform, familyPath) || typeof file.folder !== 'boolean' ||
      !familyNode(platform, familyPath[0].id, file, false, file.folder) || !validName(file.name) ||
      !Number.isSafeInteger(file.bytes) || file.bytes < 0) return false
    if (file.folder) return familyPath.length < 64 && !familyPath.some((dir: DriveFile) => dir.id === file.id)
    if (/\.(?:m3u8|mpd)$/i.test(file.name) || file.exactBytes === false || !file.bytes) return false
    if (platform === 'wopan') return !!file.grant && /^[0-9a-f]{64}$/.test(file.contentRevision ?? '')
    return Number.isSafeInteger(file.modified) && (file.modified ?? 0) > 0
  }
  return file.folder ? copyEntry(file) : copyable(file, platform)
}

export function copyable(file: DriveFile, platform: string = ''): boolean {
  if (file.folder || !copyEntry(file) || /\.(?:m3u8|mpd)$/i.test(file.name) ||
    !Number.isSafeInteger(file.bytes) || file.bytes < 0) return false
  if (file.exactBytes !== false && file.bytes > 0) return true
  // CTFile folder rows omit the length. A declared empty file is never a
  // measurement candidate, and rounded listings are not upload lengths.
  return platform === 'ctfile' && file.bytes === 0 && file.exactBytes === undefined ||
    file.exactBytes === false && ['lanzou', 'ilanzou', 'feijipan', 'ctfile'].includes(platform)
}

export function checkCopyContent(name: string, type: string, bytes: ArrayBuffer, first: boolean): void {
  const json = /\.json$/i.test(name)
  const html = /\.html?$/i.test(name)
  if (/mpegurl|dash\+xml|smoothstreaming|multipart\/byteranges/.test(type) ||
    (!html && /^(?:text\/html|application\/xhtml\+xml)$/.test(type)) ||
    (!json && /(?:\/|\+)json$/.test(type))) throw new Error('copy-reply')
  if (!first) return
  // An interstitial can be served as application/octet-stream, even with a
  // correct range length. Inspect only the first bounded prefix, never log it.
  const prefix = new Uint8Array(bytes, 0, Math.min(bytes.byteLength, 8192))
  let text = ''
  for (let i = 0; i < prefix.length; i++) {
    if (prefix[i]) text += String.fromCharCode(prefix[i])
  }
  const start = text.replace(/^(?:\xef\xbb\xbf|\xff\xfe|\xfe\xff)?\s*/, '')
  if (/^#EXTM3U\b|^(?:<\?xml[^>]*>\s*)?<(?:MPD|SmoothStreamingMedia|Error)\b/i.test(start) ||
    (!html && /^(?:<!--[\s\S]*?-->\s*)*<(?:!DOCTYPE\s+html|html|head|script|body|title|form|meta)\b/i.test(start)) ||
    (/^[\[{]/.test(start) && (!json && /^\s*(?:\{\s*["}]|\[\s*(?:["{\]]|true|false|null))/.test(start) ||
      /"(?:error|err(?:no|orCode)|error_code|error_description)"\s*:|"(?:code|status)"\s*:\s*"?-?[45]\d\d\b/i.test(start)))) {
    throw new Error('copy-reply')
  }
}
