// AGPL-3.0-only. No remote name, URL, grant or account identifier is a path.
import { fileIo as fs, statfs } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { sameStat } from '../uploads/UploadFile'

const CACHE_PREFIX = 'wenxi-drive-copy-v1-'
const CACHE_NAME = /^wenxi-drive-copy-v1-[a-f0-9]{32}-[A-Za-z0-9]{6}$/
const PAYLOAD = 'original'
const RESERVE = 32 * 1024 * 1024
const RETRY_BYTES = 512 * 1024 * 1024
const RETRY_MS = 5 * 60 * 1000

function cacheRoot(path: string): boolean {
  return path.startsWith('/') && path.length > 1 && path.length < 3800 &&
    !/[\\\x00-\x1f\x7f]/.test(path) && path.slice(1).split('/').every((v: string) => !!v && v !== '.' && v !== '..')
}

function directory(stat: fs.Stat): boolean {
  return stat.isDirectory() && !stat.isSymbolicLink()
}

function regular(stat: fs.Stat): boolean {
  return stat.isFile() && !stat.isSymbolicLink()
}

export class CopyCache {
  private static startup: Map<string, Promise<void>> = new Map()
  private static live: Set<string> = new Set()
  private static reserved: number = 0
  private static written: number = 0
  private static held: Map<CopyCache, number> = new Map()
  private root: string
  private rootIno?: bigint
  private dir: string = ''
  private dirIno?: bigint
  private fileIno?: bigint
  private initial?: fs.Stat
  private since: number = 0
  private expiry: number = -1
  private reserved: number = 0

  constructor(root: string) { this.root = root }

  static fitsRetry(bytes: number): boolean {
    return Number.isSafeInteger(bytes) && bytes > 0 && bytes <= RETRY_BYTES
  }

  // Retain only complete, already-opened originals. Active writes continue
  // to use statfs and reservations; these bytes are already on disk.
  hold(bytes: number, expired: () => void): boolean {
    if (!this.initial || this.initial.size !== bytes || !CopyCache.fitsRetry(bytes) ||
      CopyCache.held.size >= 2 || CopyCache.held.has(this)) return false
    let total = bytes
    for (const size of CopyCache.held.values()) total += size
    if (total > RETRY_BYTES) return false
    this.since = Date.now()
    this.expiry = setTimeout(expired, RETRY_MS)
    CopyCache.held.set(this, bytes)
    return true
  }

  take(): boolean {
    if (!CopyCache.held.delete(this)) return false
    clearTimeout(this.expiry)
    const elapsed = Date.now() - this.since
    return elapsed >= 0 && elapsed < RETRY_MS
  }

  // rmdir is recursive on HarmonyOS. Never pass it an unverified or nonempty
  // directory, including a directory containing a symlink or an unknown file.
  private static async remove(root: string, rootIno: bigint, dir: string, dirIno: bigint, fileIno?: bigint): Promise<void> {
    if (!dir.startsWith(root + '/') || !CACHE_NAME.test(dir.slice(root.length + 1))) return
    const current = await fs.lstat(root)
    if (!directory(current) || current.ino !== rootIno) return
    const stat = await fs.lstat(dir)
    if (!directory(stat) || stat.ino !== dirIno) return
    const files = await fs.listFile(dir, { listNum: 2 })
    if (files.length) {
      if (files.length !== 1 || files[0] !== PAYLOAD) return
      const entry = dir + '/' + PAYLOAD
      const file = await fs.lstat(entry)
      if (!regular(file) || (fileIno !== undefined && file.ino !== fileIno)) return
      const parent = await fs.lstat(dir)
      if (!directory(parent) || parent.ino !== dirIno) return
      await fs.unlink(entry)
    }
    if ((await fs.listFile(dir, { listNum: 1 })).length) return
    const empty = await fs.lstat(dir)
    if (directory(empty) && empty.ino === dirIno) await fs.rmdir(dir)
  }

  static async cleanup(root: string): Promise<void> {
    if (!cacheRoot(root)) return
    let pending = CopyCache.startup.get(root)
    if (!pending) {
      pending = CopyCache.scan(root)
      CopyCache.startup.set(root, pending)
    }
    await pending
  }

  private static async scan(root: string): Promise<void> {
    try {
      const top = await fs.lstat(root)
      if (!directory(top)) return
      for (const name of await fs.listFile(root)) {
        if (!CACHE_NAME.test(name)) continue
        const dir = root + '/' + name
        if (CopyCache.live.has(dir)) continue
        try {
          const entry = await fs.lstat(dir)
          if (!directory(entry) || CopyCache.live.has(dir)) continue
          await CopyCache.remove(root, top.ino, dir, entry.ino)
        } catch {}
      }
    } catch {}
  }

  private async checkDir(): Promise<void> {
    const top = await fs.lstat(this.root)
    if (!directory(top) || top.ino !== this.rootIno) throw new Error('copy-space')
    const stat = await fs.lstat(this.dir)
    if (!directory(stat) || stat.ino !== this.dirIno) throw new Error('copy-space')
  }

  async create(bytes: number): Promise<fs.File> {
    if (!cacheRoot(this.root)) throw new Error('copy-space')
    // Join any in-progress startup scan before publishing a new directory.
    await CopyCache.cleanup(this.root)
    const top = await fs.lstat(this.root)
    if (!directory(top)) throw new Error('copy-space')
    this.rootIno = top.ino
    // A concurrent relay can finish writing and release its reservation
    // while statfs is returning an older snapshot. Deduct those writes too.
    const before = CopyCache.written
    const free = await statfs.getFreeSize(this.root)
    const concurrent = CopyCache.written - before
    if (!Number.isSafeInteger(free) || free - concurrent - CopyCache.reserved - RESERVE < bytes) {
      throw new Error('copy-space')
    }
    this.reserved = bytes + RESERVE
    CopyCache.reserved += this.reserved
    const suffix = util.generateRandomUUID(true).replace(/-/g, '').toLowerCase()
    if (!/^[a-f0-9]{32}$/.test(suffix)) throw new Error('copy-space')
    const prefix = this.root + '/' + CACHE_PREFIX + suffix + '-'
    const dir = await fs.mkdtemp(prefix + 'XXXXXX')
    if (!dir.startsWith(prefix) || !CACHE_NAME.test(dir.slice(this.root.length + 1))) throw new Error('copy-space')
    this.dir = dir
    CopyCache.live.add(dir)
    this.dirIno = (await fs.lstat(dir)).ino
    await this.checkDir()
    if ((await fs.listFile(dir, { listNum: 1 })).length) throw new Error('copy-space')
    const file = await fs.open(dir + '/' + PAYLOAD, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY |
      fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK)
    try {
      const initial = await fs.stat(file.fd)
      if (!regular(initial) || initial.size !== 0) throw new Error('copy-space')
      this.fileIno = initial.ino
      await this.checkDir()
      return file
    } catch {
      await fs.close(file).catch(() => {})
      throw new Error('copy-space')
    }
  }

  consumed(n: number): void {
    CopyCache.written += n
    CopyCache.reserved -= n
    this.reserved -= n
  }

  release(): void {
    CopyCache.reserved -= this.reserved
    this.reserved = 0
  }

  matches(stat: fs.Stat): boolean {
    return !!this.initial && sameStat(this.initial, stat)
  }

  async readOnly(length: number): Promise<fs.File> {
    await this.checkDir()
    const path = this.dir + '/' + PAYLOAD
    const entry = await fs.lstat(path)
    if (!regular(entry) || entry.ino !== this.fileIno || entry.size !== length) throw new Error('copy-space')
    // A fresh read-only open starts at offset zero and cannot modify the cache.
    const file = await fs.open(path, fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK)
    try {
      const stat = await fs.stat(file.fd)
      if (!regular(stat) || stat.ino !== this.fileIno || stat.size !== length) throw new Error('copy-space')
      if (this.initial && !this.matches(stat)) throw new Error('copy-space')
      this.initial = stat
      await this.checkDir()
      return file
    } catch {
      await fs.close(file).catch(() => {})
      throw new Error('copy-space')
    }
  }

  async dispose(): Promise<void> {
    this.take()
    this.initial = undefined
    this.release()
    if (!this.dir) return
    try {
      if (this.rootIno !== undefined && this.dirIno !== undefined) {
        await CopyCache.remove(this.root, this.rootIno, this.dir, this.dirIno, this.fileIno)
      }
    } catch {
      // Cache reclamation may already have removed it. Retry orphans at startup.
    } finally {
      CopyCache.live.delete(this.dir)
      this.dir = ''
    }
  }
}
