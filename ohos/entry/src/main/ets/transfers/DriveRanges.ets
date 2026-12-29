import { common } from '@kit.AbilityKit'
import { request } from '@kit.BasicServicesKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { ByteSlice, Download, Phase, sample, validResponse } from './TransferModel'

const PROBE_SIZE = 64 * 1024
const BLOCK_SIZE = 8 * 1024 * 1024

function headerValue(response: request.agent.HttpResponse, key: string): string {
  let result = ''
  response.headers.forEach((values: string[], name: string) => {
    if (name.toLowerCase() === key && values.length === 1) result = values[0].trim()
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

  constructor(ctx: common.UIAbilityContext, config: request.agent.Config, item: Download, lanes: number) {
    this.ctx = ctx
    this.config = config
    this.item = item
    this.lanes = lanes
    this.block = lanes >= 16 ? 2 * 1024 * 1024 : BLOCK_SIZE
  }

  private accepts(res: request.agent.HttpResponse, piece: ByteSlice): boolean {
    if (res.statusCode !== 206) return false
    const encoding = headerValue(res, 'content-encoding').toLowerCase()
    const tag = headerValue(res, 'etag')
    const modified = headerValue(res, 'last-modified')
    const version = /^"[^"\r\n]+"$/.test(tag) ? tag :
      (/^[A-Za-z]{3}, \d\d [A-Za-z]{3} \d{4} \d\d:\d\d:\d\d GMT$/.test(modified) ? modified : '')
    if (!version || (this.validator && this.validator !== version) ||
      (encoding && encoding !== 'identity') ||
      !validResponse(headerValue(res, 'content-range'), piece.last - piece.first + 1, piece, this.item.total)) return false
    this.validator = version
    return true
  }

  private update(): void {
    let received = this.done
    this.progress.forEach((value: number) => { received += value })
    const now = Date.now()
    let writing = 0
    this.lastProgress.forEach((stamp: number) => { if (now - stamp <= 2000) writing++ })
    if (this.validator) this.item.detail = writing ? writing + ' 路接收' : ''
    sample(this.item, received, now)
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
      this.complete.add(index)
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
        const start = PROBE_SIZE + index * this.block
        if (start >= this.item.total) return
        if (!this.complete.has(index)) {
          await this.fetch(fd, index, new ByteSlice(start, Math.min(this.item.total, start + this.block) - 1))
        }
      }
    } catch {
      this.failed = true
      this.abort.forEach((cancel: () => void) => cancel())
    }
  }

  private async run(path: string): Promise<boolean> {
    try {
      const file = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)
      try {
        if (!this.complete.has(-1)) await this.fetch(file.fd, -1, new ByteSlice(0, PROBE_SIZE - 1))
        if (this.stopped) return false
        const count = Math.min(this.lanes, Math.ceil((this.item.total - PROBE_SIZE) / this.block))
        this.item.detail = ''
        const workers: Promise<void>[] = []
        for (let i = 0; i < count; i++) workers.push(this.worker(file.fd))
        await Promise.all(workers)
        if (this.failed || this.stopped || this.done !== this.item.total) return false
        await fs.fsync(file.fd)
        return (await fs.stat(file.fd)).size === this.item.expectedSize
      } finally { await fs.close(file.fd) }
    } catch { return false }
  }

  start(path: string): Promise<boolean> {
    this.stopped = false
    this.failed = false
    this.cursor = 0
    this.item.total = this.item.expectedSize
    this.item.phase = Phase.Running
    this.item.detail = '检测分片支持'
    this.item.sampleTime = 0
    this.work = this.run(path)
    return this.work
  }

  paused(): boolean { return this.stopped }

  async pause(): Promise<void> {
    this.stopped = true
    this.abort.forEach((cancel: () => void) => cancel())
    if (this.work) await this.work
  }
}
