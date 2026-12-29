// A grant is a single object PUT. Do not reuse browser state, resolve
// arbitrary redirects, accept arbitrary ports or change the signed query.
function storageAddress(host: string, path: string): boolean {
  if (!host.split('.').every((label: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return false
  if (/^(?:api|auth|user|www|share|openapi|passport|login|my)\./.test(host)) return false
  const decoded = decodeURIComponent(path)
  return !!decoded && !/^(?:\/|api\/|webapi\/|b\/api\/|hcy\/file\/|(?:adrive\/)?v\d+\/file\/)/i.test(decoded) &&
    !/(?:^|\/)\.\.?(?:\/|$)|[?#\\\x00-\x1f\x7f]|%(?:25|2e|2f|5c|3f|23|00)/i.test(decoded)
}

export function verifyUploadURL(platform: string, url: string, access: string,
  part: number = 0, upload: string = ''): void {
  if (!url || !access || url.length > 16384 || /[\s\\#\x00-\x1f\x7f]/.test(url)) throw new Error('host')
  const parsed = /^https:\/\/([a-z0-9.-]{1,253})(?::443)?\/([^?]+)\?(.+)$/i.exec(url)
  if (!parsed) throw new Error('host')
  const host = parsed[1].toLowerCase()
  if (platform === 'aliyun') {
    if (!/^[a-z0-9-]+\.oss-[a-z0-9-]+\.aliyuncs\.com$/.test(host) &&
      !/\.(?:alicloudccp|aliyundrive|alipan)\.com$/.test(host)) throw new Error('host')
  } else if (platform === 'c139') {
    if (!/\.(?:yun|caiyun)\.139\.com$/.test(host)) throw new Error('host')
  } else if (platform === 'pan123') {
    if (!/\.123pan\.(?:cn|com)$/.test(host)) throw new Error('host')
  } else throw new Error('host')
  let signed = false
  const keys = new Set<string>()
  try {
    const decoded = decodeURIComponent(url)
    if (!storageAddress(host, parsed[2]) || /[\x00-\x1f\x7f\\]/.test(decoded) ||
      url.includes(access) || decoded.includes(access)) throw new Error('host')
    if (platform === 'c139') {
      for (const entry of access.split(';')) {
        const secret = entry.slice(entry.indexOf('=') + 1).trim().replace(/^Basic\s+/i, '')
        if (secret.length >= 8 && decoded.includes(secret)) throw new Error('host')
      }
    }
    for (const pair of parsed[3].split('&')) {
      const pos = pair.indexOf('=')
      if (pos <= 0) throw new Error('host')
      const key = decodeURIComponent(pair.slice(0, pos)).toLowerCase()
      const value = decodeURIComponent(pair.slice(pos + 1))
      if (!/^[a-z0-9_.-]+$/.test(key) || keys.has(key) || /^(?:cookie|authorization|bearer|access[_-]?token|refresh[_-]?token|password|secretaccesskey)$/.test(key)) {
        throw new Error('host')
      }
      keys.add(key)
      if (key === 'partnumber' && part && value !== String(part)) throw new Error('reply')
      if (key === 'uploadid' && upload && value !== upload) throw new Error('reply')
      if (['signature', 'x-amz-signature', 'x-oss-signature', 'sign'].includes(key) && value) signed = true
      if (platform === 'c139' && ['ticket', 'token'].includes(key) && value) signed = true
    }
  } catch (err) {
    throw new Error((err as Error).message === 'reply' ? 'reply' : 'host')
  }
  if (!signed) throw new Error('host')
}

// A CTFile workspace grant is distinct from its exchange cookie. Never
// forward authentication to the object node, even if it has a valid suffix.
export function ctUploadURL(url: string, cookie: string): string {
  const parsed = /^https:\/\/([a-z0-9.-]{1,253})(?::443)?\/([^?]+)/i.exec(url)
  if (!parsed || !parsed[1].toLowerCase().endsWith('.ctfile.com') ||
    !cookie || url.length > 8192 || /[\s#\\\x00-\x1f\x7f]/.test(url)) throw new Error('host')
  try {
    const decoded = decodeURIComponent(url)
    const token = cookie.slice(cookie.indexOf('=') + 1)
    if (!storageAddress(parsed[1].toLowerCase(), parsed[2]) || !token || decoded.includes(token) || url.includes(token) ||
      /[\x00-\x1f\x7f\\]|\/\.\.?(?:\/|\?|$)|[?&](?:hash|path|contentlength|ctfile_session|authorization|access_token|cookie)=/i.test(decoded)) {
      throw new Error('host')
    }
    return url
  } catch { throw new Error('host') }
}
