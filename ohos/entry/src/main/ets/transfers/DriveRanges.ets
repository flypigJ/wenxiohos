import { RangePool, RangeReply } from './RangePool'
import { VerifiedRanges, PROBE_SIZE, BLOCK_SIZE, CHECKPOINT_LIMIT, encodeRanges, decodeRanges } from './RangeCheckpoint'
import { PlaybackWindow } from './PlaybackWindow'
import { util } from '@kit.ArkTS'
import { common } from '@kit.AbilityKit'
import { request } from '@kit.BasicServicesKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { ByteSlice, Download, isMedia, lanesFor, Phase, rangeHeaders, sample, validResponse } from './TransferModel'
import { WifiAccess } from './WifiAccess'
import { DownloadSource, expiredStatus } from './DownloadSource'

function headerValue(response: request.agent.HttpResponse, key: string): string {
  let result = ''
  let found = false
  response.headers.forEach((values: string[], name: string) => {
    if (name.toLowerCase() !== key) return
    if (found || values.length !== 1) throw new Error('invalid')
    result = values[0].trim()
    found = true
  })
  return result
}

// Range requests inherit the original Wi-Fi and redirect restrictions. Each response
// must identify the same object. A rejected probe returns control to the original task.
export class DriveRanges {
  private ctx: common.UIAbilityContext
  private config: request.agent.Config
  private item: Download
  private lanes: number
  private probe: number = PROBE_SIZE
  private block: number
  private validator: string = ''
  private cursor: number = 0
  private complete: VerifiedRanges = new VerifiedRanges()
  private done: number = 0
  private progress: Map<string, number> = new Map<string, number>()
  private abort: Map<string, () => void> = new Map<string, () => void>()
  private stopped: boolean = false
  private failed: boolean = false
  private changed: boolean = false
  private work?: Promise<boolean>
  private pool?: RangePool
  private playing?: PlaybackWindow
  private playbackRevision: number = 0
  private reserved: Set<number> = new Set()
  private checkpoint: string = ''
  private saved: number = 0
  private flushing: boolean = false
  private lastSave: number = 0
  private lastUpdate: number = 0
  private retained: boolean = false
  private restored: boolean = false
  private networkLost: boolean = false
  private readonly source?: DownloadSource
  private needsSource: boolean = false

  constructor(ctx: common.UIAbilityContext, config: request.agent.Config, item: Download, lanes: number,
    source?: DownloadSource) {
    this.source = source
    this.ctx = ctx
    this.config = config
    this.item = item
    this.lanes = lanes
    this.block = this.streamingBlock()
  }

  // A checkpoint keeps its original geometry. Its admission limit can
  // recover independently, subject to the same global 64 MiB buffer budget.
  private ceiling(): number {
    if (this.item.rangeMode !== 'auto') return this.lanes
    return Math.min(lanesFor(this.item.platform, 0, true), 64 * 1024 * 1024 / this.streamingBlock())
  }

  routeLimit(path: string): number {
    if (this.item.rangeMode !== 'auto') return this.lanes
    const cap = lanesFor(this.item.platform, 0, WifiAccess.unmetered())
    if (cap <= 1 || cap === this.lanes) return this.lanes
    if (!this.done && this.item.received === 0 && this.item.expectedSize >= 16 * 1024 * 1024) {
      try {
        if ((!fs.accessSync(path) || fs.statSync(path).size === 0) && !fs.accessSync(path + '.ranges') &&
          !fs.accessSync(path + '.ranges.tmp')) {
          this.lanes = cap
          this.item.rangeLanes = cap
          this.block = this.streamingBlock()
        }
      } catch {}
    }
    return Math.min(this.ceiling(), cap)
  }

  // Count only admitted, in-flight HTTP requests. Waiting for a global
  // slot, retry timers and writes to the file are not network activity.
  private activity(delta: number): void {
    this.item.activeLanes = Math.max(0, this.item.activeLanes + delta)
    this.item.peakLanes = Math.max(this.item.activeLanes, this.item.peakLanes)
  }

  private failure(reason: string): void {
    // A 200 after an If-Range is a failed version check. Never hand the
    // original reservation an unconditional second chance at another file.
    if (this.changed || reason === 'version-changed' || (reason === 'range-ignored' && this.validator)) {
      this.changed = true
      this.item.rangeReason = 'version-changed'
      return
    }
    if (reason === 'invalid' && ['no-validator', 'version-changed', 'content-encoding',
      'range-mismatch', 'range-ignored'].includes(this.item.rangeReason)) return
    this.item.rangeReason = ['denied', 'limited', 'offline', 'storage', 'transient', 'invalid',
      'range-ignored'].includes(reason) ? reason : 'request-failed'
  }

  private streamingBlock(): number {
    return (this.lanes > 256 || this.item.expectedSize < 64 * 1024 * 1024 ? 128 : 256) * 1024
  }

  private chooseBlock(): void {
    const preferred = this.pool ? this.streamingBlock() : BLOCK_SIZE
    if (!this.done) {
      this.block = preferred
      return
    }
    if (this.block <= preferred) return
    // A resumed system download may now have a streaming pool. Split only
    // verified ranges, so no 8 MiB buffers are multiplied by the stream count.
    const factor = this.block / preferred
    const count = Math.ceil((this.item.total - this.probe) / preferred)
    this.complete = this.complete.split(factor, count)
    this.block = preferred
  }

  private accepts(res: request.agent.HttpResponse, piece: ByteSlice): boolean {
    return this.check(res.statusCode, headerValue(res, 'content-encoding'), headerValue(res, 'content-range'),
      headerValue(res, 'etag'), headerValue(res, 'last-modified'), headerValue(res, 'date'), piece)
  }

  private check(status: number, coding: string, range: string, tag: string, modified: string,
    date: string, piece: ByteSlice): boolean {
    const total = /\/(\d+)$/.exec(range)
    if (this.changed || (status === 200 && this.validator) ||
      (status === 206 && total && Number(total[1]) !== this.item.total)) {
      this.failure('version-changed')
      return false
    }
    if (status !== 206) {
      this.item.rangeReason = status === 200 ? 'range-ignored' : 'invalid'
      return false
    }
    // Only use a date as a strong validator when the origin's Date proves
    // it predates this response by at least a minute. Never promote a weak tag.
    const httpDate = /^[A-Za-z]{3}, \d\d [A-Za-z]{3} \d{4} \d\d:\d\d:\d\d GMT$/
    const version = /^"[^"\x00-\x20\x7f]+"$/.test(tag) ? tag :
      (!tag && httpDate.test(modified) && httpDate.test(date) &&
        Date.parse(date) - Date.parse(modified) >= 60000 ? modified : '')
    if (this.validator && this.validator !== version) this.failure('version-changed')
    else if (!version) this.item.rangeReason = 'no-validator'
    else if (coding && coding.toLowerCase() !== 'identity') this.item.rangeReason = 'content-encoding'
    else if (!validResponse(range, piece.last - piece.first + 1, piece, this.item.total)) {
      this.item.rangeReason = 'range-mismatch'
    } else {
      this.validator = version
      return true
    }
    return false
  }

  private update(force: boolean = false): void {
    const now = Date.now()
    if (!force && now - this.lastUpdate < 160) return
    this.lastUpdate = now
    let received = this.done
    this.progress.forEach((value: number) => { received += value })
    sample(this.item, Math.min(this.done < this.item.total ? this.item.total - 1 : this.item.total, received), now)
  }

  private async pooled(fd: number, index: number, piece: ByteSlice, pool: RangePool): Promise<void> {
    const key = String(index)
    for (let attempt = 0; attempt <= 2; attempt++) {
      try {
        if (this.stopped || this.failed) return
        await pool.get(piece, this.validator, (length: number) => {
          if (this.stopped || this.failed || !this.validator) return
          this.progress.set(key, length)
          this.update()
        }, async (reply: RangeReply) => {
          if (this.stopped || this.failed) return
          if (!this.check(reply.status, reply.encoding, reply.range, reply.tag, reply.modified, reply.date, piece)) {
            throw new Error('invalid')
          }
          if (await fs.write(fd, reply.bytes, { offset: piece.first }) !== reply.bytes.byteLength) {
            throw new Error('storage')
          }
          this.progress.delete(key)
          this.complete.add(index)
          this.done += reply.bytes.byteLength
        }, this.item.total)
        return
      } catch (error) {
        const message = (error as Error).message
        if (this.stopped || this.failed) return
        if (pool.disconnected) {
          this.networkLost = true
          throw new Error('offline')
        }
        if (message !== 'transient' || attempt === 2) throw new Error(message)
        this.progress.delete(key)
        this.item.retries++
        await new Promise<void>((resolve) => setTimeout(resolve, (attempt + 1) * 350 + Math.floor(Math.random() * 150)))
      } finally {
        this.progress.delete(key)
        this.update()
      }
    }
  }

  private transfer(task: request.agent.Task, piece: ByteSlice): Promise<void> {
    // Admission can change while the system creates the range reservation.
    const url = this.source?.url() ?? this.config.url
    if (RangePool.cooling(url)) return Promise.reject(new Error('limited'))
    return new Promise<void>((resolve, reject) => {
      let accepted = false
      let settled = false
      let timer = -1
      const finish = (ok: boolean, reason: string = 'transient'): void => {
        if (settled) return
        settled = true
        this.activity(-1)
        clearTimeout(timer)
        this.abort.delete(task.tid)
        if (ok) resolve()
        else reject(new Error(reason))
      }
      const watch = (): void => {
        clearTimeout(timer)
        timer = setTimeout(() => finish(false), 45000)
      }
      this.abort.set(task.tid, () => finish(false))
      task.on('response', (response: request.agent.HttpResponse) => {
        if (settled) return
        try { accepted = this.accepts(response, piece) } catch { accepted = false }
        if (!accepted) {
          const code = response.statusCode
          let limited = code === 429
          if (limited || code === 503) {
            try { limited = RangePool.defer(url, headerValue(response, 'retry-after')) || limited } catch {}
          }
          finish(false, expiredStatus(code) ? 'denied' : limited ? 'limited' :
            code === 408 || code >= 500 ? 'transient' : 'invalid')
        }
      })
      task.on('progress', (value: request.agent.Progress) => {
        if (settled || !accepted) return
        if (value.processed > piece.last - piece.first + 1) { finish(false); return }
        if (value.processed > (this.progress.get(task.tid) ?? 0)) {
          watch()
        }
        this.progress.set(task.tid, value.processed)
        this.update()
      })
      task.on('completed', () => finish(accepted))
      task.on('failed', () => finish(false))
      task.on('pause', () => finish(false))
      task.on('remove', () => finish(false))
      watch()
      this.activity(1)
      try { task.start().catch(() => finish(false)) } catch { finish(false) }
    })
  }

  private async fetch(fd: number, index: number, piece: ByteSlice): Promise<void> {
    if (this.pool) return this.pooled(fd, index, piece, this.pool)
    const path = this.ctx.cacheDir + '/wenxi-range-' + this.item.tid + '-' + index
    const original = this.source?.headers() ?? (this.config.headers ?? {}) as Record<string, string>
    const headers = rangeHeaders(original, this.validator)
    let task: request.agent.Task | undefined
    try {
      task = await request.agent.create(this.ctx, {
        action: request.agent.Action.DOWNLOAD, mode: request.agent.Mode.FOREGROUND,
        url: this.source?.url() ?? this.config.url, headers, saveas: path, overwrite: true,
        begins: piece.first, ends: piece.last, network: this.config.network, metered: this.config.metered,
        roaming: false, retry: false, redirect: false
      })
      if (this.stopped || this.failed) return
      await this.transfer(task, piece)
      const size = piece.last - piece.first + 1
      if (this.stopped || this.failed) return
      const file = await fs.open(path, fs.OpenMode.READ_ONLY)
      try {
        if ((await fs.stat(file.fd)).size !== size) throw new Error('分片大小异常')
        const buffer = new ArrayBuffer(Math.min(size, 512 * 1024))
        for (let offset = 0; offset < size; offset += buffer.byteLength) {
          if (this.stopped || this.failed) return
          const count = Math.min(buffer.byteLength, size - offset)
          if (await fs.read(file.fd, buffer, { offset, length: count }) !== count ||
            await fs.write(fd, buffer, { offset: piece.first + offset, length: count }) !== count) {
            throw new Error('分片写入不完整')
          }
        }
      } finally { await fs.close(file.fd) }
      const blocks = Math.ceil(size / this.block)
      for (let n = index; n < index + blocks; n++) this.complete.add(n)
      this.done += size
    } finally {
      if (task) {
        this.abort.delete(task.tid)
        this.progress.delete(task.tid)
        this.update()
        try { await request.agent.remove(task.tid) } catch {}
      }
      try { if (fs.accessSync(path)) await fs.unlink(path) } catch {}
    }
  }

  private async worker(fd: number): Promise<void> {
    try {
      while (!this.stopped && !this.failed) {
        const priority = this.pool ? this.playing?.priority(this.cursor, this.reserved) : undefined
        let index = priority ?? this.complete.nextMissing(this.cursor)
        if (priority !== undefined) this.reserved.add(index)
        else {
          while (this.reserved.has(index)) index = this.complete.nextMissing(index + 1)
          this.cursor = index + 1
        }
        const start = this.probe + index * this.block
        if (start >= this.item.total) return
        // Reserve the entire missing run before awaiting so a second worker
        // cannot request the same bytes.
        if (!this.pool) {
          const end = Math.min(this.item.total, start + BLOCK_SIZE)
          while (this.probe + this.cursor * this.block < end && !this.complete.has(this.cursor)) this.cursor++
        }
        const next = priority === undefined ? this.cursor : index + 1
        const end = Math.min(this.item.total, this.probe + next * this.block)
        try {
          await this.fetch(fd, index, new ByteSlice(start, end - 1))
        } finally {
          if (priority !== undefined) this.reserved.delete(index)
        }
        if (!this.failed && !this.stopped) await this.save(fd, false)
      }
    } catch (error) {
      if (this.stopped || this.failed) return
      this.failed = true
      this.playbackRevision++
      this.playing = undefined
      const message = (error as Error).message
      this.failure(message)
      if (this.saved > 0 || this.done > this.probe || !!this.pool || message === 'denied' || message === 'limited') {
        this.retained = true
        this.item.detail = message === 'denied' ? '下载地址已失效，请重新解析' : message === 'invalid' ? '文件已变化，请重新解析' : message === 'limited' ?
          '网盘限制了并发请求，请稍后重试' : '传输中断，可继续下载'
      }
      this.pool?.cancel()
      this.abort.forEach((cancel: () => void) => cancel())
    }
  }

  // The checkpoint stores only verified offsets and the server version. It
  // never contains a URL or any session or request headers.
  private async save(fd: number, force: boolean): Promise<void> {
    if (this.flushing || !this.checkpoint || !this.done || this.done === this.saved || !this.complete.has(-1)) return
    if (!force && (Date.now() - this.lastSave < 8000 || this.done - this.saved < 1024 * 1024)) return
    this.lastSave = Date.now()
    const bytes = this.done
    const temp = this.checkpoint + '.tmp'
    this.flushing = true
    try {
      // Snapshot before yielding: another worker can finish during either fsync.
      const text = encodeRanges(this.complete, this.item.tid, this.validator, this.item.total,
        this.probe, this.block, bytes)
      if (!text) return
      const data = new util.TextEncoder().encodeInto(text)
      if (data.byteLength > CHECKPOINT_LIMIT) return
      await fs.fsync(fd)
      const file = await fs.open(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
      try {
        if (fs.writeSync(file.fd, data.buffer as ArrayBuffer) !== data.byteLength) throw new Error('checkpoint')
        await fs.fsync(file.fd)
      } finally { await fs.close(file.fd) }
      await fs.rename(temp, this.checkpoint)
      this.saved = bytes
    } catch {
      // A partial checkpoint is never accepted. The previous one remains valid.
      try { if (fs.accessSync(temp)) fs.unlinkSync(temp) } catch {}
    } finally { this.flushing = false }
  }

  private restore(size: number): void {
    if (this.restored || this.done || !size || size > this.item.total) return
    this.restored = true
    try {
      if (!fs.accessSync(this.checkpoint) || fs.statSync(this.checkpoint).size > CHECKPOINT_LIMIT) return
      const state = decodeRanges(fs.readTextSync(this.checkpoint), this.item.tid,
        this.item.total, size, this.streamingBlock())
      if (!state) return
      this.probe = state.probe
      this.block = state.block
      this.complete = state.complete
      this.validator = state.version
      this.saved = state.done
      this.done = state.done
      this.update(true)
    } catch {}
  }

  private async run(path: string): Promise<boolean> {
    this.checkpoint = path + '.ranges'
    let pool: RangePool | undefined
    try {
      const cap = this.routeLimit(path)
      if (cap >= 16 || (cap > 1 && isMedia(this.item.name))) {
        const metered = this.item.rangeMode === 'auto' ? lanesFor(this.item.platform, 0, false) : 0
        const headers = this.source?.headers() ?? (this.config.headers ?? {}) as Record<string, string>
        pool = new RangePool(this.source?.url() ?? this.config.url, headers,
          this.item.wifi, cap, metered, (delta: number) => this.activity(delta), this.ceiling())
        this.pool = pool
        if (!await pool.open()) {
          this.item.rangeReason = 'pool-unavailable'
          await pool.close()
          this.pool = undefined
          pool = undefined
          if (this.stopped) return false
        }
      }
      if (this.stopped) return false
      this.item.transport = this.pool ? 'stream' : 'agent-ranges'
      const file = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)
      try {
        const length = (await fs.stat(file.fd)).size
        if (length > this.item.total) throw new Error('storage')
        this.restore(length)
        this.chooseBlock()
        if (!this.complete.has(-1)) await this.fetch(file.fd, -1, new ByteSlice(0, this.probe - 1))
        if (this.stopped) return false
        const count = Math.min(this.pool ? this.ceiling() : Math.min(cap, 8),
          Math.ceil((this.item.total - this.probe) / this.block))
        this.item.detail = ''
        const workers: Promise<void>[] = []
        // Ramp up by waves. Tiny files finish without starting the full pool.
        for (let i = 0; i < count; i++) {
          if (this.failed || this.stopped || this.probe + this.cursor * this.block >= this.item.total) break
          if (i >= 16 && (i & (i - 1)) === 0) {
            await new Promise<void>((resolve) => setTimeout(resolve, 220))
          }
          // Slots.take allocates no payload buffer until admission. Queued
          // workers can start when the route recovers without touching offsets.
          if (this.failed || this.stopped) break
          workers.push(this.worker(file.fd))
        }
        await Promise.all(workers)
        this.update(true)
        if (this.failed || this.stopped) return false
        if (this.done !== this.item.total) throw new Error('invalid')
        await fs.fsync(file.fd)
        await this.save(file.fd, true)
        if ((await fs.stat(file.fd)).size !== this.item.expectedSize) throw new Error('storage')
        return true
      } finally {
        if (this.stopped || this.retained) await this.save(file.fd, true)
        await fs.close(file.fd)
      }
    } catch (err) {
      const reason = (err as Error).message
      this.networkLost = !!pool?.disconnected
      if (!this.stopped) this.failure(this.networkLost ? 'offline' : reason)
      this.retained = this.networkLost || this.done > 0 || ['limited', 'denied', 'storage'].includes(reason)
      if (reason === 'limited') this.item.detail = '网盘限制了并发请求，请稍后重试'
      else if (reason === 'denied') this.item.detail = '下载地址已失效，请重新解析'
      else if (reason === 'storage') this.item.detail = '写入失败，请检查存储空间'
      return false
    } finally {
      if (pool) await pool.close()
      this.pool = undefined
      this.item.activeLanes = 0
      this.update(true)
    }
  }

  // Never change authorization while a previous worker may still write.
  // run() settles every reader and closes the old descriptor before renewal.
  private async attempts(path: string): Promise<boolean> {
    const source = this.source
    while (!this.stopped) {
      if (this.needsSource && source) {
        this.retained = true
        if (!source.retire(this.item)) {
          this.item.detail = '无法保存下载状态，请检查剩余空间'
          return false
        }
        if (!source.canRenew()) return false
        // A date alone cannot identify an original after reauthorization.
        if (this.done && !this.validator.startsWith('"')) {
          this.item.detail = '无法核实原文件版本，请重新解析'
          return false
        }
        try {
          const ticket = await source.next(this.item, () => !this.stopped)
          if (this.stopped) return false
          if (this.done && source.url() !== ticket.url) {
            // ETags are scoped to the resource. Two CDNs may reuse a tag for
            // different bytes. A different URL must supply every byte anew.
            for (const path of [this.checkpoint, this.checkpoint + '.tmp']) {
              if (fs.accessSync(path)) fs.unlinkSync(path)
            }
            this.playing = undefined
            this.complete = new VerifiedRanges()
            this.saved = 0
            this.done = 0
            this.restored = true
            this.item.rate = 0
            this.item.received = 0
            this.item.sampleTime = 0
          }
          source.accept(ticket)
          this.needsSource = false
          this.item.retries++
        } catch (error) {
          if ((error as Error).message === 'offline') this.networkLost = true
          if (!this.stopped) this.item.detail = '无法更新下载地址，请重新解析'
          return false
        }
      }
      this.failed = false
      this.cursor = 0
      this.retained = false
      this.item.rangeReason = ''
      this.item.detail = ''
      // A restored job has a saved progress value before run() opens the
      // checkpoint. Do not replace that value with zero during a cooldown.
      const url = source?.url() ?? this.config.url
      const blocked = RangePool.cooling(url)
      const complete = !blocked && await this.run(path)
      if (blocked || (!complete && !this.retained && RangePool.cooling(url))) {
        // Another job may have received the refusal during the probe.
        // Never retry it as a whole-file download on the same busy host.
        this.retained = true
        this.item.rangeReason = 'limited'
        this.item.detail = '网盘限制了并发请求，请稍后重试'
      }
      if (this.changed) {
        this.retained = true
        this.item.rangeReason = 'version-changed'
        return false
      }
      // The OS reservation still has the original URL. Never fall back to
      // that stale request after successfully reauthorizing the range job.
      if (source?.replaced()) this.retained = true
      if (complete || this.item.rangeReason !== 'denied') return complete
      this.item.sourceExpired = true
      if (!source) return false
      this.needsSource = true
    }
    return false
  }

  preserve(): boolean { return this.retained }
  disconnected(): boolean { return this.networkLost }

  playback(path: string, available: () => boolean): PlaybackWindow | undefined {
    if (!this.pool || this.item.phase !== Phase.Running || !this.validator || !this.complete.has(-1) ||
      this.stopped || this.failed || this.changed || !available()) return undefined
    const complete = this.complete
    const tag = this.validator
    const revision = ++this.playbackRevision
    const valid = (): boolean => revision === this.playbackRevision && !this.stopped && !this.failed &&
      !this.changed && this.complete === complete && this.validator === tag && available()
    this.playing = new PlaybackWindow(path, this.item.total, complete, this.block, this.probe, valid,
      (): boolean => this.item.phase === Phase.Done)
    this.pool.needed = (): number[] => this.playing?.needed() ?? []
    return this.playing
  }

  start(path: string): Promise<boolean> {
    this.playbackRevision++
    this.playing = undefined
    this.stopped = false
    this.failed = false
    this.retained = false
    this.networkLost = false
    this.cursor = 0
    this.item.rangeReason = ''
    this.item.activeLanes = 0
    this.item.total = this.item.expectedSize
    this.item.phase = Phase.Running
    this.item.detail = ''
    this.item.sampleTime = 0
    this.source?.resetBudget()
    this.work = this.attempts(path)
    return this.work
  }

  paused(): boolean { return this.stopped }

  async pause(): Promise<void> {
    this.stopped = true
    this.source?.cancel()
    this.pool?.cancel()
    this.abort.forEach((cancel: () => void) => cancel())
    if (this.work) await this.work
  }
}
