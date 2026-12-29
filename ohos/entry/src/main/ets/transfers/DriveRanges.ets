import { RangePool, RangeReply } from './RangePool'
import { common } from '@kit.AbilityKit'
import { request } from '@kit.BasicServicesKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { ByteSlice, Download, Phase, sample, validResponse } from './TransferModel'

const PROBE_SIZE = 8 * 1024
const LEGACY_PROBE_SIZE = 64 * 1024
const BLOCK_SIZE = 8 * 1024 * 1024

function headerValue(response: request.agent.HttpResponse, key: string): string {
  let result = ''
  response.headers.forEach((values: string[], name: string) => {
    if (name.toLowerCase() === key && values.length === 1) result = values[0].trim()
  })
  return result
}

class PartialRanges {
  task: string = ''
  version: string = ''
  expected: number = 0
  probe?: number
  block: number = 0
  pieces: number[] = []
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
  private lastProgress: Map<string, number> = new Map<string, number>()
  private validator: string = ''
  private cursor: number = 0
  private complete: Set<number> = new Set<number>()
  private done: number = 0
  private progress: Map<string, number> = new Map<string, number>()
  private abort: Map<string, () => void> = new Map<string, () => void>()
  private stopped: boolean = false
  private failed: boolean = false
  private work?: Promise<boolean>
  private pool?: RangePool
  private checkpoint: string = ''
  private saved: number = 0
  private flushing: boolean = false
  private lastSave: number = 0
  private lastUpdate: number = 0
  private lastActive: number = 0
  private retained: boolean = false
  private restored: boolean = false
  private networkLost: boolean = false

  constructor(ctx: common.UIAbilityContext, config: request.agent.Config, item: Download, lanes: number) {
    this.ctx = ctx
    this.config = config
    this.item = item
    this.lanes = lanes
    this.block = this.streamingBlock()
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
    const verified = new Set<number>()
    const factor = this.block / preferred
    const count = Math.ceil((this.item.total - this.probe) / preferred)
    this.complete.forEach((n: number) => {
      if (n < 0) verified.add(n)
      else {
        for (let p = n * factor; p < Math.min(count, (n + 1) * factor); p++) verified.add(p)
      }
    })
    this.complete = verified
    this.block = preferred
  }

  private accepts(res: request.agent.HttpResponse, piece: ByteSlice): boolean {
    return this.check(res.statusCode, headerValue(res, 'content-encoding'), headerValue(res, 'content-range'),
      headerValue(res, 'etag'), headerValue(res, 'last-modified'), piece)
  }

  private check(status: number, coding: string, range: string, tag: string, modified: string, piece: ByteSlice): boolean {
    if (status !== 206) return false
    const encoding = coding.toLowerCase()
    const version = /^"[^"\r\n]+"$/.test(tag) ? tag :
      (/^[A-Za-z]{3}, \d\d [A-Za-z]{3} \d{4} \d\d:\d\d:\d\d GMT$/.test(modified) ? modified : '')
    if (!version || (this.validator && this.validator !== version) ||
      (encoding && encoding !== 'identity') ||
      !validResponse(range, piece.last - piece.first + 1, piece, this.item.total)) return false
    this.validator = version
    return true
  }

  private update(force: boolean = false): void {
    const now = Date.now()
    if (!force && now - this.lastUpdate < 160) return
    this.lastUpdate = now
    let received = this.done
    this.progress.forEach((value: number) => { received += value })
    let active = 0
    this.lastProgress.forEach((stamp: number) => { if (now - stamp <= 2000) active++ })
    this.lastActive = Math.max(this.lastActive, active)
    this.item.peakLanes = this.lastActive
    sample(this.item, Math.min(this.done < this.item.total ? this.item.total - 1 : this.item.total, received), now)
  }

  private async pooled(fd: number, index: number, piece: ByteSlice, pool: RangePool): Promise<void> {
    const key = String(index)
    for (let attempt = 0; attempt <= 2; attempt++) {
      try {
        if (this.stopped || this.failed) return
        await pool.get(piece, this.validator, (length: number) => {
          if (this.stopped || this.failed || !this.validator) return
          this.lastProgress.set(key, Date.now())
          this.progress.set(key, length)
          this.update()
        }, async (reply: RangeReply) => {
          if (this.stopped || this.failed) return
          if (!this.check(reply.status, reply.encoding, reply.range, reply.tag, reply.modified, piece)) {
            throw new Error('invalid')
          }
          if (await fs.write(fd, reply.bytes, { offset: piece.first }) !== reply.bytes.byteLength) {
            throw new Error('storage')
          }
          this.complete.add(index)
          this.done += reply.bytes.byteLength
        })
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
        this.lastProgress.delete(key)
        this.item.retries++
        await new Promise<void>((resolve) => setTimeout(resolve, (attempt + 1) * 350 + Math.floor(Math.random() * 150)))
      } finally {
        this.progress.delete(key)
        this.lastProgress.delete(key)
        this.update()
      }
    }
  }

  private transfer(task: request.agent.Task, piece: ByteSlice): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      let accepted = false
      let settled = false
      let timer = -1
      const finish = (ok: boolean): void => {
        if (settled) return
        settled = true
        clearTimeout(timer)
        this.abort.delete(task.tid)
        if (ok) resolve()
        else reject(new Error('分片传输失败'))
      }
      const watch = (): void => {
        clearTimeout(timer)
        timer = setTimeout(() => finish(false), 45000)
      }
      this.abort.set(task.tid, () => finish(false))
      task.on('response', (response: request.agent.HttpResponse) => {
        if (settled) return
        try { accepted = this.accepts(response, piece) } catch { accepted = false }
        if (!accepted) finish(false)
      })
      task.on('progress', (value: request.agent.Progress) => {
        if (settled || !accepted) return
        if (value.processed > piece.last - piece.first + 1) { finish(false); return }
        if (value.processed > (this.progress.get(task.tid) ?? 0)) {
          this.lastProgress.set(task.tid, Date.now())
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
      task.start().catch(() => finish(false))
    })
  }

  private async fetch(fd: number, index: number, piece: ByteSlice): Promise<void> {
    if (this.pool) return this.pooled(fd, index, piece, this.pool)
    const path = this.ctx.cacheDir + '/wenxi-range-' + this.item.tid + '-' + index
    const headers: Record<string, string> = { 'Accept-Encoding': 'identity' }
    const original = this.config.headers as Record<string, string>
    for (const key of Object.keys(original)) headers[key] = original[key]
    if (this.validator) headers['If-Range'] = this.validator
    let task: request.agent.Task | undefined
    try {
      task = await request.agent.create(this.ctx, {
        action: request.agent.Action.DOWNLOAD, mode: request.agent.Mode.FOREGROUND,
        url: this.config.url, headers, saveas: path, overwrite: true,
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
        this.lastProgress.delete(task.tid)
        this.update()
        try { await request.agent.remove(task.tid) } catch {}
      }
      try { if (fs.accessSync(path)) await fs.unlink(path) } catch {}
    }
  }

  private async worker(fd: number): Promise<void> {
    try {
      while (!this.stopped && !this.failed) {
        const index = this.cursor++
        const start = this.probe + index * this.block
        if (start >= this.item.total) return
        if (!this.complete.has(index)) {
          // Keep the checkpoint's fine-grained bitmap. Reserve the entire run
          // before awaiting so a second worker cannot request the same bytes.
          if (!this.pool) {
            const end = Math.min(this.item.total, start + BLOCK_SIZE)
            while (this.probe + this.cursor * this.block < end && !this.complete.has(this.cursor)) this.cursor++
          }
          const end = Math.min(this.item.total, this.probe + this.cursor * this.block)
          await this.fetch(fd, index, new ByteSlice(start, end - 1))
          if (!this.failed && !this.stopped) await this.save(fd, false)
        }
      }
    } catch (error) {
      if (this.stopped || this.failed) return
      this.failed = true
      if (this.pool && this.done > 0) {
        this.retained = true
        const message = (error as Error).message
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
    if (this.complete.size > 131072 || this.validator.length > 256) return
    this.lastSave = Date.now()
    const bytes = this.done
    const state = new PartialRanges()
    state.task = this.item.tid
    state.version = this.validator
    state.expected = this.item.total
    state.block = this.block
    state.probe = this.probe
    this.complete.forEach((n: number) => { state.pieces.push(n) })
    const temp = this.checkpoint + '.tmp'
    this.flushing = true
    try {
      await fs.fsync(fd)
      const file = await fs.open(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
      try {
        const text = JSON.stringify(state)
        if (fs.writeSync(file.fd, text) < text.length) throw new Error('checkpoint')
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
      if (!fs.accessSync(this.checkpoint) || fs.statSync(this.checkpoint).size > 2 * 1024 * 1024) return
      const state = JSON.parse(fs.readTextSync(this.checkpoint)) as PartialRanges
      const probe = state.probe ?? LEGACY_PROBE_SIZE
      if ((probe !== PROBE_SIZE && probe !== LEGACY_PROBE_SIZE) || state.task !== this.item.tid || state.expected !== this.item.total ||
        (state.block !== this.streamingBlock() && state.block !== BLOCK_SIZE) ||
        typeof state.version !== 'string' || !state.version || state.version.length > 256 || /[\r\n]/.test(state.version) ||
        !Array.isArray(state.pieces) || !state.pieces.includes(-1) || state.pieces.length > 131072) return
      const accepted = new Set<number>()
      let verified = 0
      for (const n of state.pieces) {
        if (!Number.isSafeInteger(n) || n < -1 || accepted.has(n)) return
        const start = n < 0 ? 0 : probe + state.block * n
        const end = n < 0 ? probe : Math.min(this.item.total, start + state.block)
        if (start >= end || end > size) return
        accepted.add(n)
        verified += end - start
      }
      this.probe = probe
      this.block = state.block
      this.complete = accepted
      this.validator = state.version
      this.saved = verified
      this.done = verified
      this.update(true)
    } catch {}
  }

  private async run(path: string): Promise<boolean> {
    this.checkpoint = path + '.ranges'
    let pool: RangePool | undefined
    try {
      if (this.lanes >= 16) {
        pool = new RangePool(this.config.url, (this.config.headers ?? {}) as Record<string, string>, this.item.wifi, this.lanes)
        this.pool = pool
        if (!await pool.open()) {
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
        const count = Math.min(this.pool ? this.lanes : Math.min(this.lanes, 8),
          Math.ceil((this.item.total - this.probe) / this.block))
        this.item.detail = ''
        const workers: Promise<void>[] = []
        // Ramp up by waves. Tiny files finish without starting the full pool.
        for (let i = 0; i < count; i++) {
          if (this.failed || this.stopped || this.probe + this.cursor * this.block >= this.item.total) break
          if (i >= 16 && (i & (i - 1)) === 0) {
            await new Promise<void>((resolve) => setTimeout(resolve, 220))
          }
          workers.push(this.worker(file.fd))
        }
        await Promise.all(workers)
        this.update(true)
        if (this.failed || this.stopped || this.done !== this.item.total) return false
        await fs.fsync(file.fd)
        return (await fs.stat(file.fd)).size === this.item.expectedSize
      } finally {
        if (this.stopped || this.retained) await this.save(file.fd, true)
        await fs.close(file.fd)
      }
    } catch (err) {
      const reason = (err as Error).message
      this.networkLost = !!pool?.disconnected
      this.retained = this.networkLost || this.done > 0 || ['limited', 'denied', 'storage'].includes(reason)
      if (reason === 'limited') this.item.detail = '网盘限制了并发请求，请稍后重试'
      else if (reason === 'denied') this.item.detail = '下载地址已失效，请重新解析'
      else if (reason === 'storage') this.item.detail = '写入失败，请检查存储空间'
      return false
    } finally {
      if (pool) await pool.close()
      this.pool = undefined
      this.update(true)
    }
  }

  preserve(): boolean { return this.retained }
  disconnected(): boolean { return this.networkLost }

  start(path: string): Promise<boolean> {
    this.stopped = false
    this.failed = false
    this.retained = false
    this.networkLost = false
    this.cursor = 0
    this.item.total = this.item.expectedSize
    this.item.phase = Phase.Running
    this.item.detail = ''
    this.item.sampleTime = 0
    this.work = this.run(path)
    return this.work
  }

  paused(): boolean { return this.stopped }

  async pause(): Promise<void> {
    this.stopped = true
    this.pool?.cancel()
    this.abort.forEach((cancel: () => void) => cancel())
    if (this.work) await this.work
  }
}
