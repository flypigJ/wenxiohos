export interface Piece {
  source: string
  offset: number
  length: number
  init: boolean
}

export class Playlist {
  variant: string = ''
  pieces: Piece[] = []
  extension: string = '.ts'
}

export function publicIP(ip: string): boolean {
  // Only globally routed IPv4/IPv6. In particular, reject mapped private IPv4,
  // documentation ranges, multicast, tunneling and local link addresses.
  if (ip.includes(':')) {
    return /^[23][0-9a-f]{3}:[a-f0-9:]+$/i.test(ip) && !/^(?:2001:(?:0*:|0?db8:)|2002:)/i.test(ip)
  }
  const bytes = ip.split('.').map((part: string) => Number(part))
  if (bytes.length !== 4 || !bytes.every((n: number) => Number.isInteger(n) && n >= 0 && n <= 255)) return false
  const first = bytes[0]
  const second = bytes[1]
  if (first === 0 || first === 10 || first === 127 || first >= 224 ||
    first === 100 && second >= 64 && second <= 127 ||
    first === 169 && second === 254 || first === 172 && second >= 16 && second <= 31 ||
    first === 192 && [0, 168].includes(second) ||
    first === 198 && [18, 19].includes(second) ||
    first === 198 && second === 51 && bytes[2] === 100 ||
    first === 203 && second === 0 && bytes[2] === 113) return false
  return true
}

export function hlsHost(url: string): string {
  const m = /^https:\/\/([a-z0-9.-]+)(?:[/?]|$)/i.exec(url)
  if (!m || !/\.[a-z]{2,63}$/i.test(m[1]) || /[\x00-\x20\\]/.test(url) ||
    /\.(?:test|local|lan|localhost|arpa|internal|home)$/i.test(m[1])) {
    throw new Error('HLS 仅支持公开 HTTPS 地址和默认端口')
  }
  return m[1].toLowerCase()
}

export function relative(base: string, raw: string): string {
  const host = hlsHost(base)
  const ref = raw.split('#')[0]
  if (!ref || ref.length > 8192 || /[\x00-\x20\\]/.test(ref)) throw new Error('无效的 HLS 地址')
  if (ref.startsWith('//') || /^[a-z][a-z0-9+.-]*:/i.test(ref)) {
    const absolute = ref.startsWith('//') ? 'https:' + ref : ref
    if (hlsHost(absolute) !== host) throw new Error('暂不下载其他域名的分片')
    return absolute
  }
  const root = 'https://' + host
  const original = base.slice(root.length).split('?')[0]
  if (ref.startsWith('?')) return root + original + ref
  const slash = original.lastIndexOf('/')
  const path = ref.startsWith('/') ? ref : (slash < 0 ? '/' : original.slice(0, slash + 1)) + ref
  const query = path.indexOf('?')
  const parts = (query < 0 ? path : path.slice(0, query)).split('/')
  const segments: string[] = []
  for (const part of parts) {
    if (part === '..') segments.pop()
    else if (part !== '.' && part !== '') segments.push(part)
  }
  return root + '/' + segments.join('/') + (query < 0 ? '' : path.slice(query))
}

function piece(base: string, raw: string, range: string, initial: boolean, previous: Piece | undefined): Piece {
  const source = relative(base, raw)
  let offset = 0
  let length = 0
  if (range) {
    const m = /^(\d+)(?:@(\d+))?$/.exec(range)
    if (!m) throw new Error('分片字节范围无效')
    length = Number(m[1])
    if (m[2]) offset = Number(m[2])
    else if (previous && previous.source === source && previous.length > 0) offset = previous.offset + previous.length
    else throw new Error('分片缺少起始偏移')
    if (!Number.isSafeInteger(offset + length) || length < 1 || length > 128 * 1024 * 1024) {
      throw new Error('分片长度超出范围')
    }
  }
  return { source: source, offset: offset, length: length, init: initial }
}

export function playlist(base: string, body: string): Playlist {
  const lines = body.trim().split(/\r?\n/)
  if (lines[0].trim() !== '#EXTM3U') throw new Error('服务器未返回 M3U8 播放列表')
  const plan = new Playlist()
  let metric = -1
  let candidate = -1
  let range = ''
  let ended = false
  let media = false
  let seenVariant = false
  for (const raw of lines) {
    const line = raw.trim()
    if (!line) continue
    if (/^#EXT-X-(?:SESSION-)?KEY:/.test(line)) {
      if (!/^#EXT-X-KEY:METHOD=NONE$/.test(line)) throw new Error('不支持加密或 DRM 播放列表')
    } else if (line.startsWith('#EXT-X-STREAM-INF:')) {
      seenVariant = true
      candidate = /[,\:]AUDIO=/.test(line) ? -1 : Number(/(?:[:,])BANDWIDTH=(\d+)/.exec(line)?.[1] || 0)
    } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
      range = line.slice('#EXT-X-BYTERANGE:'.length)
    } else if (line.startsWith('#EXT-X-MAP:')) {
      const uri = /[:,]URI="([^"]+)"/.exec(line)?.[1]
      if (!uri || plan.pieces.length > 0) throw new Error('不支持切换初始化分片')
      const bounds = /[:,]BYTERANGE="([^"]+)"/.exec(line)?.[1] || ''
      plan.extension = '.mp4'
      plan.pieces.push(piece(base, uri, bounds, true, undefined))
    } else if (line === '#EXT-X-ENDLIST') {
      ended = true
    } else if (line.startsWith('#EXTINF:')) {
      media = true
    } else if (line === '#EXT-X-DISCONTINUITY' || line === '#EXT-X-GAP') {
      throw new Error('播放列表含中断或缺失分片')
    } else if (!line.startsWith('#')) {
      if (seenVariant) {
        if (candidate > metric) {
          plan.variant = relative(base, line)
          metric = candidate
        }
        candidate = -1
      } else {
        if (!media || ended) throw new Error('播放列表分片格式不正确')
        if (plan.pieces.length >= 20000) throw new Error('分片数量超出上限')
        const prev = plan.pieces.length ? plan.pieces[plan.pieces.length - 1] : undefined
        plan.pieces.push(piece(base, line, range, false, prev))
        media = false
        range = ''
      }
    }
  }
  if (seenVariant) {
    if (!plan.variant || plan.pieces.length) throw new Error('不支持分离音轨或混合列表')
  } else {
    if (!ended) throw new Error('暂不支持直播或仍在更新的播放列表')
    if (!plan.pieces.some((p: Piece) => !p.init) || media) throw new Error('播放列表不完整')
  }
  return plan
}
