export interface MediaItem {
  url: string
  title: string
}

// Only the transfer queue can identify which local bytes are safe to decode.
export interface DownloadPlayback {
  bytes: number
  valid: () => boolean
  read: (offset: number, length: number, current: () => boolean) => Promise<ArrayBuffer>
}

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
}

export type MediaRefresh = (current: () => boolean, register?: (cancel: () => void) => void,
  allowFast?: boolean) => Promise<MediaSourceTicket>

// Folder entries expose names and one-file resolvers. A playlist never
// contains an authorized URL, provider credentials or a reusable stream.
export interface FolderSource {
  title: string
  bytes: number
  refresh: MediaRefresh
}

export interface FolderPlaylist {
  items: MediaItem[]
  initial: number
  episode: (index: number) => FolderSource | undefined
  subtitles: (index: number) => FolderSource[]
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

export function officeFormat(ext: string): boolean {
  return /^(docx?|xlsx?|pptx?|ofd)$/.test(ext)
}

export function mimeOf(ext: string): string {
  const types: Record<string, string> = {
    'mp3': 'audio/mpeg', 'aac': 'audio/aac', 'flac': 'audio/flac', 'wav': 'audio/wav',
    'm4a': 'audio/mp4', 'ogg': 'audio/ogg', 'ape': 'audio/ape', 'opus': 'audio/opus',
    'amr': 'audio/amr', 'avi': 'video/x-msvideo', '3gp': 'video/3gpp', 'm4v': 'video/mp4', 'flv': 'video/x-flv',
    'mp4': 'video/mp4', 'mkv': 'video/x-matroska', 'mov': 'video/quicktime',
    'm3u8': 'application/vnd.apple.mpegurl', 'webm': 'video/webm', 'ts': 'video/mp2t',
    'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'png': 'image/png', 'webp': 'image/webp',
    'bmp': 'image/bmp', 'gif': 'image/gif', 'heic': 'image/heic', 'avif': 'image/avif',
    'heif': 'image/heif', 'ofd': 'general.ofd',
    'pdf': 'application/pdf', 'doc': 'application/msword', 'xls': 'application/vnd.ms-excel',
    'ppt': 'application/vnd.ms-powerpoint',
    'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation'
  }
  if (['txt', 'md', 'json', 'log', 'srt', 'vtt', 'xml', 'csv', 'ini', 'm3u', 'tsv', 'js', 'ets',
    'yaml', 'yml', 'nfo', 'ass', 'html', 'css', 'py', 'dart', 'java', 'c', 'cpp'].includes(ext)) {
    return 'text/plain'
  }
  return types[ext] ?? 'application/octet-stream'
}

function parseTimestamp(input: string): number {
  const m = new RegExp('^(?:(\\d+):)?(\\d{1,2}):(\\d{2})[.,](\\d{1,3})$').exec(input)
  if (m === null || Number(m[3]) > 59 || Number(m[2]) > 59) {
    return -1
  }
  return ((Number(m[1] ?? '0') * 60 + Number(m[2])) * 60 + Number(m[3])) * 1000 +
    Number(m[4].padEnd(3, '0'))
}

// SRT and WebVTT share the cue timing line. Ignore identifiers and placement hints.
export function parseCaptions(input: string): Caption[] {
  const lines = input.replace(new RegExp('\\r\\n?', 'g'), '\n').split('\n')
  const cues: Caption[] = []
  for (let i = 0; i < lines.length; i++) {
    const timing = lines[i].split('-->')
    if (timing.length !== 2) {
      continue
    }
    const start = parseTimestamp(timing[0].trim())
    const end = parseTimestamp(timing[1].trim().split(new RegExp('\\s+'))[0])
    if (start < 0 || end <= start) {
      continue
    }
    let content: string[] = []
    while (i + 1 < lines.length && lines[i + 1].trim().length > 0) {
      i++
      content.push(lines[i].trim())
    }
    if (content.length > 0) {
      cues.push({ start: start, end: end, text: content.join('\n').replace(new RegExp('<[^>]{1,120}>', 'g'), '') })
    }
  }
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
