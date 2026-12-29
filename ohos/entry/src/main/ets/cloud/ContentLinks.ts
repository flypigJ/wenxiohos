// Returned thumbnails are untrusted metadata. ArkUI's Image never receives
// account headers or a fallback URL for the original file.
const thumbnails: Record<string, string[]> = {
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

export function providerContent(url: string, roots: string[]): boolean {
  if (!url || typeof url !== 'string' || url.length > 8192 || /[\s\\#\x00-\x1f\x7f]/.test(url)) return false
  const host = /^https:\/\/([a-z0-9.-]{1,253})(?::443)?\//i.exec(url)?.[1]?.toLowerCase()
  if (!host || !host.split('.').every((label: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) {
    return false
  }
  return roots.some((root: string) => host === root || host.endsWith('.' + root))
}

export function thumbnailUrl(platform: string, candidates: string[]): string | undefined {
  const roots = thumbnails[platform]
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
