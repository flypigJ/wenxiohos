import { MAX_STREAM_SPAN, RangePool, RangeReply, RangeRetries } from './RangePool'
import { Pan115Ticket } from './Pan115Ticket'
import { AccountStore } from '../cloud/AccountStore'
import { RestoredRanges, VerifiedRanges, PROBE_SIZE, BLOCK_SIZE, CHECKPOINT_LIMIT, encodeRanges, decodeRanges } from './RangeCheckpoint'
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

// Only use a date as a strong validator when the origin's Date proves
// it predates this response by at least a minute. Never promote a weak tag.
function rangeVersion(tag: string, modified: string, date: string): string {
  const httpDate = /^[A-Za-z]{3}, \d\d [A-Za-z]{3} \d{4} \d\d:\d\d:\d\d GMT$/
  return /^"[^"\x00-\x20\x7f]+"$/.test(tag) ? tag :
    (!tag && httpDate.test(modified) && httpDate.test(date) &&
      Date.parse(date) - Date.parse(modified) >= 60000 ? modified : '')
}

// Foreground system tasks download into a temporary file before the
// checked bytes can be written. Share the original 8 x 8 MiB scratch
// allowance across the queue, even when several folders run together.
interface PendingSystemRange {
  owner: DriveRanges
  bytes: number
  ready: (accepted: boolean) => void
}

class SystemRangeBudget {
  static readonly limit: number = 64
  static readonly scratch: number = 64 * 1024 * 1024
  private static tasks: number = 0
  private static bytes: number = 0
  private static pending: PendingSystemRange[] = []

  static take(owner: DriveRanges, bytes: number): Promise<boolean> {
    if (!Number.isSafeInteger(bytes) || bytes < 1 || bytes > BLOCK_SIZE) throw new Error('invalid')
    return new Promise<boolean>((ready) => {
      SystemRangeBudget.pending.push({ owner, bytes, ready })
      SystemRangeBudget.admit()
    })
  }

  private static admit(): void {
    while (SystemRangeBudget.pending.length && SystemRangeBudget.tasks < SystemRangeBudget.limit) {
      const next = SystemRangeBudget.pending[0]
      if (SystemRangeBudget.bytes + next.bytes > SystemRangeBudget.scratch) return
      SystemRangeBudget.pending.shift()
      SystemRangeBudget.bytes += next.bytes
      SystemRangeBudget.tasks++
      next.ready(true)
    }
  }

  static release(bytes: number): void {
    SystemRangeBudget.tasks--
    SystemRangeBudget.bytes -= bytes
    SystemRangeBudget.admit()
  }

  static cancel(owner: DriveRanges): void {
    SystemRangeBudget.pending = SystemRangeBudget.pending.filter((wait: PendingSystemRange) => {
      if (wait.owner !== owner) return true
      wait.ready(false)
      return false
    })
    SystemRangeBudget.admit()
  }
}

// Range requests inherit the original Wi-Fi and redirect restrictions. Each response
// must identify the same object. A rejected probe returns control to the original task.
export class DriveRanges {
  private ctx: common.UIAbilityContext
  private config: request.agent.Config
  private item: Download
  private lanes: number
  private systemLanes: number = 0
  private reportedMismatch: boolean = false
  private probe: number = PROBE_SIZE
  private block: number
  private validator: string = ''
  private cursor: number = 0
  private complete: VerifiedRanges = new VerifiedRanges()
  private done: number = 0
  private receiving: number = 0
  private progress: Map<string, number> = new Map<string, number>()
  private abort: Map<string, () => void> = new Map<string, () => void>()
  private stopped: boolean = false
  private failed: boolean = false
  private changed: boolean = false
  private work?: Promise<boolean>
  private pool?: RangePool
  private retry?: RangeRetries
  private playing?: PlaybackWindow
  private playbackRevision: number = 0
  private reserved: Set<number> = new Set()
  private checkpoint: string = ''
  private savedLocation: string = ''
  private reopened?: fs.Stat
  private saved: number = 0
  private flushing: boolean = false
  private lastSave: number = 0
  private lastUpdate: number = 0
  private retained: boolean = false
  private restored: boolean = false
  private networkLost: boolean = false
  private readonly source?: DownloadSource
  private ticket?: Pan115Ticket
  private readonly fallback?: () => void
  private needsSource: boolean = false

  constructor(ctx: common.UIAbilityContext, config: request.agent.Config, item: Download, lanes: number,
    source?: DownloadSource, fallback?: () => void) {
    this.source = source
    this.fallback = fallback
    this.needsSource = !!source && item.sourceExpired === true
    this.ctx = ctx
    this.config = config
    this.item = item
    this.lanes = lanes
    this.block = this.streamingBlock()
  }

  private profile(): string {
    return this.item.platform === 'quark' && this.item.fast ? 'quark_fast' : this.item.platform
  }

  // Avoid occupying a queue slot just to wait for a known busy URL.
  // Each actual fetch still takes its own slot, including after renewal.
  canStart(): boolean {
    if (this.item.platform !== 'pan115' || this.needsSource) return true
    return Pan115Ticket.from(this.source?.url() ?? this.config.url)?.canStart() ?? true
  }

  // A checkpoint keeps its original geometry. Its admission limit can
  // recover independently, subject to the same global 64 MiB buffer budget.
  private ceiling(): number {
    if (this.item.rangeMode !== 'auto') return this.lanes
    return Math.min(lanesFor(this.profile(), 0, true), 64 * 1024 * 1024 / this.streamingBlock())
  }

  routeLimit(path: string): number {
    if (this.item.rangeMode !== 'auto') return this.lanes
    const cap = lanesFor(this.profile(), 0, WifiAccess.unmetered())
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

  private probeResult(status: number, version?: string): void {
    this.item.httpStatus = Number.isInteger(status) && status >= 100 && status <= 599 ? status : 0
    const protocol = typeof version === 'string' ? version.replace(/^HTTP\//i, '') : ''
    this.item.httpVersion = ['1.0', '1.1', '2', '2.0', '3', '3.0'].includes(protocol) ? protocol : ''
  }

  private payload(delta: number): void {
    this.receiving = Math.max(0, this.receiving + delta)
    this.item.usedLanes = Math.max(this.item.usedLanes, this.receiving)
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
    const preferred = (this.pool || this.systemLanes > 8) ? this.streamingBlock() : BLOCK_SIZE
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
    const range = headerValue(res, 'content-range')
    const accepted = this.check(res.statusCode, headerValue(res, 'content-encoding'), range,
      headerValue(res, 'etag'), headerValue(res, 'last-modified'), headerValue(res, 'date'), piece)
    if (!accepted && res.statusCode === 206 && !this.changed && piece.first > 0 &&
      this.item.rangeReason === 'range-mismatch' && this.validator) {
      // A partial reply is never written unless the entire requested
      // interval was returned. Only a well-formed response for the same
      // entity and same total may trigger one clean re-fetch.
      const span = /^bytes (\d+)-(\d+)\/(\d+)$/i.exec(range)
      if (!this.reportedMismatch) {
        this.reportedMismatch = true
        // Record only the relationship of the bounds. Never log URLs,
        // headers, byte counts, filenames or task identifiers.
        const start = !span ? 'unknown' : Number(span[1]) === piece.first ? 'same' :
          Number(span[1]) < piece.first ? 'earlier' : 'later'
        const end = !span ? 'unknown' : Number(span[2]) === piece.last ? 'same' :
          Number(span[2]) < piece.last ? 'earlier' : 'later'
        console.warn('WenxiRange rejected start=' + start + ' end=' + end)
      }
      if (span && Number(span[3]) === this.item.total && Number(span[1]) <= Number(span[2]) &&
        Number(span[2]) < this.item.total) throw new Error('wrong-interval')
    }
    return accepted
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
    const version = rangeVersion(tag, modified, date)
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

  private committed(index: number, size: number): void {
    const count = Math.ceil(size / this.block)
    for (let n = index; n < index + count; n++) this.complete.add(n)
    this.done += size
  }

  private async pooled(fd: number, index: number, piece: ByteSlice, pool: RangePool): Promise<void> {
    const key = String(index)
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
        this.committed(index, reply.bytes.byteLength)
      }, this.item.total)
    } finally {
      this.progress.delete(key)
      this.update()
    }
  }

  private transfer(task: request.agent.Task, piece: ByteSlice): Promise<void> {
    // Admission can change while the system creates the range reservation.
    const url = this.source?.url() ?? this.config.url
    if (RangePool.cooling(url)) return Promise.reject(new Error('limited'))
    return new Promise<void>((resolve, reject) => {
      let accepted = false
      let settled = false
      let receiving = false
      let timer = -1
      const finish = (ok: boolean, reason: string = 'request-failed'): void => {
        if (settled) return
        settled = true
        if (receiving) this.payload(-1)
        this.activity(-1)
        clearTimeout(timer)
        this.abort.delete(task.tid)
        if (ok) resolve()
        else reject(new Error(reason))
      }
      const watch = (): void => {
        clearTimeout(timer)
        timer = setTimeout(() => finish(false, 'transient'), 45000)
      }
      this.abort.set(task.tid, () => finish(false))
      task.on('response', (response: request.agent.HttpResponse) => {
        if (settled) return
        if (piece.first === 0) this.probeResult(response.statusCode, response.version)
        try {
          accepted = this.accepts(response, piece)
        } catch (error) {
          finish(false, (error as Error).message === 'wrong-interval' ? 'wrong-interval' : 'invalid')
          return
        }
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
        if (!receiving && piece.first > 0 && value.processed > 0) {
          receiving = true
          this.payload(1)
        }
        if (value.processed > (this.progress.get(task.tid) ?? 0)) {
          watch()
        }
        this.progress.set(task.tid, value.processed)
        this.update()
      })
      task.on('completed', () => finish(accepted))
      task.on('failed', async () => {
        if (settled) return
        // The failed event alone does not distinguish a TCP timeout from
        // an invalid certificate, local I/O or an HTTP denial.
        try {
          const info = await request.agent.show(task.tid)
          if (settled) return
          if (info.progress.state === request.agent.State.FAILED) {
            if (info.faults === request.agent.Faults.TIMEOUT || info.faults === request.agent.Faults.TCP) {
              finish(false, 'transient')
              return
            }
            if (info.faults === request.agent.Faults.DISCONNECTED) {
              this.networkLost = true
              finish(false, 'offline')
              return
            }
            if (info.faults === request.agent.Faults.FSIO) { finish(false, 'storage'); return }
          }
        } catch {}
        finish(false)
      })
      task.on('pause', () => finish(false))
      task.on('remove', () => finish(false))
      watch()
      this.activity(1)
      try { task.start().catch(() => finish(false)) } catch { finish(false) }
    })
  }

  private async fetch(fd: number, index: number, piece: ByteSlice): Promise<void> {
    const pool = this.pool
    const ticket = this.ticket
    if (!this.retry) throw new Error('cancelled')
    try {
      let repeated = false
      let retryBlocks = false
      const previous = this.item.rangeReason
      await this.retry.request<void>(index, async (): Promise<void> => {
        if (ticket) await ticket.take(this)
        try {
          if (ticket && (this.failed || this.stopped || (this.item.owner &&
            !AccountStore.ownerAvailable(this.item.platform, this.item.owner)))) throw new Error('cancelled')
          if (pool) {
            if (!retryBlocks) {
              retryBlocks = index >= 0 && piece.last - piece.first + 1 > this.block
              return await this.pooled(fd, index, piece, pool)
            }
            // RangeRetries authorizes re-entry only for a transient read.
            // A slow route may not sustain the larger request. Commit its
            // original blocks independently and keep the same retry budget.
            for (let start = piece.first, n = index; start <= piece.last; start += this.block, n++) {
              if (this.failed || this.stopped) throw new Error('cancelled')
              if (this.complete.has(n)) continue
              await this.pooled(fd, n, new ByteSlice(start, Math.min(piece.last, start + this.block - 1)), pool)
            }
            return
          }
          await this.scheduledRange(fd, index, piece)
        } catch (err) {
          if (pool || (err as Error).message !== 'wrong-interval') throw err as Error
          if (repeated || !this.item.retryLimit || this.changed || this.stopped || this.failed) throw new Error('invalid')
          repeated = true
          throw new Error('wrong-interval')
        } finally { ticket?.release() }
      }, pool ? pool.limit() : this.systemLanes)
      if (repeated && !this.failed && !this.changed && this.item.rangeReason === 'range-mismatch') {
        this.item.rangeReason = previous === 'range-mismatch' ? '' : previous
      }
    } catch (error) {
      if (pool?.disconnected) {
        this.networkLost = true
        throw new Error('offline')
      }
      throw error as Error
    }
  }

  private async scheduledRange(fd: number, index: number, piece: ByteSlice): Promise<void> {
    const bytes = piece.last - piece.first + 1
    if (!await SystemRangeBudget.take(this, bytes)) throw new Error('cancelled')
    try {
      await this.systemRange(fd, index, piece)
    } finally {
      SystemRangeBudget.release(bytes)
    }
  }

  private agentLimit(cap: number): number {
    // Small jobs fit in one legacy wave. Avoid a large task-creation
    // cost for a file already covered by at most eight requests.
    if (this.item.total <= SystemRangeBudget.scratch) return Math.min(8, cap)
    return Math.min(cap, SystemRangeBudget.limit, Math.floor(this.item.total / (4 * 1024 * 1024)))
  }

  // Coalesce adjacent gaps, shortening the last wave so a single
  // connection cannot monopolize a large tail.
  private systemSpan(remaining: number): number {
    if (this.systemLanes <= 8) return BLOCK_SIZE
    const budget = Math.floor(SystemRangeBudget.scratch / this.systemLanes)
    const wave = Math.ceil(remaining / (2 * this.systemLanes * this.block))
    return Math.min(Math.floor(budget / this.block), Math.max(1, wave)) * this.block
  }

  // Keep the first request on every lane small. Subsequent requests grow
  // by at most 2x and aim for <=18s, well inside the 60s transfer timeout.
  // Count queueing, storage and backpressure as part of that sample.
  private streamSpan(remaining: number, previous: number, elapsed: number): number {
    if (!previous || elapsed < 0 || this.playing || this.lanes > 64 || this.profile() !== 'quark_fast' ||
      this.item.total < 64 * 1024 * 1024) return this.block
    const pace = previous * 18000 / Math.max(1, elapsed)
    const available = Math.floor(Math.min(MAX_STREAM_SPAN, previous * 2, pace) / this.block)
    const wave = Math.round(remaining / (2 * this.lanes * this.block))
    return Math.max(1, Math.min(available, wave)) * this.block
  }

  private async systemRange(fd: number, index: number, piece: ByteSlice): Promise<void> {
    if (this.stopped || this.failed) return
    if (RangePool.cooling(this.source?.url() ?? this.config.url)) throw new Error('limited')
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
      this.committed(index, size)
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
    let previous = 0
    let elapsed = 0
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
        if (priority === undefined) {
          const remaining = this.item.total - start
          const span = this.pool ? this.streamSpan(remaining, previous, elapsed) : this.systemSpan(remaining)
          const limit = Math.min(this.item.total, start + span)
          while (this.probe + this.cursor * this.block < limit && !this.complete.has(this.cursor) &&
            !this.reserved.has(this.cursor)) this.cursor++
        }
        const next = priority === undefined ? this.cursor : index + 1
        const end = Math.min(this.item.total, this.probe + next * this.block)
        try {
          const before = Date.now()
          const retries = this.item.retries
          await this.fetch(fd, index, new ByteSlice(start, end - 1))
          previous = retries === this.item.retries && priority === undefined ? end - start : 0
          elapsed = Date.now() - before
        } finally {
          if (priority !== undefined) this.reserved.delete(index)
        }
        if (!this.failed && !this.stopped) await this.save(fd, false)
      }
    } catch (error) {
      if (this.stopped || this.failed) return
      this.failed = true
      SystemRangeBudget.cancel(this)
      this.playbackRevision++
      this.playing = undefined
      const message = (error as Error).message
      this.failure(message)
      if (this.saved > 0 || this.done > this.probe || !!this.pool ||
        ['denied', 'limited', 'transient', 'offline', 'storage'].includes(message)) {
        this.retained = true
        this.item.detail = message === 'denied' ? '下载地址已失效，请重新解析' : message === 'invalid' ? '文件已变化，请重新解析' : message === 'limited' ?
          '网盘限制了并发请求，请稍后重试' : '传输中断，可继续下载'
      }
      this.cancelRetries()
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
      const location = this.item.original && this.source ? this.source.locationKey(this.item.tid) : ''
      const text = encodeRanges(this.complete, this.item.tid, this.validator, this.item.total,
        this.probe, this.block, bytes, location)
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

  private readCheckpoint(size: number): RestoredRanges | undefined {
    if (!size || size > this.item.expectedSize || !fs.accessSync(this.checkpoint) ||
      fs.statSync(this.checkpoint).size > CHECKPOINT_LIMIT) return undefined
    return decodeRanges(fs.readTextSync(this.checkpoint), this.item.tid,
      this.item.expectedSize, size, this.streamingBlock())
  }

  private applyCheckpoint(state: RestoredRanges): void {
    this.probe = state.probe
    this.block = state.block
    this.complete = state.complete
    this.validator = state.version
    this.saved = state.done
    this.done = state.done
    this.update(true)
  }

  private samePartial(current: fs.Stat): boolean {
    const saved = this.reopened
    return !!saved && current.isFile() && current.ino === saved.ino && current.size === saved.size &&
      current.mtimeNs === saved.mtimeNs && current.ctimeNs === saved.ctimeNs
  }

  // A cold renewal has no trustworthy in-memory URL. Old checkpoints
  // without a resource identity remain eligible only for normal resumes.
  reopenExpired(path: string): boolean {
    if (!this.needsSource || !this.source || !this.item.original || this.lanes < 2) return false
    try {
      this.checkpoint = path + '.ranges'
      const partial = fs.statSync(path)
      if (!partial.isFile() || !partial.ino || partial.ctimeNs === undefined || partial.mtimeNs === undefined) return false
      const state = this.readCheckpoint(partial.size)
      if (!state || !state.location || !state.version.startsWith('"') ||
        state.done >= this.item.expectedSize) return false
      this.restored = true
      this.savedLocation = state.location
      this.reopened = partial
      this.item.total = this.item.expectedSize
      this.applyCheckpoint(state)
      return true
    } catch { return false }
  }

  private restore(size: number): void {
    if (this.restored || this.done || !size || size > this.item.total) return
    this.restored = true
    try {
      const state = this.readCheckpoint(size)
      if (!state || state.location && this.source?.locationKey(this.item.tid) !== state.location) return
      this.applyCheckpoint(state)
    } catch {}
  }

  private cancelRetries(): void {
    this.retry?.cancel()
    this.ticket?.cancel(this)
  }

  private async run(path: string): Promise<boolean> {
    this.checkpoint = path + '.ranges'
    this.retry = new RangeRetries(this.item, () => this.done)
    let pool: RangePool | undefined
    try {
      const url = this.source?.url() ?? this.config.url
      this.ticket = this.item.platform === 'pan115' ? Pan115Ticket.from(url) : undefined
      // Refresh and cold resume must read the current ticket. Keep the saved
      // block geometry and the user's choice independent of its live limit.
      const route = this.routeLimit(path)
      const maximum = Math.min(this.ceiling(), this.ticket?.limit ?? Number.MAX_SAFE_INTEGER)
      const cap = Math.min(route, maximum)
      if (route >= 16 || (route > 1 && isMedia(this.item.name))) {
        const metered = this.item.rangeMode === 'auto' ? Math.min(maximum, lanesFor(this.profile(), 0, false)) : 0
        const headers = this.source?.headers() ?? (this.config.headers ?? {}) as Record<string, string>
        pool = new RangePool(url, headers,
          this.item.wifi, cap, metered, (delta: number) => this.activity(delta), maximum)
        pool.observation = {
          version: rangeVersion,
          probe: (status: number, version?: string) => this.probeResult(status, version),
          payload: (delta: number) => this.payload(delta),
          timing: (handshake: boolean) => {
            this.item.timedRanges++
            if (handshake) this.item.tlsRanges++
          }
        }
        this.pool = pool
        if (await pool.open()) {
          pool.onCancel = () => this.cancelRetries()
        } else {
          this.item.rangeReason = pool.unavailable || 'pool-unavailable'
          await pool.close()
          this.pool = undefined
          pool = undefined
          if (this.stopped) return false
        }
      }
      if (this.stopped) return false
      this.systemLanes = this.pool ? 0 : this.agentLimit(cap)
      this.item.transport = this.pool ? 'stream' : 'agent-ranges'
      const file = await fs.open(path, this.reopened ? fs.OpenMode.READ_WRITE : fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)
      try {
        const partial = await fs.stat(file.fd)
        if (this.reopened && !this.samePartial(partial)) throw new Error('version-changed')
        this.reopened = undefined
        const length = partial.size
        if (length > this.item.total) throw new Error('storage')
        this.restore(length)
        this.chooseBlock()
        if (!this.complete.has(-1)) await this.fetch(file.fd, -1, new ByteSlice(0, this.probe - 1))
        if (this.stopped) return false
        const count = Math.min(this.pool ? maximum : this.systemLanes,
          Math.ceil((this.item.total - this.probe) / this.block))
        this.item.detail = ''
        const workers: Promise<void>[] = []
        // Ramp up by waves. Tiny files finish without starting the full pool.
        for (let i = 0; i < count; i++) {
          if (this.failed || this.stopped || this.probe + this.cursor * this.block >= this.item.total) break
          if (i >= (this.pool ? 16 : 8) && (i & (i - 1)) === 0) {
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
      this.networkLost = this.networkLost || !!pool?.disconnected
      if (!this.stopped) this.failure(this.networkLost ? 'offline' : reason)
      this.retained = this.networkLost || this.done > 0 || ['limited', 'denied', 'storage', 'transient'].includes(reason)
      if (reason === 'limited') this.item.detail = '网盘限制了并发请求，请稍后重试'
      else if (reason === 'denied') this.item.detail = '下载地址已失效，请重新解析'
      else if (reason === 'storage') this.item.detail = '写入失败，请检查存储空间'
      return false
    } finally {
      if (pool) {
        await pool.close()
        // A slower throttled lane may have reported its headers while a
        // concurrent refusal was cancelling the rest. Do not renew on it.
        if (this.item.rangeReason === 'denied' && pool.limited()) this.failure('limited')
      }
      this.retry = undefined
      this.pool = undefined
      this.ticket = undefined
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
          // The queue may have waited for a slot or for sign-in. Recheck the
          // sandbox entry before discarding any checkpoint and again on open.
          if (this.reopened && !this.samePartial(fs.statSync(path))) {
            this.failure('version-changed')
            return false
          }
          const refused = this.item.rangeReason === 'denied' && this.lanes > 1 && !this.done && !this.saved
          const sameLocation = this.savedLocation ?
            source.locationKey(this.item.tid, ticket.url) === this.savedLocation : source.url() === ticket.url
          if (this.done && !sameLocation) {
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
          const switched = source.reprofile(this.item, ticket)
          if (switched) {
            // The original OS reservation has the refused URL. Even a
            // single-lane fallback must read only from the renewed grant.
            if (refused && !this.item.rangeLanes) this.fallback?.()
            this.lanes = Math.max(1, this.item.rangeLanes)
            this.receiving = 0
          }
          source.accept(ticket, switched ? this.item : undefined)
          this.savedLocation = ''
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
      this.item.rangeReason = this.lanes === 1 ? 'manual-single' : ''
      this.item.detail = ''
      // A restored job has a saved progress value before run() opens the
      // checkpoint. Do not replace that value with zero during a cooldown.
      const url = source?.url() ?? this.config.url
      const blocked = RangePool.cooling(url)
      const complete = !blocked && await this.run(path)
      const mayRetry = !this.retained || this.item.rangeReason === 'denied'
      if (blocked || this.item.rangeReason === 'limited' || (!complete && mayRetry && RangePool.cooling(url))) {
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
    this.item.peakLanes = 0
    this.item.usedLanes = 0
    this.item.timedRanges = 0
    this.item.tlsRanges = 0
    this.receiving = 0
    this.item.total = this.item.expectedSize
    this.item.phase = Phase.Running
    this.item.detail = ''
    this.item.sampleTime = 0
    // A newly migrated system job has already spent a renewal attempt.
    if (this.work) this.source?.resetBudget()
    this.work = this.attempts(path)
    return this.work
  }

  paused(): boolean { return this.stopped }

  async pause(): Promise<void> {
    this.stopped = true
    SystemRangeBudget.cancel(this)
    this.source?.cancel()
    this.cancelRetries()
    this.pool?.cancel()
    this.abort.forEach((cancel: () => void) => cancel())
    if (this.work) await this.work
  }
}
