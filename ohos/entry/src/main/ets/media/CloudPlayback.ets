import { media } from '@kit.MediaKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { OnlineReader, MediaBlock, previewError } from './OnlineReader'
import { DownloadPlayback, mimeOf } from './MediaFormat'

function inspectPrefix(data: ArrayBuffer, download: boolean): void {
  const prefix = new Uint8Array(data, 0, Math.min(256, data.byteLength))
  let text = ''
  for (let i = 0; i < prefix.length; i++) text += String.fromCharCode(prefix[i])
  if (/#EXTM3U|<MPD\b|<SmoothStreamingMedia\b/i.test(text)) throw new Error('manifest')
  if (!download) return
  const body = text.replace(/^\xEF\xBB\xBF/, '').trimStart()
  if (/^(?:<[!?/a-z]|[{\[])/i.test(body)) throw new Error('format')
}

interface PlaybackRange {
  start: number
  block: MediaBlock
}

class StreamHandle {
  request: media.MediaSourceLoadingRequest
  reader?: OnlineReader
  generation: number = 0
  pending: boolean = false
  announced: boolean = false
  offset: number = 0
  remaining: number = 0
  cached?: PlaybackRange

  constructor(request: media.MediaSourceLoadingRequest, reader?: OnlineReader) {
    this.request = request
    this.reader = reader
  }
}

// AVPlayer sees only an opaque playback URL. The resource loader handles all
// reads itself and cannot be used to fetch a different object or forward login
// headers to a redirect target or a playlist's nested URLs.
export class CloudPlayback {
  private static nextPlayback: number = 0
  private readonly valid: () => boolean
  private readonly local: string
  private readonly mime: string
  private readonly report: (message: string, retryable?: boolean) => void
  private readonly download?: DownloadPlayback
  private prefix?: ArrayBuffer
  private url: string
  private headers: Record<string, string>
  private total: number
  private version: string = ''
  private recent: PlaybackRange[] = []
  private serial: number = 0
  private handles: Map<number, StreamHandle> = new Map()
  private closed: boolean = false
  private suspended: boolean = false

  constructor(url: string, headers: Record<string, string>, total: number, extension: string,
    report: (message: string, retryable?: boolean) => void, valid: () => boolean = () => true,
    download?: DownloadPlayback) {
    this.valid = valid
    this.download = download
    // Bind the delegate to this attempt, even for two files of the same type.
    const id = download ? 'download-' + (++CloudPlayback.nextPlayback).toString() : 'object'
    this.local = 'https://media.invalid/' + id + '.' + (/^[a-z0-9]{1,8}$/.test(extension) ? extension : 'bin')
    this.mime = mimeOf(extension)
    this.url = download ? '' : url
    this.headers = {}
    if (!download) {
      for (const key of Object.keys(headers)) this.headers[key] = headers[key]
    }
    this.total = total
    this.report = report
  }

  private authorized(): boolean {
    try {
      return this.valid() && (!this.download || this.download.valid())
    } catch {
      return false
    }
  }

  private failure(reason: string): void {
    if (!this.download) this.report(previewError(reason))
    else if (reason === 'buffering') this.report('下载尚未到达此处，稍后重试', true)
    else if (reason === 'cancelled') this.report('下载已停止，请返回传输查看', false)
    else if (reason === 'manifest') this.report('仅支持边下载边播放独立音视频文件', false)
    else if (reason === 'format') this.report('下载内容不是可播放的音视频文件', false)
    else if (reason === 'changed' || reason === 'denied') this.report('下载文件已变化，请从传输页重新打开', false)
    else this.report('暂时无法读取下载内容，请稍后重试', true)
  }

  source(): media.MediaSource {
    const source = media.createMediaSourceWithUrl(this.local)
    const loader: media.MediaSourceLoader = {
      open: (request: media.MediaSourceLoadingRequest) => this.open(request),
      read: (id: number, offset: number, size: number) => this.read(id, offset, size),
      close: (id: number) => this.release(id)
    }
    if (deviceInfo.sdkApiVersion >= 23) source.enableOfflineCache(false)
    source.setMediaResourceLoaderDelegate(loader)
    return source
  }

  private open(request: media.MediaSourceLoadingRequest): number {
    if (this.closed || request.url !== this.local || this.handles.size >= 4) return -1
    try {
      if (!this.authorized()) throw new Error('denied')
      if (this.download) {
        if (!Number.isSafeInteger(this.total) || this.total <= 0 || this.total !== this.download.bytes) {
          throw new Error('changed')
        }
        if (!/^(audio|video)\//.test(this.mime)) throw new Error('manifest')
      }
      const reader = this.download ? undefined :
        new OnlineReader(this.url, this.headers, true, (): boolean => this.authorized())
      const id = ++this.serial
      this.handles.set(id, new StreamHandle(request, reader))
      return id
    } catch (error) {
      this.failure(this.download ? (error as Error).message : 'denied')
      return -1
    }
  }

  private release(id: number): void {
    const handle = this.handles.get(id)
    if (!handle) return
    this.handles.delete(id)
    handle.generation++
    handle.cached = undefined
    handle.reader?.close()
  }

  close(): void {
    this.closed = true
    this.prefix = undefined
    this.recent = []
    this.handles.forEach((_handle: StreamHandle, id: number) => { this.release(id) })
    this.url = ''
    this.headers = {}
  }

  // AVPlayer may keep reading ahead after pause. Preserve only the unconsumed
  // part of the outstanding read and cancel the in-flight HTTP range now.
  suspend(): void {
    if (this.suspended || this.closed) return
    this.suspended = true
    this.handles.forEach((handle: StreamHandle) => {
      handle.generation++
      handle.reader?.cancel()
      if (this.download) handle.cached = undefined
    })
  }

  resume(): void {
    if (!this.suspended || this.closed) return
    this.suspended = false
    this.handles.forEach((handle: StreamHandle, id: number) => {
      if (handle.pending) this.start(handle, id)
    })
  }

  private read(id: number, offset: number, size: number): void {
    const handle = this.handles.get(id)
    if (!handle) return
    handle.generation++
    handle.reader?.cancel()
    if (this.download) handle.cached = undefined
    handle.offset = offset
    handle.remaining = size
    handle.pending = true
    handle.announced = false
    if (!this.suspended) this.start(handle, id)
  }

  private start(handle: StreamHandle, id: number): void {
    const generation = handle.generation
    // Open/read/close callbacks must return immediately. A seek supersedes the
    // previous read, including any response already queued on the JS thread.
    this.push(handle, generation, id, handle.offset, handle.remaining).catch((error: Error) => {
      if (handle.generation !== generation || this.closed) return
      handle.pending = false
      if (this.download && !this.authorized()) {
        this.close()
        return
      }
      this.failure(error.message)
      const state = error.message === 'denied' ? media.LoadingRequestError.LOADING_ERROR_ACCESS_DENIED :
        media.LoadingRequestError.LOADING_ERROR_NO_RESOURCE
      try { handle.request.finishLoading(id, state) } catch {}
      this.close()
    })
  }

  private async verified(download: DownloadPlayback, offset: number, length: number,
    current: () => boolean): Promise<ArrayBuffer> {
    if (!current()) throw new Error('cancelled')
    if (download.bytes !== this.total) throw new Error('changed')
    const data = await download.read(offset, length, current)
    if (!current()) throw new Error('cancelled')
    if (download.bytes !== this.total || !(data instanceof ArrayBuffer) ||
      data.byteLength < 1 || data.byteLength > length) throw new Error('changed')
    return data
  }

  private async block(handle: StreamHandle, generation: number, offset: number, limit: number): Promise<MediaBlock> {
    const target = offset === 0 ? 256 * 1024 : 1024 * 1024
    if (!this.download) {
      if (!handle.reader) throw new Error('cancelled')
      return handle.reader.read(target, this.total, offset, this.version)
    }
    // Never read ahead across a hole. A short verified prefix is useful now;
    // the next call can wait for the queue to commit the adjacent bytes.
    const length = Math.min(target, limit - offset, this.total - offset)
    const current = (): boolean => !this.closed && !this.suspended && handle.pending &&
      handle.generation === generation && this.authorized()
    // A player may start at the tail or split a playlist marker across reads.
    // Inspect the verified prefix first, then serve those exact inspected bytes.
    let prefix = this.prefix
    if (!prefix) {
      const header = new ArrayBuffer(Math.min(256, this.total))
      const bytes = new Uint8Array(header)
      let pos = 0
      while (pos < bytes.length) {
        const part = await this.verified(this.download, pos, bytes.length - pos, current)
        if (!current()) throw new Error('cancelled')
        bytes.set(new Uint8Array(part), pos)
        pos += part.byteLength
      }
      inspectPrefix(header, true)
      prefix = header
      this.prefix = prefix
    }
    if (this.download.bytes !== this.total) throw new Error('changed')
    const data = offset < prefix.byteLength ? prefix.slice(offset, offset + length) :
      await this.verified(this.download, offset, length, current)
    return { data, total: this.total, type: this.mime, version: '' }
  }

  // A decoder can alternate between distant audio and video tracks and
  // reopen handles at either offset. Only validated strong ETags permit
  // sharing up to four 1 MiB windows, strictly within this playback.
  private cachedRange(handle: StreamHandle, offset: number): PlaybackRange | undefined {
    const covers = (entry: PlaybackRange): boolean => entry.start <= offset &&
      offset - entry.start < entry.block.data.byteLength &&
      entry.block.version === this.version && entry.block.total === this.total
    if (handle.cached && covers(handle.cached)) return handle.cached
    const index = this.recent.findIndex(covers)
    if (index < 0) return undefined
    const hit = this.recent[index]
    if (index > 0) {
      this.recent.splice(index, 1)
      this.recent.unshift(hit)
    }
    return hit
  }

  private remember(handle: StreamHandle, entry: PlaybackRange): void {
    if (this.download || !entry.block.version.startsWith('"')) {
      handle.cached = entry
      return
    }
    handle.cached = undefined
    const index = this.recent.findIndex((known: PlaybackRange) => known.start === entry.start)
    if (index >= 0) this.recent.splice(index, 1)
    this.recent.unshift(entry)
    if (this.recent.length > 4) this.recent.pop()
  }

  private async push(handle: StreamHandle, generation: number, id: number, start: number, size: number): Promise<void> {
    await Promise.resolve()
    if (generation !== handle.generation) return
    if (!Number.isSafeInteger(start) || !Number.isSafeInteger(size) || start < 0 || size < -1) throw new Error('range')
    let offset = start
    const limit = size === -1 ? Number.MAX_SAFE_INTEGER : start + size
    if (!Number.isSafeInteger(limit)) throw new Error('range')
    while (offset < limit && (!this.total || offset < this.total)) {
      if (!this.authorized()) throw new Error('denied')
      let range = this.cachedRange(handle, offset)
      if (!range) {
        const block = await this.block(handle, generation, offset, limit)
        if (handle.generation !== generation) return
        if (!this.authorized()) throw new Error('denied')
        if ((this.total && block.total !== this.total) || (this.version && block.version !== this.version)) {
          throw new Error('changed')
        }
        if (!block.total || block.type === 'text/html' || block.type === 'application/json') throw new Error('denied')
        // A provider link authorizes a single object only. Do not feed a
        // manifest into a native player which could follow its child URLs.
        if (/mpegurl|dash\+xml/i.test(block.type) || this.mime === 'application/vnd.apple.mpegurl') throw new Error('manifest')
        if (!offset && !this.download) inspectPrefix(block.data, false)
        this.total = block.total
        this.version = block.version
        range = { start: offset, block }
        this.remember(handle, range)
      }
      const block = range.block
      if (!handle.announced) {
        const end = Math.min(limit, this.total)
        const response: Record<string, string> = {
          'Content-Type': /^(audio|video)\/[a-z0-9.+-]+$/.test(block.type) ? block.type : this.mime,
          'Content-Length': String(end - start), 'Accept-Ranges': 'bytes'
        }
        if (start || end < this.total) response['Content-Range'] = 'bytes ' + start + '-' + (end - 1) + '/' + this.total
        handle.request.respondHeader(id, response)
        if (handle.generation !== generation) return
        handle.announced = true
      }
      while (offset < limit && offset < range.start + block.data.byteLength) {
        if (handle.generation !== generation) return
        if (!this.authorized()) throw new Error(this.download ? 'cancelled' : 'denied')
        const pos = offset - range.start
        const data = block.data.slice(pos, pos + Math.min(64 * 1024, limit - offset))
        const accepted = handle.request.respondData(id, offset, data)
        if (handle.generation !== generation) return
        // No longer needed, or backpressure: let the next read use the cache.
        if (accepted === -2 || accepted === -3) {
          if (!this.authorized()) throw new Error(this.download ? 'cancelled' : 'denied')
          handle.pending = false
          return
        }
        if (!Number.isInteger(accepted) || accepted <= 0 || accepted > data.byteLength) throw new Error('range')
        offset += accepted
        handle.offset = offset
        if (handle.remaining > 0) handle.remaining -= accepted
      }
    }
    if (handle.generation === generation) {
      if (!this.authorized()) throw new Error(this.download ? 'cancelled' : 'denied')
      handle.pending = false
      handle.request.finishLoading(id, media.LoadingRequestError.LOADING_ERROR_SUCCESS)
    }
  }
}
