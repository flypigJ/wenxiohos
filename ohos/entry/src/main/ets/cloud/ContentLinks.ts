// Returned thumbnails are untrusted metadata. ArkUI's Image never receives
// account headers or a fallback URL for the original file.
const providerHosts: Record<string, string[]> = {
  'pan115': ['115.com', '115cdn.com', '115cdn.net', '115sha1.com'],
  'baidu': ['pan.baidu.com', 'pcs.baidu.com', 'baidupcs.com'],
  'quark': ['quark.cn', 'uc.cn'],
  'uc': ['uc.cn'],
  'xunlei': ['xunlei.com'],
  'pan123': ['123pan.com', '123pan.cn'],
  'guangya': ['guangyapan.com'],
  'aliyun': ['aliyundrive.com', 'alipan.com', 'alicloudccp.com'],
  'c139': ['yun.139.com', 'caiyun.139.com'],
  'tianyi': ['189.cn'],
  'ilanzou': ['ilanzou.com'],
  'weiyun': ['weiyun.com'],
  'wopan': ['pan.wo.cn', 'panservice.mail.wo.cn'],
  'lanzou': ['lanzou.com', 'lanzous.com', 'lanzoux.com', 'woozooo.com'],
  'ctfile': ['ctfile.com', 'ctfile.cn', '400gb.com', '545c.com', 'pipipan.com'],
  'feijipan': ['feijipan.com'],
  'pikpak': ['mypikpak.com', 'mypikpak.net']
}

export function lanzouHost(host: string): boolean {
  return typeof host === 'string' && host.length <= 253 &&
    /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*lanzou[sxuitjwyleboq]?\.com$/.test(host)
}

export function providerContent(url: string, roots: string[]): boolean {
  if (!url || typeof url !== 'string' || url.length > 8192 || /[\s\\#\x00-\x1f\x7f]/.test(url)) return false
  const host = /^https:\/\/([a-z0-9.-]{1,253})(?::443)?\//i.exec(url)?.[1]?.toLowerCase()
  if (!host || !host.split('.').every((label: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) {
    return false
  }
  return roots.some((root: string) => host === root || host.endsWith('.' + root))
}

// Some personal drives sign objects on independent CDN domains. Only accept
// an opaque HTTPS ticket. Neither the login token nor a cookie is a CDN grant.
export function independentContent(url: string, token: string): string {
  const host = /^https:\/\/([a-z0-9.-]+)(?::443)?\//i.exec(url)?.[1]?.toLowerCase() ?? ''
  if (!/\.[a-z]{2,}$/.test(host) || /\.(?:localhost|local|internal)$/.test(host) ||
    !providerContent(url, [host])) return ''
  let value = url
  for (let depth = 0; depth < 3; depth++) {
    if (/[\x00-\x1f\x7f\\]|[?&;](?:app_?token|authorization|cookie|access_token|refresh_token|session|password)=/i.test(value) ||
      token && value.includes(token)) return ''
    if (!/%[0-9a-f]{2}/i.test(value)) return value === url && /%/.test(url) ? '' : url
    try { value = decodeURIComponent(value) } catch { return '' }
  }
  return ''
}

export function thumbnailUrl(platform: string, candidates: string[]): string | undefined {
  const roots = providerHosts[platform]
  if (!Array.isArray(roots)) return undefined
  for (const url of candidates) {
    if (!providerContent(url, roots)) continue
    try {
      const decoded = decodeURIComponent(url)
      if (/[\x00-\x1f\x7f\\]|[?&](?:authorization|cookie|bduss(?:_bfess)?|bdstoken|stoken|sekey|__puus?|access_token|refresh_token|password|pwd|passcode|session|seid)=/i.test(decoded)) continue
      return url
    } catch {}
  }
  return undefined
}

export function baiduThumbnail(row: Record<string, Object>): string | undefined {
  const thumbs = row['thumbs'] as Record<string, string>
  return thumbnailUrl('baidu', [thumbs?.['url3'] ?? '', thumbs?.['url2'] ?? '', thumbs?.['url1'] ?? ''])
}

export function baiduMedia(url: string): boolean {
  // Do not send an account Cookie to public object-storage buckets.
  return providerContent(url, ['pan.baidu.com', 'pcs.baidu.com', 'baidupcs.com'])
}

// A denied page must not turn into an actionable row through a nested field.
// A share may permit saving while denying access to the original bytes,
// or vice versa. Do not use download flags as save permissions.
export function restoreAllowed(source: Object): boolean {
  const row = source as Record<string, Object>
  for (const key of ['can_save', 'canSave', 'allow_save', 'allowSave', 'can_transfer', 'canTransfer',
    'allow_transfer', 'allowTransfer', 'can_restore', 'canRestore', 'CanSave', 'CanTransfer']) {
    if (row[key] !== undefined && !['true', '1'].includes(String(row[key]).toLowerCase())) return false
  }
  for (const key of ['disable_save', 'disableSave', 'disable_transfer', 'disableTransfer',
    'disable_restore', 'disableRestore', 'DisableSave', 'DisableTransfer', 'forbid_save', 'forbid_transfer']) {
    if (row[key] !== undefined && !['false', '0'].includes(String(row[key]).toLowerCase())) return false
  }
  return true
}

export function publicAllowed(source: Object): boolean {
  const row = source as Record<string, Object>
  for (const key of ['downloadable', 'allowDownload', 'allow_download', 'can_download', 'canDownload', 'AllowDownload', 'CanDownload']) {
    if (row[key] !== undefined && !['true', '1'].includes(String(row[key]).toLowerCase())) return false
  }
  for (const key of ['DisableDownload', 'disableDownload', 'disable_download']) {
    if (row[key] !== undefined && !['false', '0'].includes(String(row[key]).toLowerCase())) return false
  }
  return true
}

// 123's DownloadUrl can also be a thumbnail, even on a regular file.
export function pan123Thumbnail(value: string): boolean {
  return /_(?:24_24|70_70)$/.test(value.split('?')[0]) ||
    /[?&]trade_key=123pan-thumbnail(?:&|$)/i.test(value)
}

export function publicContent(platform: string, value: string): string {
  const roots = platform === 'weiyun' ? ['weiyun.com', 'weiyun.cn'] : providerHosts[platform]
  if (!Array.isArray(roots) || !providerContent(value, roots)) return ''
  try {
    const decoded = decodeURIComponent(value)
    if (/[\x00-\x1f\x7f\\]|[?&](?:authorization|appToken|cookie|access_token|refresh_token|pass_?code(?:_token)?|password|pwd|share_pwd|share_token|session|g_tk|wyctoken)=/i.test(decoded)) return ''
    if (platform === 'pan123' || platform === 'aliyun') {
      if (pan123Thumbnail(decoded) || /_\d{1,4}_\d{1,4}$/.test(decoded.split('?')[0]) ||
        /\/(?:s|share|download-v2|preview|thumb(?:nail)?)(?:[/?]|$)/i.test(decoded) ||
        /[?&](?:w|h|height|width|thumbnail|preview|x-oss-process|params|resize)=/i.test(decoded)) return ''
    }
    return value
  } catch { return '' }
}
