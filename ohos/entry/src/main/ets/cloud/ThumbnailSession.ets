import { image } from '@kit.ImageKit'
import { checkFor } from './AccountCookies'
import { accountCookie, AccountStore } from './AccountStore'
import { accountThumbnail, decodeThumbnail, ThumbnailReader } from './ThumbnailReader'

type ShowThumbnail = (frame: image.PixelMap | undefined) => void

class ThumbnailCell {
  readonly url: string
  readonly reader: ThumbnailReader = new ThumbnailReader()
  readonly listeners: Set<ShowThumbnail> = new Set<ShowThumbnail>()
  frame?: image.PixelMap

  constructor(url: string) { this.url = url }
}

// One directory and one account generation. Only live cells retain a frame.
// Neither signed URLs nor images go into a global or persistent cache.
export class ThumbnailSession {
  private readonly platform: string
  private readonly origin: string
  private readonly share: boolean
  private readonly current: () => boolean
  private readonly cells: Map<string, ThumbnailCell> = new Map<string, ThumbnailCell>()
  private waiting: ThumbnailCell[] = []
  private running: number = 0
  private timer: number = -1
  private closed: boolean = false
  private legacyCookie?: string
  private checking: boolean = false

  constructor(platform: string, share: boolean = false) {
    this.platform = platform
    this.share = share
    this.origin = checkFor(platform)?.origin ?? ''
    this.current = AccountStore.watching(platform)
  }

  private active(): boolean {
    return !this.closed && this.current() && !AccountStore.expired(this.platform)
  }

  private async cookie(): Promise<string | undefined> {
    if (!this.active()) return undefined
    const value = await accountCookie(this.origin)
    if (!this.active() || /[\x00-\x1f\x7f]/.test(value)) return undefined
    // A public share may already grant access via the URL. An empty cookie
    // after a known login is not evidence of a new anonymous session.
    if (!value && (!this.share || AccountStore.ownerId(this.platform) || AccountStore.knownWeb(this.platform))) {
      return undefined
    }
    if (AccountStore.legacy(this.platform)) {
      if (this.legacyCookie !== undefined && value !== this.legacyCookie) return undefined
      this.legacyCookie = value
    }
    return value
  }

  // Revocation can happen after the last byte was painted. Watch once per
  // visible directory. Browser cookies can rotate without changing the book.
  private async check(): Promise<void> {
    if (!this.active()) { this.close(); return }
    if (this.checking || !this.legacyCookie) return
    this.checking = true
    try { if (!await this.cookie()) this.close() } catch { this.close() }
    finally { this.checking = false }
  }

  watch(url: string, show: ShowThumbnail): () => void {
    if (!this.active() || !this.origin || !accountThumbnail(this.platform, url)) return () => {}
    if (this.timer < 0) this.timer = setInterval(() => { this.check() }, 750)
    const known = this.cells.get(url)
    const cell = known ?? new ThumbnailCell(url)
    cell.listeners.add(show)
    if (!known) {
      this.cells.set(url, cell)
      this.waiting.push(cell)
      this.pump()
    }
    if (cell.frame) show(cell.frame)
    return (): void => {
      cell.listeners.delete(show)
      if (!cell.listeners.size) this.remove(cell)
    }
  }

  private remove(cell: ThumbnailCell): void {
    if (this.cells.get(cell.url) !== cell) return
    this.cells.delete(cell.url)
    this.waiting = this.waiting.filter((item: ThumbnailCell) => item !== cell)
    cell.reader.cancel()
    cell.listeners.clear()
    cell.frame = undefined
    if (!this.cells.size) this.stopTimer()
  }

  private pump(): void {
    while (this.running < 4 && this.waiting.length && this.active()) {
      const cell = this.waiting.shift()
      if (!cell) break
      this.running++
      this.render(cell).finally(() => { this.running--; this.pump() })
    }
  }

  private async render(cell: ThumbnailCell): Promise<void> {
    const live = (): boolean => this.cells.get(cell.url) === cell && this.active()
    let frame: image.PixelMap | undefined = undefined
    try {
      const cookie = await this.cookie()
      if (cookie === undefined || !live()) return
      const data = await cell.reader.read(this.platform, cell.url, cookie, live)
      if (!live()) return
      frame = await decodeThumbnail(data)
      if (!live() || await this.cookie() !== cookie || !live()) return
      cell.frame = frame
      // Image owns exposed PixelMaps. Release an orphaned decode here.
      frame = undefined
      for (const show of cell.listeners) show(cell.frame)
    } catch {
      // Thumbnail access can fail independently of the file and its account.
    } finally {
      if (!cell.frame) this.remove(cell)
      if (frame) { try { await frame.release() } catch {} }
    }
  }

  private stopTimer(): void {
    if (this.timer >= 0) clearInterval(this.timer)
    this.timer = -1
  }

  close(): void {
    if (this.closed) return
    this.closed = true
    this.stopTimer()
    this.waiting = []
    this.legacyCookie = undefined
    for (const cell of this.cells.values()) {
      cell.reader.cancel()
      for (const show of cell.listeners) show(undefined)
      cell.listeners.clear()
      cell.frame = undefined
    }
    this.cells.clear()
  }
}
