// AGPL-3.0-only. Read-only, foreground equivalent of cross_transfer_relay.dart.
// A retry verifies membership and requests a fresh original; no link, session
// or local checkpoint is retained between attempts.
import { common } from '@kit.AbilityKit'
import { fileIo as fs, hash } from '@kit.CoreFileKit'
import { CopySource, ReuseFile } from './CopySource'
import { CopyCache } from './CopyCache'
import { checkCopyContent, checkCopyTarget, copyable } from './CopyPolicy'
import { DriveFile, contentMd5 } from '../Files'
import { DriveLogin } from '../DriveLogin'
import { AccountStore, CopyBinding } from '../AccountStore'
import { Personal } from '../Personal'
import { personalDownload } from '../Capabilities'
import { OnlineReader } from '../../media/OnlineReader'
import { WifiAccess } from '../../transfers/WifiAccess'

const COPY_CHUNK = 4 * 1024 * 1024

function copyFailure(error: Error, fallback: string): Error {
  const message = error.message ?? ''
  if (['copy-space', 'copy-changed', 'copy-reply', 'copy-network', 'copy-wifi', 'account', 'stopped'].includes(message)) {
    return new Error(message)
  }
  if (DriveLogin.expired(error) || /登录|账号|身份验证/.test(message)) return new Error('account')
  if (message === 'changed' || /变化|已删除|不存在|不匹配|已移除|已失效|撤回/.test(message)) return new Error('copy-changed')
  if (['redirect', 'manifest', 'range', 'limit', 'denied'].includes(message) ||
    /无法下载|权限|不支持|下载地址|未提供|直链|下载标识|下载链接/.test(message)) return new Error('copy-reply')
  return new Error(fallback)
}

export class DriveCopy implements CopySource {
  readonly name: string
  readonly bytes: number
  private readonly root: string
  private readonly platform: string
  private readonly parent: string
  private readonly id: string
  private readonly modified?: number
  private readonly space?: string
  private readonly baiduId?: string
  private readonly contentRevision?: string
  private readonly originalMd5: string
  private readonly wifi: boolean
  private readonly selected: boolean
  private readonly owner: string
  private readonly current: () => boolean
  private readonly requested: () => boolean
  private readonly target?: CopyBinding
  private cache?: CopyCache
  private drive?: Personal
  private reader?: OnlineReader
  private reason?: Error
  private abort?: () => void
  private deadline: number = 0
  private bound: boolean = false
  private work?: Promise<fs.File | undefined>
  private cleanupWork?: Promise<void>

  constructor(context: common.UIAbilityContext, platform: string, parent: string, file: DriveFile,
    wifi: boolean, valid: () => boolean, target?: CopyBinding) {
    this.target = target
    this.root = context.cacheDir
    this.platform = platform
    this.parent = parent
    this.id = file.id
    this.name = file.name
    this.bytes = file.bytes
    this.modified = file.modified
    this.space = file.spaceId
    this.baiduId = platform === 'baidu' ? file.grant : undefined
    this.contentRevision = platform === 'wopan' ? file.contentRevision : undefined
    this.originalMd5 = ['uc', 'aliyun', 'xunlei', 'pan123', 'guangya', 'tianyi'].includes(platform) ?
      contentMd5(file.md5 ?? '') : ''
    this.wifi = wifi
    this.selected = personalDownload(platform) && copyable(file) && !!parent && parent.length <= 8192 &&
      !parent.startsWith('@') && !/[\x00-\x1f\x7f]/.test(parent)
    this.owner = AccountStore.ownerId(platform)
    this.current = AccountStore.watching(platform)
    this.requested = valid
  }

  static async cleanup(context: common.UIAbilityContext): Promise<void> {
    await CopyCache.cleanup(context.cacheDir)
  }

  valid(): boolean {
    try {
      return !!this.owner && this.current() && this.requested() && (!this.target || this.target.valid()) &&
        this.owner === AccountStore.ownerId(this.platform)
    } catch { return false }
  }

  private stop(reason: Error): void {
    if (this.reason) return
    this.reason = reason
    this.abort?.()
    this.closeSource()
  }

  private closeSource(): void {
    try { this.reader?.close() } catch {}
    try { this.drive?.close() } catch {}
    this.reader = undefined
    this.drive = undefined
  }

  cancel(): void {
    if (this.cache) this.stop(new Error('stopped'))
  }

  checkNetwork(): void {
    if (this.bound && !WifiAccess.valid()) throw new Error('copy-wifi')
  }

  private guard(check: () => void): void {
    if (this.reason) throw this.reason
    try { check() } catch (error) {
      this.stop(error as Error)
      throw error as Error
    }
    if (!this.valid()) throw new Error('account')
    this.checkNetwork()
    if (this.abort && Date.now() > this.deadline) throw new Error('copy-network')
  }

  // Abort even if an adapter never resolves after cancellation. File writes,
  // on the other hand, must settle before the descriptor can be closed.
  private async network<T>(task: Promise<T>): Promise<T> {
    this.deadline = Date.now() + 90000
    try {
      return await new Promise<T>((resolve, reject) => {
        this.abort = () => reject(this.reason)
        task.then(resolve, reject)
      })
    } finally { this.abort = undefined }
  }

  private async verify(drive: Personal, check: () => void): Promise<DriveFile> {
    this.guard(check)
    const rows = await this.network(drive.list(this.parent))
    this.guard(check)
    // Two local rows can belong to one human. Require a fresh provider
    // identity on both sides for same-provider copies.
    if (this.target && this.target.platform === this.platform) {
      const subject = await this.network(drive.identify())
      this.guard(check)
      if (!AccountStore.verifyCopy(this.target, subject, true)) throw new Error('account')
    }
    const matches = rows.filter((row: DriveFile) => !row.folder && row.id === this.id)
    const file = matches[0]
    if (matches.length !== 1 || !copyable(file) || file.name !== this.name || file.bytes !== this.bytes ||
      file.modified !== this.modified || file.spaceId !== this.space ||
      (!!this.originalMd5 && contentMd5(file.md5 ?? '') !== this.originalMd5) ||
      (this.platform === 'wopan' && (!this.contentRevision || this.contentRevision !== file.contentRevision)) ||
      (this.platform === 'baidu' && (!this.baiduId || file.grant !== this.baiduId))) throw new Error('copy-changed')
    return file
  }

  private async read(cache: CopyCache, check: () => void, progress: (done: number) => void,
    reuse?: ReuseFile): Promise<fs.File | undefined> {
    let writer: fs.File | undefined
    let fallback = 'copy-network'
    const timer = setInterval(() => {
      try { this.guard(check) } catch (err) { this.stop(err as Error) }
    }, 500)
    try {
      this.guard(check)
      if (!this.selected) throw new Error('copy-reply')
      if (this.wifi) {
        fallback = 'copy-wifi'
        this.bound = await WifiAccess.acquire()
        if (!this.bound) throw new Error('copy-wifi')
        this.guard(check)
      }
      const probe = !!reuse && (!!this.originalMd5 || this.platform === 'baidu')
      if (!probe) {
        fallback = 'copy-space'
        writer = await cache.create(this.bytes)
        this.guard(check)
      }
      fallback = 'copy-network'
      const opening = DriveLogin.open(this.platform).then((drive: Personal | undefined) => {
        if (this.cache !== cache || this.reason) {
          drive?.close()
          throw new Error('stopped')
        }
        return drive
      })
      const drive = await this.network(opening)
      if (!drive) throw new Error('account')
      this.drive = drive
      this.guard(check)
      await this.network(drive.connect())
      let current = await this.verify(drive, check)
      let expected = this.originalMd5
      if (probe && reuse) {
        // Metadata is only used from this fresh, account-bound selection.
        // A hit requires neither a device cache reservation nor a direct URL.
        if (this.platform === 'baidu') expected = contentMd5(await this.network(drive.transferMd5(current)))
        this.guard(check)
        if (expected) {
          const copied = await reuse(expected)
          this.guard(check)
          if (copied) return undefined
          current = await this.verify(drive, check)
        }
      }
      if (!writer) {
        fallback = 'copy-space'
        writer = await cache.create(this.bytes)
        this.guard(check)
        fallback = 'copy-network'
      }
      const ticket = await this.network(drive.direct(current))
      this.guard(check)
      if (ticket.bytes !== undefined && ticket.bytes !== this.bytes) throw new Error('copy-changed')
      const url = ticket.url
      const headers = ticket.headers
      checkCopyTarget(this.platform, url, headers)
      const reader = new OnlineReader(url, headers, true)
      this.reader = reader
      // A stable length and ETag can still describe another object. Use
      // the provider's original checksum before handing any bytes to upload.
      const checksum = expected ? hash.createHash('md5') : undefined
      let version = ''
      let offset = 0
      progress(0)
      while (offset < this.bytes) {
        this.guard(check)
        const length = Math.min(COPY_CHUNK, this.bytes - offset)
        fallback = 'copy-network'
        const block = await this.network(reader.read(length, this.bytes, offset, version))
        this.guard(check)
        if (block.total !== this.bytes || block.data.byteLength !== length) throw new Error('copy-changed')
        if (offset === 0) {
          version = block.version
          if (length < this.bytes && !version) throw new Error('copy-reply')
        } else if (block.version !== version) throw new Error('copy-changed')
        checkCopyContent(this.name, block.type, block.data, offset === 0)
        checksum?.update(block.data)
        fallback = 'copy-space'
        if (await fs.write(writer.fd, block.data, { offset }) !== length) throw new Error('copy-space')
        cache.consumed(length)
        this.guard(check)
        offset += length
        progress(offset)
      }
      this.guard(check)
      reader.close()
      this.reader = undefined
      if (checksum && checksum.digest().toLowerCase() !== expected) throw new Error('copy-changed')
      await fs.fsync(writer.fd)
      await fs.close(writer)
      writer = undefined
      // A signed link may keep serving an old object after a delete or rename.
      // Recheck the selected parent and row before exposing any local bytes.
      fallback = 'copy-network'
      const after = await this.verify(drive, check)
      if (this.platform === 'wopan' && (!current.grant || after.grant !== current.grant)) {
        throw new Error('copy-changed')
      }
      fallback = 'copy-space'
      return await cache.readOnly(this.bytes)
    } catch (error) {
      this.guard(check)
      throw copyFailure(error as Error, fallback)
    } finally {
      clearInterval(timer)
      this.closeSource()
      if (writer) await fs.close(writer).catch(() => {})
      cache.release()
    }
  }

  async prepare(check: () => void, progress: (done: number) => void,
    reuse?: ReuseFile): Promise<fs.File | undefined> {
    if (this.cache || this.cleanupWork) throw new Error('stopped')
    const cache = new CopyCache(this.root)
    this.cache = cache
    this.reason = undefined
    this.work = this.read(cache, check, progress, reuse)
    try {
      const file = await this.work
      try {
        this.guard(check)
        return file
      } catch (error) {
        if (file) await fs.close(file).catch(() => {})
        throw error as Error
      }
    } catch (error) {
      await this.dispose()
      throw error as Error
    } finally { this.work = undefined }
  }

  private async discard(cache: CopyCache): Promise<void> {
    this.cancel()
    if (this.work) {
      try { await this.work } catch {}
    }
    try { await cache.dispose() }
    finally {
      // The destination uploads the verified bytes after prepare() returns.
      // Keep the Wi-Fi lease during both phases, including cancellation.
      if (this.bound) {
        this.bound = false
        await WifiAccess.release().catch(() => {})
      }
      this.cache = undefined
    }
  }

  async dispose(): Promise<void> {
    if (this.cleanupWork) return this.cleanupWork
    if (!this.cache) return
    this.cleanupWork = this.discard(this.cache)
    try { await this.cleanupWork } finally { this.cleanupWork = undefined }
  }
}
