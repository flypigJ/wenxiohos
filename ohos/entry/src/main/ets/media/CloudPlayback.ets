import { media } from '@kit.MediaKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { OnlineReader, MediaBlock, previewError } from './OnlineReader'
import { mimeOf } from './MediaFormat'

class StreamHandle {
  request: media.MediaSourceLoadingRequest
  reader: OnlineReader
  generation: number = 0
  pending: boolean = false
  announced: boolean = false
  offset: number = 0
  remaining: number = 0
  cached?: MediaBlock
  cacheStart: number = 0

  constructor(request: media.MediaSourceLoadingRequest, reader: OnlineReader) {
    this.request = request
    this.reader = reader
  }
}

// AVPlayer sees only an opaque playback URL. The resource loader handles all
// reads itself and cannot be used to fetch a different object or forward login
// headers to a redirect target or a playlist's nested URLs.
export class CloudPlayback {
  private readonly valid: () => boolean
  private readonly local: string
  private readonly mime: string
  private readonly report: (message: string) => void
  private url: string
  private headers: Record<string, string>
  private total: number
  private version: string = ''
  private serial: number = 0
  private handles: Map<number, StreamHandle> = new Map()
  private closed: boolean = false
  private suspended: boolean = false

  constructor(url: string, headers: Record<string, string>, total: number, extension: string,
    report: (message: string) => void, valid: () => boolean = () => true) {
    this.valid = valid
    this.local = 'https://media.invalid/object.' + (/^[a-z0-9]{1,8}$/.test(extension) ? extension : 'bin')
    this.mime = mimeOf(extension)
    this.url = url
    this.headers = {}
    for (const key of Object.keys(headers)) this.headers[key] = headers[key]
    this.total = total
    this.report = report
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
      if (!this.valid()) throw new Error('denied')
      const reader = new OnlineReader(this.url, this.headers, true)
      const id = ++this.serial
      this.handles.set(id, new StreamHandle(request, reader))
      return id
    } catch {
      this.report(previewError('denied'))
      return -1
    }
  }

  private release(id: number): void {
    const handle = this.handles.get(id)
    if (!handle) return
    this.handles.delete(id)
    handle.generation++
    handle.cached = undefined
    handle.reader.close()
  }

  close(): void {
    this.closed = true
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
      handle.reader.cancel()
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
    handle.reader.cancel()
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
      this.report(previewError(error.message))
      const state = error.message === 'denied' ? media.LoadingRequestError.LOADING_ERROR_ACCESS_DENIED :
        media.LoadingRequestError.LOADING_ERROR_NO_RESOURCE
      try { handle.request.finishLoading(id, state) } catch {}
      this.close()
    })
  }

  private async push(handle: StreamHandle, generation: number, id: number, start: number, size: number): Promise<void> {
    await Promise.resolve()
    if (generation !== handle.generation) return
    if (!Number.isSafeInteger(start) || !Number.isSafeInteger(size) || start < 0 || size < -1) throw new Error('range')
    let offset = start
    const limit = size === -1 ? Number.MAX_SAFE_INTEGER : start + size
    if (!Number.isSafeInteger(limit)) throw new Error('range')
    while (offset < limit && (!this.total || offset < this.total)) {
      if (!this.valid()) throw new Error('denied')
      let block = handle.cached
      if (!block || offset < handle.cacheStart || offset >= handle.cacheStart + block.data.byteLength) {
        const target = offset === 0 ? 256 * 1024 : 1024 * 1024
        block = await handle.reader.read(target, this.total, offset, this.version)
        if (handle.generation !== generation) return
        if (!this.valid()) throw new Error('denied')
        if ((this.total && block.total !== this.total) || (this.version && block.version !== this.version)) {
          throw new Error('changed')
        }
        if (!block.total || block.type === 'text/html' || block.type === 'application/json') throw new Error('denied')
        // A provider link authorizes a single object only. Do not feed a
        // manifest into a native player which could follow its child URLs.
        if (/mpegurl|dash\+xml/i.test(block.type) || this.mime === 'application/vnd.apple.mpegurl') throw new Error('manifest')
        if (!offset) {
          const prefix = new Uint8Array(block.data, 0, Math.min(256, block.data.byteLength))
          let text = ''
          for (let i = 0; i < prefix.length; i++) text += String.fromCharCode(prefix[i])
          if (/#EXTM3U|<MPD\b|<SmoothStreamingMedia\b/i.test(text)) throw new Error('manifest')
        }
        this.total = block.total
        this.version = block.version
        handle.cached = block
        handle.cacheStart = offset
      }
      if (!handle.announced) {
        const end = Math.min(limit, this.total)
        const response: Record<string, string> = {
          'Content-Type': /^(audio|video)\/[a-z0-9.+-]+$/.test(block.type) ? block.type : this.mime,
          'Content-Length': String(end - start), 'Accept-Ranges': 'bytes'
        }
        if (start || end < this.total) response['Content-Range'] = 'bytes ' + start + '-' + (end - 1) + '/' + this.total
        handle.request.respondHeader(id, response)
        handle.announced = true
      }
      while (offset < limit && offset < handle.cacheStart + block.data.byteLength) {
        if (handle.generation !== generation) return
        const pos = offset - handle.cacheStart
        const data = block.data.slice(pos, pos + Math.min(64 * 1024, limit - offset))
        const accepted = handle.request.respondData(id, offset, data)
        // No longer needed, or backpressure: let the next read use the cache.
        if (accepted === -2 || accepted === -3) {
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
      handle.pending = false
      handle.request.finishLoading(id, media.LoadingRequestError.LOADING_ERROR_SUCCESS)
    }
  }
}
