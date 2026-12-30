import { Caption, MediaRefresh, parseCaptions } from './MediaFormat'
import { OnlineReader } from './OnlineReader'
import { decodeBytes } from './Preview'

const MAX_CAPTION_BYTES = 2 * 1024 * 1024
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

// Keep every episode number and every interior word. Only complete trailing
// labels may differ, never an arbitrary prefix such as "Show.1" vs "Show.10".
function words(name: string): string[] {
  return name.toLowerCase().split(/[\s._\-\[\]()（）【】]+/).filter((word: string) => !!word)
}

export function captionMatches(title: string, candidate: string): boolean {
  if (typeof title !== 'string' || typeof candidate !== 'string' || !title || title.length > 1024 || candidate.length > 1024 ||
    !/\.(srt|vtt)$/i.test(candidate)) return false
  for (const name of [title, candidate]) {
    if (/[\x00-\x1f\x7f\\/\u202a-\u202e\u2066-\u2069]|%2f|%5c/i.test(name)) return false
  }
  const video = words(title.replace(/\.(mp4|m4v|mkv|mov|avi|ts|flv|webm|3gp|mp3|m4a|wav|ogg|flac|aac|ape|opus|amr)$/i, ''))
  const subtitle = words(candidate.slice(0, -4))
  let same = 0
  while (same < video.length && video[same] === subtitle[same]) same++
  if (!same || !subtitle.slice(same).every((label: string) => LABELS.includes(label))) return false
  // Release metadata is optional only on the video side. A language word
  // inside the title ("The English") must never be removed from the title.
  for (let i = same; i < video.length; i++) {
    if (video[i] === 'web' && video[i + 1] === 'dl') i++
    else if (!RELEASE.includes(video[i]) && !/^(2160|1080|720|480)[pi]$/.test(video[i])) return false
  }
  return true
}

function failure(reason: string): Error {
  if (reason === 'cancelled') return new Error('cancelled')
  if (reason === 'limit') return new Error('字幕文件不能超过 2 MiB')
  if (reason === 'changed') return new Error('字幕文件已变化，请重新打开目录')
  if (reason === 'format') return new Error('未识别到有效的 SRT 或 WebVTT 字幕')
  return new Error('无法读取字幕，请检查网络和文件权限')
}

function cues(data: ArrayBuffer, type: string): Caption[] {
  if (!data.byteLength || /html|json|xml|mpegurl|^(audio|video|image)\//i.test(type)) throw new Error('format')
  const text = decodeBytes(new Uint8Array(data)).trimStart()
  if (!text.includes('-->') || text.includes('\x00') || /^(?:<[!?/a-z]|[{\[]|#EXTM3U)/i.test(text)) throw new Error('format')
  const entries = parseCaptions(text).filter((cue: Caption) => !!cue.text.trim())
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
      this.reader = new OnlineReader(ticket.url, ticket.headers, true)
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
