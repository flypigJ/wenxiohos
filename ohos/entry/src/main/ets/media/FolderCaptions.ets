import { Caption, FolderSource, MediaRefresh, parseCaptions } from './MediaFormat'
import { OnlineReader } from './OnlineReader'
import { decodeBytes } from './Preview'

export const MAX_CAPTION_BYTES = 8 * 1024 * 1024
const LABELS: string[] = [
  'chs', 'cht', 'zh', 'cn', 'tw', 'hans', 'hant', 'zhcn', 'zhtw', 'chi', 'zho', 'sc', 'tc',
  'en', 'eng', 'english', 'ja', 'jpn', 'jp', '简体', '繁体', '簡體', '繁體', '简体中文', '繁体中文',
  '簡體中文', '繁體中文', '简中', '繁中', '中文', '中英', '双语', '中字', '简繁', '简英', '繁英',
  '字幕', '中文字幕', '英文', '中英双语', 'forced', 'sdh', 'cc'
]
const RELEASE: string[] = [
  'h264', 'h265', 'x264', 'x265', 'hevc', 'avc', 'av1', 'aac', 'dts', 'bluray',
  'bdrip', 'webrip', 'webdl', 'hdr', '10bit'
]

export function captionName(name: string): boolean {
  return typeof name === 'string' && name.length <= 1024 && /\.(srt|vtt|ass|ssa)$/i.test(name) &&
    !/[\x00-\x1f\x7f\\/\u202a-\u202e\u2066-\u2069]|%2f|%5c/i.test(name)
}

// Adapted from lib/playback/subtitle_matching.dart. Preserve the complete
// title and every episode number, never match on a prefix or on language alone.
function captionStem(name: string, keepEnglish: boolean): string {
  return name.toLowerCase().replace(/\.(srt|vtt|ass|ssa|mp4|m4v|mkv|mov|avi|ts|flv|webm|3gp|mp3|m4a|wav|ogg|flac|aac|ape|opus|amr)$/i, '')
    .split(/[\s._\-\[\]()（）【】]+/).filter((word: string) => !!word &&
      (!LABELS.includes(word) || keepEnglish && word === 'english') &&
      !RELEASE.includes(word) && word !== 'web' && word !== 'dl' && !/^(2160|1080|720|480)[pi]$/.test(word)).join(' ')
}

export function captionMatches(title: string, candidate: string): boolean {
  if (typeof title !== 'string' || !title || title.length > 1024 || !captionName(candidate) ||
    /[\x00-\x1f\x7f\\/\u202a-\u202e\u2066-\u2069]|%2f|%5c/i.test(title)) return false
  // A word such as "English" in the video's own title may be significant.
  const keepEnglish = /\benglish\b/i.test(title)
  const video = captionStem(title, keepEnglish)
  return !!video && video === captionStem(candidate, keepEnglish)
}

// Input is alphabetized once per folder. Ties at the highest score must
// stay manual, even if they would appear on different picker pages.
export function orderedCaptions(title: string, tracks: FolderSource[], allowAuto: boolean): FolderSource[] {
  const preferred: FolderSource[] = []
  const matches: FolderSource[] = []
  const others: FolderSource[] = []
  for (const track of tracks) {
    if (!captionMatches(title, track.title)) others.push(track)
    else if (/(?:\b(?:chs|zh|zhcn|chi|zho|sc)\b|简|中)/i.test(track.title)) preferred.push(track)
    else matches.push(track)
  }
  const sorted = preferred.concat(matches, others)
  const top = preferred.length ? preferred : matches
  if (allowAuto && top.length === 1 && top[0].bytes > 0 && top[0].bytes <= MAX_CAPTION_BYTES) {
    const best = top[0]
    sorted[0] = { title: best.title, bytes: best.bytes, refresh: best.refresh, automatic: true }
  }
  return sorted
}

function failure(reason: string): Error {
  if (reason === 'cancelled') return new Error('cancelled')
  if (reason === 'limit') return new Error('字幕文件不能超过 8 MiB')
  if (reason === 'changed') return new Error('字幕文件已变化，请重新打开目录')
  if (reason === 'format') return new Error('未识别到有效字幕')
  return new Error('无法读取字幕，请检查网络和文件权限')
}

function cues(data: ArrayBuffer, type: string): Caption[] {
  if (!data.byteLength || /html|json|xml|mpegurl|^(audio|video|image)\//i.test(type)) throw new Error('format')
  const text = decodeBytes(new Uint8Array(data)).trimStart()
  const entries = parseCaptions(text)
  if (!entries.length) throw new Error('format')
  return entries
}

class CaptionJob {
  private readonly current: () => boolean
  private closed: boolean = false
  private stopSource?: () => void
  private reader?: OnlineReader
  private reject?: (reason: Error) => void

  constructor(current: () => boolean) {
    this.current = current
  }

  active(): boolean {
    if (this.closed) return false
    try { if (this.current()) return !this.closed } catch {}
    this.close()
    return false
  }

  close(): void {
    if (this.closed) return
    this.closed = true
    this.reject?.(new Error('cancelled'))
    this.reader?.close()
    this.reader = undefined
    try { this.stopSource?.() } catch {}
    this.stopSource = undefined
  }

  async run(source: MediaRefresh, expected: number): Promise<Caption[]> {
    const timer = setInterval(() => { if (!this.active()) this.close() }, 300)
    try {
      // Some providers cannot interrupt a pending directory lookup. Closing
      // still settles the selection now, and a late ticket cannot start a GET.
      return await new Promise<Caption[]>((resolve, reject) => {
        this.reject = (reason: Error): void => reject(reason)
        this.read(source, expected).then(resolve).catch((reason: Error) => reject(reason))
      })
    } finally {
      clearInterval(timer)
      this.reject = undefined
    }
  }

  private async read(source: MediaRefresh, expected: number): Promise<Caption[]> {
    if (!Number.isSafeInteger(expected) || expected < 0) throw new Error('changed')
    if (expected > MAX_CAPTION_BYTES) throw new Error('limit')
    const ticket = await OnlineReader.renew(source, (): boolean => this.active(), expected, (cancel: () => void) => {
      if (!this.active()) {
        try { cancel() } catch {}
      } else this.stopSource = cancel
    })
    this.stopSource = undefined
    try {
      if (!this.active()) throw new Error('cancelled')
      if (ticket.bytes > MAX_CAPTION_BYTES) throw new Error('limit')
      this.reader = new OnlineReader(ticket.url, ticket.headers, true, (): boolean => this.active())
      const block = await this.reader.read(MAX_CAPTION_BYTES, ticket.bytes)
      if (!this.active()) throw new Error('cancelled')
      return cues(block.data, block.type)
    } finally { ticket.release?.() }
  }
}

export class FolderCaptions {
  private job?: CaptionJob
  private closed: boolean = false

  close(): void {
    this.closed = true
    this.job?.close()
    this.job = undefined
  }

  async load(source: MediaRefresh, current: () => boolean, expected: number): Promise<Caption[]> {
    if (this.closed) throw failure('cancelled')
    this.job?.close()
    const job = new CaptionJob(current)
    this.job = job
    try {
      const entries = await job.run(source, expected)
      if (!job.active()) throw new Error('cancelled')
      return entries
    } catch (error) {
      throw failure(job.active() ? (error as Error).message : 'cancelled')
    } finally {
      job.close()
      if (this.job === job) this.job = undefined
    }
  }
}
