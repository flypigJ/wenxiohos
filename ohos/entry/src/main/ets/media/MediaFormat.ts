export interface MediaItem {
  url: string
  title: string
}

// The destination owns the attempt. Back can cancel an outstanding provider
// request before it supplies a URL. Only the current attempt can publish it.
export interface MediaOpening {
  current: () => boolean
  dismiss: () => void
  cancel?: () => void
  problem?: string
}

export type PrepareMedia = (attempt: MediaOpening) => Promise<void>

// Only the transfer queue can identify which local bytes are safe to decode.
export interface DownloadPlayback {
  bytes: number
  valid: () => boolean
  read: (offset: number, length: number, current: () => boolean) => Promise<ArrayBuffer>
}

// Only the queue may expose a completed local path. The preview observes
// its exact task in memory without keeping a signed URL or a page listener.
export const INLINE_DOCUMENT_LIMIT = 32 * 1024 * 1024

export interface DocumentProgress {
  state: 'running' | 'paused' | 'failed' | 'ready'
  received: number
  total: number
  path?: string
}

export interface DocumentReceipt {
  pending?: boolean
  read?: () => DocumentProgress | undefined
}

export type SaveOriginal = (index: number, document?: DocumentReceipt) => Promise<boolean>

// A ticket applies to just one attempt. Never merge it with an earlier
// request's credentials or put it in a playlist or preferences.
export interface MediaSourceTicket {
  // A sidecar can own a separate temporary file until its bounded read finishes.
  release?: () => void
  url: string
  headers: Record<string, string>
  bytes: number
  // Set only when the renewed original actually used Quark self transfer.
  fast?: boolean
  fastReason?: string
}

export type MediaRefresh = (current: () => boolean, register?: (cancel: () => void) => void,
  allowFast?: boolean) => Promise<MediaSourceTicket>

// Folder entries expose names and one-file resolvers. A playlist never
// contains an authorized URL, provider credentials or a reusable stream.
export interface FolderSource {
  title: string
  bytes: number
  refresh: MediaRefresh
  // Position in the original sorted listing, used only while binding actions.
  sourceIndex?: number
  // Only an unambiguous match from a read-only resolver may be automatic.
  automatic?: boolean
}

// A player only sees operations for the selected episode. It never needs the
// account, share identifier, provider file ID or the key used by the store.
export interface CloudMark {
  read: (duration?: number) => number
  write: (position: number, duration: number) => void
}

export interface FolderPlaylist {
  items: MediaItem[]
  initial: number
  episode: (index: number) => FolderSource | undefined
  subtitles: (index: number) => FolderSource[]
  progress?: (index: number) => CloudMark | undefined
}

export interface Caption {
  start: number
  end: number
  text: string
}

export function clock(ms: number): string {
  const all = Math.max(0, Math.floor(ms / 1000))
  const hours = Math.floor(all / 3600)
  const minutes = Math.floor(all / 60) % 60
  return (hours > 0 ? hours.toString() + ':' : '') + minutes.toString().padStart(2, '0') +
    ':' + (all % 60).toString().padStart(2, '0')
}

export function audioDisplayTitle(title: string): string {
  const name = title.trim()
  if (!name || /[/\\]/.test(name)) return '音频文件'
  const suffix = /\.(\w{1,16})$/.exec(name)
  if (!suffix || !mimeOf(suffix[1].toLowerCase()).startsWith('audio/')) return name
  return name.substring(0, name.lastIndexOf('.')).trim() || name
}

export function extension(title: string, url: string): string {
  // A literal '#01' or '?' in a drive filename is part of the title.
  // Only a source URL or URI path has a fragment or query to remove.
  const suffix = /^[^/\\]+\.(\w{1,16})$/.exec(title)
  if (suffix) return suffix[1].toLowerCase()
  const paths: string[] = [title, url]
  for (let p of paths) {
    const name = p.split('?')[0].split('#')[0].split('/').pop() ?? ''
    if (name.lastIndexOf('.') > 0) {
      return name.substring(name.lastIndexOf('.') + 1).toLowerCase()
    }
  }
  return ''
}

// Match the upstream document candidates. A .zip suffix can be a share
// rename, so the reader still checks the bytes before decoding any text.
const textSuffixes: Set<string> = new Set<string>(('txt text log csv tsv srt lrc conf config properties env vtt ass ssa ' +
  'gitignore gitattributes lock js mjs cjs jsx ts tsx py pyw sh bash zsh ps1 psm1 dart java kt kts c h cpp ' +
  'cc hpp cs go rs php rb lua swift sql json jsonc yaml yml xml html htm svg vue css scss ini toml bat cmd md markdown ' +
  'ets m3u nfo').split(' '))

export function textDocumentName(name: string): boolean {
  const base = (name.replace(/\\/g, '/').split('/').pop() ?? '').toLowerCase()
  const candidate = base.endsWith('.zip') ? base.slice(0, -4) : base
  const suffix = candidate.slice(candidate.lastIndexOf('.') + 1)
  // MPEG transport streams keep playback priority.
  if (suffix === 'ts' && !base.endsWith('.zip')) return false
  return ['readme', 'license', 'licence', 'makefile', 'dockerfile', '.bashrc', '.zshrc'].includes(candidate) ||
    textSuffixes.has(suffix)
}

// HarmonyOS UTD types are candidates only. Preview Kit still checks the
// individual local URI with canPreview before opening any Office file.
const officeTypes: Record<string, string> = {
  'ofd': 'general.ofd', 'doc': 'application/msword', 'xls': 'application/vnd.ms-excel',
  'ppt': 'application/vnd.ms-powerpoint', 'rtf': 'text/rtf',
  'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'xlsm': 'application/vnd.ms-excel.sheet.macroEnabled.12',
  'xlsb': 'application/vnd.ms-excel.sheet.binary.macroEnabled.12',
  'ods': 'application/vnd.oasis.opendocument.spreadsheet',
  'odt': 'application/vnd.oasis.opendocument.text',
  'odp': 'application/vnd.oasis.opendocument.presentation'
}

const mediaTypes: Record<string, string> = {
  'mp3': 'audio/mpeg', 'aac': 'audio/aac', 'flac': 'audio/flac', 'wav': 'audio/wav',
  'm4a': 'audio/mp4', 'ogg': 'audio/ogg', 'ape': 'audio/ape', 'opus': 'audio/opus',
  'amr': 'audio/amr', 'avi': 'video/x-msvideo', '3gp': 'video/3gpp', 'm4v': 'video/mp4', 'flv': 'video/x-flv',
  'mp4': 'video/mp4', 'mkv': 'video/x-matroska', 'mov': 'video/quicktime', 'wmv': 'video/x-ms-wmv',
  'm3u8': 'application/vnd.apple.mpegurl', 'webm': 'video/webm', 'ts': 'video/mp2t',
  'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'png': 'image/png', 'webp': 'image/webp',
  'bmp': 'image/bmp', 'gif': 'image/gif', 'heic': 'image/heic', 'avif': 'image/avif',
  'heif': 'image/heif', 'pdf': 'application/pdf'
}

export function officeFormat(ext: string): boolean {
  return typeof officeTypes[ext] === 'string'
}

export function mimeOf(ext: string): string {
  if (ext !== 'ts' && textSuffixes.has(ext)) return 'text/plain'
  if (officeFormat(ext)) return officeTypes[ext]
  return typeof mediaTypes[ext] === 'string' ? mediaTypes[ext] : 'application/octet-stream'
}

// Use the literal filename, never the signed URL or a query-like part of
// the filename. Search and the tap action must agree on the preview type.
export function filePreviewCategory(name: string): string {
  const dot = name.lastIndexOf('.')
  const ext = dot < 0 ? '' : name.slice(dot + 1).toLowerCase()
  const mime = mimeOf(ext)
  if (mime.startsWith('video/') || ext === 'm3u8') return 'video'
  if (mime.startsWith('audio/')) return 'audio'
  if (mime.startsWith('image/')) return 'image'
  if (ext === 'pdf' || officeFormat(ext) || textDocumentName(name)) return 'document'
  return ''
}

function parseTimestamp(input: string): number {
  const m = /^(?:(\d{1,4}):)?(\d{1,2}):(\d{2})[.,](\d{1,3})$/.exec(input)
  if (m === null || Number(m[3]) > 59 || Number(m[2]) > 59) {
    return -1
  }
  return ((Number(m[1] ?? '0') * 60 + Number(m[2])) * 60 + Number(m[3])) * 1000 +
    Number(m[4].padEnd(3, '0'))
}

// All subtitle text is rendered by ArkUI Text. Never pass styles, attachments,
// positioning instructions, drawing commands or markup to a rich renderer.
function captionText(raw: string, ass: boolean): string {
  if (raw.length > 8192 || /<\s*(script|embed|object|iframe|svg|img)\b|\\p\s*[1-9]/i.test(raw)) return ''
  let value = raw.replace(/\{[^{}\n]{0,512}\}/g, '').replace(/<[^<>\n]{1,160}>/g, '')
  if (ass) {
    value = value.replace(/\\[Nn]/g, '\n').replace(/\\h/g, ' ')
    if (/[{}]|\\[A-Za-z]/.test(value)) return ''
  }
  return value.replace(/[\x00-\x08\x0b-\x1f\x7f\u202a-\u202e\u2066-\u2069]/g, '').trim()
}

// SSA v4 uses Marked in the first field, ASS uses Layer. Only parse
// timestamps and the final text column, which may itself contain commas.
function assCaptions(lines: string[]): Caption[] {
  const cues: Caption[] = []
  let events = false
  let startIndex = 1
  let endIndex = 2
  let textIndex = 9
  for (const value of lines) {
    if (value.length > 16384) continue
    const line = value.trim()
    if (line.startsWith('[')) {
      events = line.toLowerCase() === '[events]'
      continue
    }
    if (!events) continue
    if (/^Format:/i.test(line)) {
      const format = line.substring(7).toLowerCase().split(',', 33).map((part: string) => part.trim())
      startIndex = format.indexOf('start')
      endIndex = format.indexOf('end')
      textIndex = format.indexOf('text')
      if (startIndex < 0 || endIndex < 0 || textIndex !== format.length - 1 || format.length > 32 ||
        format.lastIndexOf('start') !== startIndex || format.lastIndexOf('end') !== endIndex) textIndex = -1
      continue
    }
    if (textIndex < 2 || !/^Dialogue:/i.test(line)) continue
    const fields = line.substring(9).split(',')
    if (fields.length <= textIndex) continue
    const start = parseTimestamp(fields[startIndex].trim())
    const end = parseTimestamp(fields[endIndex].trim())
    if (start < 0 || end <= start) continue
    const text = captionText(fields.slice(textIndex).join(','), true)
    if (text) cues.push({ start, end, text })
    if (cues.length > 50000) return []
  }
  return cues
}

// SRT and WebVTT share the cue timing line. Ignore identifiers and placement hints.
function timedCaptions(lines: string[]): Caption[] {
  const cues: Caption[] = []
  for (let i = 0; i < lines.length; i++) {
    if (/^(NOTE|STYLE|REGION)(\s|$)/i.test(lines[i])) {
      while (i + 1 < lines.length && lines[i + 1].trim()) i++
      continue
    }
    if (lines[i].length > 2048 || !lines[i].includes('-->')) continue
    const timing = lines[i].split('-->')
    if (timing.length !== 2) {
      continue
    }
    const start = parseTimestamp(timing[0].trim())
    const end = parseTimestamp(timing[1].trim().split(/\s+/)[0])
    if (start < 0 || end <= start) {
      continue
    }
    const content: string[] = []
    let count = 0
    while (i + 1 < lines.length && lines[i + 1].trim().length > 0) {
      i++
      count += lines[i].length + 1
      if (count <= 8192) content.push(lines[i].trim())
    }
    if (count > 8192) continue
    const text = captionText(content.join('\n'), false)
    if (text) cues.push({ start, end, text })
    if (cues.length > 50000) return []
  }
  return cues
}

export function parseCaptions(input: string): Caption[] {
  if (!input || input.length > 8 * 1024 * 1024 || input.includes('\x00')) return []
  const text = input.trim().replace(/\r\n?/g, '\n')
  if (/^(?:<[!?/a-z]|\{|#EXTM3U)/i.test(text)) return []
  const ass = /^(?:\[(?:script info|events)\]|;)/i.test(text) && /^\[events\][ \t]*$/im.test(text)
  if (!ass && (text.startsWith('[') || !text.includes('-->'))) return []
  const lines = text.split('\n', 300001)
  if (lines.length > 300000) return []
  const cues = ass ? assCaptions(lines) : timedCaptions(lines)
  return cues.sort((a: Caption, b: Caption) => a.start - b.start)
}

export function captionAt(cues: Caption[], position: number): string {
  let low = 0
  let high = cues.length
  while (low < high) {
    const mid = Math.floor((low + high) / 2)
    if (cues[mid].start <= position) {
      low = mid + 1
    } else {
      high = mid
    }
  }
  if (low === 0 || cues[low - 1].end <= position) {
    return ''
  }
  return cues[low - 1].text
}
