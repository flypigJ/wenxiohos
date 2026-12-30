// AGPL-3.0-only. UC web playable downloads (lib/data/providers/uc.dart)
// have a distinct length, filename and identity from the selected original.
import { rcp } from '@kit.RemoteCommunicationKit'
import { DriveFile, exactLength, QuarkMetadata, ticketLength } from './Files'
import { publicAllowed, publicContent } from './ContentLinks'

export interface UcQuality {
  resolution: string
  width: number
  height: number
  size: number
}

interface UcInfo {
  fid?: string
  url?: string
  width?: number | string
  height?: number | string
  size?: number | string
  hls_type?: string
  format?: string
  file_format?: string
}

interface UcTrack {
  fid?: string
  resolution?: string
  accessable?: boolean | number | string
  trans_status?: string
  supports_format?: string
  video_info?: UcInfo
}

export interface UcMedia extends QuarkMetadata {
  fid?: string
  video_list?: UcTrack[]
}

export interface UcVersion {
  quality: UcQuality
  url: string
}

const ucRanks: string[] = ['low', 'normal', 'high', 'super', '2k', '4k']
const ucLabels: string[] = ['流畅', '标清', '高清', '超清', '2K', '4K']
const invalidUc = '网盘未返回可核验的文件，请稍后重试'

export function ucVideo(file: DriveFile): boolean {
  return !file.folder && !file.space && !file.readOnly && !file.downloadBlocked &&
    typeof file.id === 'string' && /^[a-zA-Z0-9_-]{1,512}$/.test(file.id) && file.id !== '0' &&
    typeof file.name === 'string' && !/[\x00-\x1f\x7f\/\\]/.test(file.name) &&
    Number.isSafeInteger(file.bytes) && file.bytes >= 0 && !(file.bytes === 0 && file.exactBytes === true) &&
    /\.(?:mp4|mkv|avi|mov|flv|ts|m3u8|m4v|webm|wmv)$/i.test(file.name)
}

export function ucLabel(quality: UcQuality): string {
  return ucLabels[ucRanks.indexOf(quality.resolution)]
}

export function ucFilename(name: string, quality: UcQuality): string {
  const suffix = '（' + ucLabel(quality) + ' ' + quality.width + '×' + quality.height + '）.mp4'
  // Keep the quality visible after Queue's 64-character filename limit.
  let stem = name.slice(0, name.lastIndexOf('.')).replace(/[?#\/\\]/g, '_').trim()
  stem = stem.slice(0, 64 - suffix.length).replace(/[\ud800-\udbff]$/, '')
  return (stem || '视频') + suffix
}

function ucAddress(url: string, mp4: boolean): boolean {
  if (!publicContent('uc', url)) return false
  try {
    const decoded = decodeURIComponent(url)
    if (/[?&](?:__pus|__puus|__pugs|__puuid|pwd|authorization|cookie|access_token|refresh_token)=/i.test(decoded)) return false
    return !mp4 || !/\.m3u8(?:[?#]|$)|[?&](?:format|type)=m3u8(?:&|$)/i.test(decoded)
  } catch { return false }
}

export function ucAllowed(input: Object): boolean {
  if (!input || typeof input !== 'object' || Array.isArray(input) || !publicAllowed(input)) return false
  const row = input as Record<string, Object>
  if (row['status'] !== undefined && row['status'] !== 200 && row['status'] !== '200' &&
    row['status'] !== 0 && row['status'] !== '0') return false
  for (const key of ['success', 'state', 'accessible', 'accessable']) {
    const field = row[key]
    if (field !== undefined && field !== true && field !== 1 && field !== 'true' && field !== '1') return false
  }
  for (const key of ['code', 'errno', 'error_code']) {
    if (row[key] !== undefined && row[key] !== 0 && row[key] !== '0') return false
  }
  return true
}

function ucChoice(row: UcTrack, fid: string): UcVersion | undefined {
  if (!ucAllowed(row) || row.accessable === undefined || row.fid !== undefined && row.fid !== fid ||
    typeof row.resolution !== 'string' || !ucRanks.includes(row.resolution) ||
    row.trans_status !== undefined && row.trans_status !== 'success' || row.supports_format !== 'mp4') return undefined
  const info = row.video_info
  if (!info || !ucAllowed(info) || info.fid !== undefined && info.fid !== fid ||
    info.hls_type !== undefined && info.hls_type !== 'none' ||
    info.format !== undefined && info.format !== 'mp4' || info.file_format !== undefined && info.file_format !== 'mp4' ||
    !info.url || !ucAddress(info.url, true)) return undefined
  const width = exactLength(info.width)
  const height = exactLength(info.height)
  const size = exactLength(info.size)
  if (!width || !height || width > 32768 || height > 32768 || !size) return undefined
  return { url: info.url, quality: { resolution: row.resolution, width, height, size } }
}

export function ucSelect(data: UcMedia, file: DriveFile, required?: UcQuality): UcVersion {
  // The one-fid endpoint can omit the echo. In that case insist on an
  // independently known original length matching its response.
  if (!ucVideo(file) || !ucAllowed(data) || data.fid !== undefined && data.fid !== file.id ||
    !Array.isArray(data.video_list) || data.video_list.length > 128) throw new Error('视频信息无效，请刷新后重试')
  const bytes = ticketLength(data, file, false)
  if (!data.fid && (!bytes || file.exactBytes === false || bytes !== file.bytes)) throw new Error(invalidUc)
  let best: UcVersion | undefined
  let rank = -1
  let duplicate = false
  for (const row of data.video_list) {
    const candidate = ucChoice(row, file.id)
    if (!candidate) continue
    const quality = candidate.quality
    if (required && required.resolution !== quality.resolution) continue
    const value = ucRanks.indexOf(quality.resolution)
    if (value > rank) {
      rank = value
      best = candidate
      duplicate = false
    } else if (value === rank) duplicate = true
  }
  if (!best || duplicate || required && (required.size !== best.quality.size ||
    required.width !== best.quality.width || required.height !== best.quality.height)) {
    throw new Error(required ? '所选画质已变化，请重新选择' : '暂无可下载的 MP4 版本，请稍后重试')
  }
  return best
}

function ucField(headers: rcp.ResponseHeaders, key: string): string {
  const names = Object.keys(headers).filter((name: string) => name.toLowerCase() === key)
  if (!names.length) return ''
  const raw = headers[names[0]]
  if (names.length === 1 && typeof raw === 'string' && raw.trim()) return raw.trim()
  if (names.length === 1 && Array.isArray(raw) && raw.length === 1 && typeof raw[0] === 'string' && raw[0].trim()) {
    return raw[0].trim()
  }
  throw new Error(invalidUc)
}

// A UC membership notice can itself be a valid MP4 with a matching API
// checksum. Read the object's real extent before giving its URL to a consumer.
export class UcContent {
  private client?: rcp.Session
  private stopped: boolean = false

  cancel(): void {
    this.stopped = true
    try { this.client?.cancel() } catch {}
  }

  async probe(url: string, headers: Record<string, string>, expected: number | undefined,
    video: boolean, mp4: boolean): Promise<number> {
    if (this.stopped || !ucAddress(url, mp4)) throw new Error(invalidUc)
    const fields: Record<string, string> = { 'Accept-Encoding': 'identity', 'Range': 'bytes=0-0' }
    for (const name of ['Cookie', 'Origin', 'Referer', 'User-Agent']) {
      if (headers[name]) fields[name] = headers[name]
    }
    const client = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 8000, transferMs: 12000 } }
    } })
    this.client = client
    try {
      const request = new rcp.Request(url, 'GET', fields)
      let used = 0
      request.destination = (bytes: ArrayBuffer): void => {
        if (this.stopped || used > 1) return
        used += bytes.byteLength
        if (used > 1) {
          try { client.cancel(request) } catch {}
        }
      }
      let response: rcp.Response
      try { response = await client.fetch(request) }
      catch { throw new Error(invalidUc) }
      if (this.stopped || used !== 1) throw new Error(invalidUc)
      const h = response.headers
      const encoding = ucField(h, 'content-encoding').toLowerCase()
      const type = ucField(h, 'content-type').toLowerCase().split(';')[0].trim()
      const length = ucField(h, 'content-length')
      const range = ucField(h, 'content-range')
      if (encoding && encoding !== 'identity' || length && length !== '1' ||
        mp4 && type && !/^(?:video\/(?:mp4|x-m4v)|(?:application|binary)\/(?:octet-stream|mp4))$/.test(type) ||
        video && type && !/^(?:video\/[\w.+-]+|(?:application|binary)\/(?:octet-stream|mp4|x-matroska))$/.test(type)) {
        throw new Error(invalidUc)
      }
      const total = response.statusCode === 206 ? exactLength(/^bytes 0-0\/(\d+)$/i.exec(range)?.[1]) :
        response.statusCode === 200 && !range && length === '1' ? 1 : undefined
      if (!total) throw new Error(invalidUc)
      if (expected !== undefined && expected !== total) throw new Error('网盘返回的内容与所选文件大小不一致')
      return total
    } finally {
      this.client = undefined
      client.close()
    }
  }
}
