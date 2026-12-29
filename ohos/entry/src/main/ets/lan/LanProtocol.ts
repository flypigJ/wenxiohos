export const MAX_FILE = 2147483648
export const MAX_TEXT = 16384
export const MAX_HEADER = 16384

export interface LanRequest {
  method: string
  path: string
  length: number
  token: string
}

export function privateIp(address: string): boolean {
  const fields = address.split('.')
  if (fields.length !== 4 || fields.some((part: string) => !/^(0|[1-9][0-9]{0,2})$/.test(part) || Number(part) > 255)) {
    return false
  }
  return fields[0] === '10' || (fields[0] === '192' && fields[1] === '168') ||
    (fields[0] === '172' && Number(fields[1]) >= 16 && Number(fields[1]) <= 31)
}

export function sameLan(a: string, b: string, prefix: number): boolean {
  if (!privateIp(a) || !privateIp(b) || prefix < 8 || prefix > 32) {
    return false
  }
  const first = a.split('.')
  const second = b.split('.')
  for (let i = 0; i < 4 && prefix > 0; i++) {
    const shift = Math.max(0, 8 - prefix)
    if ((Number(first[i]) >> shift) !== (Number(second[i]) >> shift)) {
      return false
    }
    prefix -= 8
  }
  return true
}

export function safeUploadName(value: string): string {
  const name = decodeURIComponent(value).trim()
  if (name === '' || name === '.' || name === '..' || /[\\/\x00-\x1f\x7f]/.test(name) ||
    encodeURIComponent(name).replace(/%[a-f0-9]{2}/gi, '_').length > 200) {
    throw new Error('文件名无效')
  }
  return name
}

export function readRequest(head: string, host: string): LanRequest {
  const lines = head.split('\r\n')
  const parts = lines[0].split(' ')
  if (parts.length !== 3 || parts[2] !== 'HTTP/1.1' || (parts[0] !== 'GET' && parts[0] !== 'POST')) {
    throw new Error('请求格式无效')
  }
  const fields = new Map<string, string>()
  for (let i = 1; i < lines.length; i++) {
    const colon = lines[i].indexOf(':')
    const key = lines[i].slice(0, colon).toLowerCase()
    if (colon < 1 || !/^[a-z0-9_-]+$/.test(key) || fields.has(key)) {
      throw new Error('请求头无效')
    }
    fields.set(key, lines[i].slice(colon + 1).trim())
  }
  if (fields.get('host') !== host || fields.has('transfer-encoding') ||
    (fields.has('origin') && fields.get('origin') !== 'http://' + host)) {
    throw new Error('仅支持同源浏览器请求')
  }
  const count = fields.get('content-length') ?? (parts[0] === 'GET' ? '0' : '')
  if (!/^\d{1,10}$/.test(count) || Number(count) > MAX_FILE || (parts[0] === 'GET' && Number(count) !== 0)) {
    throw new Error('请求大小无效')
  }
  return { method: parts[0], path: parts[1], token: fields.get('x-wenxi') ?? '', length: Number(count) }
}

export function headerEnd(data: Uint8Array, start: number): number {
  for (let i = Math.max(0, start - 3); i <= data.length - 4 && i < MAX_HEADER; i++) {
    if (data[i] === 13 && data[i + 1] === 10 && data[i + 2] === 13 && data[i + 3] === 10) {
      return i
    }
  }
  return -1
}
