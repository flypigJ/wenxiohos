// AGPL-3.0-only. Read-only, foreground equivalent of cross_transfer_relay.dart.
// A retry verifies membership and obtains a new original ticket. A complete
// relay can be retained briefly, never a link, credential or partial file.
import { common } from '@kit.AbilityKit'
import { fileIo as fs, hash } from '@kit.CoreFileKit'
import { CopyOrigin, CopySource, ReuseFile } from './CopySource'
import { CopyCache } from './CopyCache'
import { checkCopyContent, checkCopyTarget, copyable, copyRateLimited, copySelection, familyCopyPath, familySnapshot, recheckFamilyPath } from './CopyPolicy'
import { DriveFile, DriveSource, contentMd5, gcidPartBytes, hasPikpakRevision, pikpakBlockSize, pikpakRevision } from '../Files'
import { ShareOrigin, ShareReader } from './ShareOrigin'
import { DriveLogin } from '../DriveLogin'
import { AccountStore, CopyBinding } from '../AccountStore'
import { Personal } from '../Personal'
import { personalDownload } from '../Capabilities'
import { UploadFile } from '../uploads/UploadFile'
import { OnlineReader } from '../../media/OnlineReader'
import { driveLength } from '../../transfers/DriveLength'
import { WifiAccess } from '../../transfers/WifiAccess'

const COPY_CHUNK = 4 * 1024 * 1024
const RETRY_PROBE = 4096

interface CopySeal {
  prefix: string
  digest: string
}

function prefixDigest(data: ArrayBuffer): string {
  const hashValue = hash.createHash('sha256')
  hashValue.update(data.slice(0, RETRY_PROBE))
  return hashValue.digest()
}

function copyFailure(error: Error, fallback: string): Error {
  const message = error.message ?? ''
  if (copyRateLimited(message)) return new Error('rate-limit')
  if (['copy-space', 'copy-changed', 'copy-reply', 'copy-save-first', 'copy-network', 'copy-wifi', 'copy-login',
    'copy-denied', 'account', 'stopped'].includes(message)) {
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
  private length: number
  private readonly listedBytes: number
  private readonly exact?: boolean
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
  private readonly share?: ShareOrigin
  private readonly family?: DriveFile[]
  private familyVersion: string = ''
  private sharedReader?: ShareReader
  private cache?: CopyCache
  private retained?: CopyCache
  private seal?: CopySeal
  private drive?: Personal
  private reader?: OnlineReader
  private reason?: Error
  private abort?: () => void
  private deadline: number = 0
  private bound: boolean = false
  private work?: Promise<fs.File | undefined>
  private cleanupWork?: Promise<void>

  constructor(context: common.UIAbilityContext, platform: string, parent: string, file: DriveFile,
    wifi: boolean, valid: () => boolean, target?: CopyBinding, share?: ShareOrigin, familyPath?: DriveFile[]) {
    if (familyPath) {
      if (file.folder || share || !target || !target.ownerId || target.platform === platform ||
        !familyCopyPath(platform, familyPath) || familyPath[familyPath.length - 1].id !== parent ||
        !copySelection(file, platform, familyPath)) throw new Error('copy-denied')
      this.family = familySnapshot(familyPath)
    }
    this.target = target
    this.share = share
    this.root = context.cacheDir
    this.platform = platform
    this.parent = parent
    this.id = file.id
    this.name = file.name
    this.listedBytes = file.bytes
    this.exact = file.exactBytes
    this.length = this.family || copyable(file) ? file.bytes : 0
    this.modified = file.modified
    this.space = file.spaceId
    this.baiduId = platform === 'baidu' ? file.grant : undefined
    this.contentRevision = platform === 'wopan' || platform === 'pikpak' ? file.contentRevision : undefined
    const checksum = share && platform === 'uc' ? file.contentRevision ?? file.md5 : file.md5
    this.originalMd5 = !this.family && ((share && platform !== 'pikpak') || ['uc', 'aliyun', 'xunlei', 'pan123', 'guangya', 'tianyi'].includes(platform)) ?
      contentMd5(checksum ?? '') : ''
    this.wifi = wifi
    this.selected = share ? share.selected === file && share.link.platform === platform && copyable(file, platform) :
      personalDownload(platform) && (!!this.family || (copyable(file, platform) && !!parent && parent.length <= 8192 &&
      !parent.startsWith('@') && !/[\x00-\x1f\x7f]/.test(parent)))
    this.owner = AccountStore.ownerId(platform)
    this.current = AccountStore.watching(platform)
    this.requested = valid
  }

  static async cleanup(context: common.UIAbilityContext): Promise<void> {
    await CopyCache.cleanup(context.cacheDir)
  }

  get bytes(): number { return this.length }
  get pendingLength(): boolean { return this.selected && this.length === 0 }
  get manualResume(): boolean { return !!this.family }
  get cached(): boolean { return !!this.retained }

  matchesCache(stat: fs.Stat): boolean { return this.cache?.matches(stat) === true }

  private cacheable(binding?: CopyBinding): boolean {
    return !!binding && binding === this.target && this.selected && !this.share && !this.family &&
      !!this.originalMd5 && this.exact !== false && this.listedBytes === this.bytes &&
      CopyCache.fitsRetry(this.bytes) && this.valid() && AccountStore.canRelogin(this.platform, this.owner) &&
      AccountStore.canRelogin(binding.platform, binding.ownerId)
  }

  private drop(cache: CopyCache): void {
    if (this.retained !== cache) return
    this.retained = undefined
    this.seal = undefined
    cache.dispose().catch(() => {})
  }

  origin(): CopyOrigin | undefined {
    if (this.share || this.family || !this.selected || !this.target || !this.owner) return undefined
    return { platform: this.platform, ownerId: this.owner, parent: this.parent, wifi: this.wifi,
      item: { id: this.id, name: this.name, folder: false, bytes: this.listedBytes, download: '',
        exactBytes: this.exact, modified: this.modified, spaceId: this.space, grant: this.baiduId,
        md5: this.originalMd5, contentRevision: this.contentRevision } }
  }

  valid(): boolean {
    try {
      if (this.family && (this.target?.platform === this.platform ||
        this.platform !== 'c139' && !AccountStore.canRelogin(this.platform, this.owner))) return false
      return (this.share ? this.share.valid() : !!this.owner) && this.current() && this.requested() && (!this.target || this.target.valid()) &&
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
    try { this.sharedReader?.close() } catch {}
    this.sharedReader = undefined
    try { this.drive?.close() } catch {}
    this.reader = undefined
    this.drive = undefined
  }

  cancel(): void {
    if (this.retained) this.drop(this.retained)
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

  private async verifyFamily(drive: Personal, path: DriveFile[], check: () => void): Promise<void> {
    // Mobile exposes no independent profile ID. Its original listing guard,
    // active owner and account generation must survive the whole operation.
    if (this.platform !== 'c139') {
      const subject = await this.network(drive.identify())
      this.guard(check)
      if (!subject || subject !== AccountStore.active(this.platform)?.subject) throw new Error('account')
    }
    await recheckFamilyPath(this.platform, path, async (parent: string): Promise<DriveFile[]> => {
      this.guard(check)
      const rows = await this.network(drive.list(parent))
      this.guard(check)
      return rows
    })
  }

  private async verify(drive: Personal, check: () => void): Promise<DriveFile> {
    this.guard(check)
    if (this.family) await this.verifyFamily(drive, this.family, check)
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
    const matches = rows.filter((row: DriveFile) => (!!this.family || !row.folder) && row.id === this.id)
    const file = matches[0]
    if (matches.length !== 1 || file.folder || !copySelection(file, this.platform, this.family) || file.name !== this.name ||
      file.bytes !== this.listedBytes || file.exactBytes !== this.exact ||
      file.modified !== this.modified || file.spaceId !== this.space ||
      (!!this.originalMd5 && contentMd5(file.md5 ?? '') !== this.originalMd5) ||
      (this.platform === 'wopan' && (!this.contentRevision || this.contentRevision !== file.contentRevision)) ||
      (this.platform === 'pikpak' && this.contentRevision !== file.contentRevision) ||
      (this.platform === 'baidu' && (!this.baiduId || file.grant !== this.baiduId))) throw new Error('copy-changed')
    return file
  }

  // A previously issued URL may remain readable after household access was
  // revoked. Re-authorize the live row and compare a bounded read from its
  // new URL without forwarding the old validator to another CDN.
  private async verifyFamilyTicket(drive: Personal, item: DriveFile, first: number, check: () => void): Promise<void> {
    this.guard(check)
    const ticket = await this.network(drive.direct(item))
    this.guard(check)
    checkCopyTarget(this.platform, ticket.url, ticket.headers)
    if (ticket.bytes !== undefined && ticket.bytes !== this.bytes) throw new Error('copy-changed')
    const reader = new OnlineReader(ticket.url, ticket.headers, true, (): boolean => { this.guard(check); return true })
    this.reader = reader
    const sample = await this.network(reader.read(1, this.bytes, 0, '', true))
    this.guard(check)
    reader.close()
    this.reader = undefined
    if (sample.version !== this.familyVersion || sample.total !== this.bytes || sample.data.byteLength !== 1 ||
      new Uint8Array(sample.data)[0] !== first) throw new Error('copy-changed')
    checkCopyContent(this.name, sample.type, sample.data, false)
  }

  private async reopen(cache: CopyCache, seal: CopySeal, drive: Personal, reader: OnlineReader,
    check: () => void): Promise<fs.File> {
    // A new listing alone is not permission to keep using a previously
    // downloaded object. Prove the live ticket still serves this original.
    const size = Math.min(RETRY_PROBE, this.bytes)
    const sample = await this.network(reader.read(size, this.bytes, 0, '', true))
    this.guard(check)
    reader.close()
    this.reader = undefined
    if (sample.total !== this.bytes || sample.data.byteLength !== size ||
      prefixDigest(sample.data) !== seal.prefix) throw new Error('copy-changed')
    checkCopyContent(this.name, sample.type, sample.data, true)
    // A missing, replaced or edited held file is no longer the verified
    // original. Do not report it as a storage shortage or retry a write.
    let file: fs.File
    try { file = await cache.readOnly(this.bytes) } catch { throw new Error('copy-changed') }
    try {
      const stat = await fs.stat(file.fd)
      const local = new UploadFile(file, stat, () => this.guard(check), () => {}, this.name)
      if (await local.sha256() !== seal.digest) throw new Error('copy-changed')
      await this.verify(drive, check)
      await local.unchanged()
      return file
    } catch (err) {
      await fs.close(file).catch(() => {})
      throw err as Error
    }
  }

  private async read(cache: CopyCache, check: () => void, progress: (done: number) => void,
    reuse?: ReuseFile, acceptLength?: (bytes: number) => void, inspectOnly: boolean = false,
    retry?: CopyBinding, seal?: CopySeal): Promise<fs.File | undefined> {
    let writer: fs.File | undefined
    let fallback = 'copy-network'
    const timer = setInterval(() => {
      try { this.guard(check) } catch (err) { this.stop(err as Error) }
    }, 500)
    try {
      this.guard(check)
      if (!this.selected || this.pendingLength && !inspectOnly && !acceptLength) throw new Error('copy-reply')
      if (this.wifi) {
        fallback = 'copy-wifi'
        this.bound = await WifiAccess.acquire()
        if (!this.bound) throw new Error('copy-wifi')
        this.guard(check)
      }
      // Public metadata alone cannot authorize a remote write.
      const probe = !seal && !this.pendingLength && !this.share && !this.family && !!reuse && (!!this.originalMd5 || this.platform === 'baidu')
      if (!seal && !probe && !this.pendingLength) {
        fallback = 'copy-space'
        writer = await cache.create(this.bytes)
        this.guard(check)
      }
      fallback = 'copy-network'
      let current: DriveFile | undefined
      let ticket: DriveSource
      let expected = this.originalMd5
      if (this.share) {
        this.sharedReader = this.share.open(() => this.guard(check))
        ticket = await this.network(this.sharedReader.ticket())
      } else {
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
        if (this.platform === 'ctfile' && (this.target || this.space !== undefined)) {
          if (!this.space || !/^[1-9]\d{0,31}$/.test(this.space)) throw new Error('copy-changed')
          await this.network(drive.connect(false, this.space))
          if (drive.readWorkspace() !== this.space) throw new Error('copy-changed')
        } else await this.network(drive.connect())
        current = await this.verify(drive, check)
        if (seal && this.target?.platform !== this.platform) {
          const subject = await this.network(drive.identify())
          this.guard(check)
          if (!subject || subject !== AccountStore.active(this.platform)?.subject) throw new Error('account')
        }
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
        if (!seal && !writer && !this.pendingLength) {
          fallback = 'copy-space'
          writer = await cache.create(this.bytes)
          this.guard(check)
          fallback = 'copy-network'
        }
        ticket = await this.network(drive.direct(current))
      }
      this.guard(check)
      const url = ticket.url
      const headers = ticket.headers
      checkCopyTarget(this.platform, url, headers)
      if (this.pendingLength) {
        // A cancelled job can finish before RCP acknowledges its abort. Let
        // the probe retain its own Wi-Fi reference until the socket closes.
        const size = await this.network(driveLength(url, headers, this.wifi, (): boolean => {
          if (this.cache !== cache) return false
          try { this.guard(check); return true } catch { return false }
        }, true))
        this.guard(check)
        if (size === undefined || !Number.isSafeInteger(size) || size <= 0) throw new Error('copy-reply')
        if (ticket.bytes !== undefined && ticket.bytes !== size) throw new Error('copy-changed')
        // Publish the confirmed length and the queue's limit check together.
        // A rejected size must leave the task unresolved on every retry.
        acceptLength?.(size)
        this.length = size
        if (inspectOnly) return undefined
        fallback = 'copy-space'
        writer = await cache.create(size)
        this.guard(check)
        fallback = 'copy-network'
      }
      if (ticket.bytes !== undefined && ticket.bytes !== this.bytes) throw new Error('copy-changed')
      const reader = new OnlineReader(url, headers, true, (): boolean => { this.guard(check); return true })
      this.reader = reader
      if (seal) {
        if (!this.drive || !this.cacheable(retry)) throw new Error('account')
        return await this.reopen(cache, seal, this.drive, reader, check)
      }
      if (!writer) throw new Error('copy-space')
      // A stable length and ETag can still describe another object. Use
      // the provider's original checksum before handing any bytes to upload.
      const checksum = expected ? hash.createHash('md5') : undefined
      const strong = this.cacheable(retry) ? hash.createHash('sha256') : undefined
      let prefix = ''
      const gcid = this.platform === 'pikpak' && hasPikpakRevision(this.contentRevision) ? hash.createHash('sha1') : undefined
      const partSize = gcid ? pikpakBlockSize(this.bytes) : 0
      let version = ''
      let offset = 0
      let first = -1
      progress(0)
      while (offset < this.bytes) {
        this.guard(check)
        const length = Math.min(COPY_CHUNK, this.bytes - offset)
        fallback = 'copy-network'
        const block = await this.network(reader.read(length, this.bytes, offset, version, true))
        this.guard(check)
        if (block.total !== this.bytes || block.data.byteLength !== length) throw new Error('copy-changed')
        if (offset === 0) {
          version = block.version
          if (strong) prefix = prefixDigest(block.data)
          if (this.family) {
            if (!/^"[!#-~]{1,254}"$/.test(version)) throw new Error('copy-reply')
            if (this.familyVersion && this.familyVersion !== version) throw new Error('copy-changed')
            this.familyVersion = version
            first = new Uint8Array(block.data)[0]
          }
          if (length < this.bytes && !version) throw new Error('copy-reply')
        } else if (block.version !== version) throw new Error('copy-changed')
        checkCopyContent(this.name, block.type, block.data, offset === 0)
        checksum?.update(block.data)
        strong?.update(block.data)
        if (gcid) {
          // Each complete 4 MiB read ends at a GCID piece boundary. Feed
          // raw SHA-1 bytes immediately, retaining at most one extra piece.
          for (let start = 0; start < length; start += partSize) {
            const part = hash.createHash('sha1')
            part.update(length <= partSize ? block.data : block.data.slice(start, Math.min(start + partSize, length)))
            gcid.update(gcidPartBytes(part.digest()))
          }
        }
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
      if (gcid && pikpakRevision(gcid.digest()) !== this.contentRevision) throw new Error('copy-changed')
      await fs.fsync(writer.fd)
      await fs.close(writer)
      writer = undefined
      // A signed link may keep serving an old object after a delete or rename.
      // Recheck the selected parent and row before exposing any local bytes.
      fallback = 'copy-network'
      if (this.sharedReader) await this.network(this.sharedReader.verify())
      else if (this.drive && current) {
        const after = await this.verify(this.drive, check)
        if (this.platform === 'wopan' && (!current.grant || after.grant !== current.grant)) {
          throw new Error('copy-changed')
        }
        if (this.family) await this.verifyFamilyTicket(this.drive, after, first, check)
      } else throw new Error('stopped')
      this.guard(check)
      fallback = 'copy-space'
      if (checksum && strong && prefix) this.seal = { prefix, digest: strong.digest().toLowerCase() }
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

  async measure(check: () => void): Promise<void> {
    if (!this.pendingLength) return
    try { await this.run(check, () => {}, undefined, undefined, true) }
    finally { await this.dispose() }
  }

  async prepare(check: () => void, progress: (done: number) => void,
    reuse?: ReuseFile, acceptLength?: (bytes: number) => void, retry?: CopyBinding): Promise<fs.File | undefined> {
    return this.run(check, progress, reuse, acceptLength, false, retry)
  }

  private async run(check: () => void, progress: (done: number) => void,
    reuse?: ReuseFile, acceptLength?: (bytes: number) => void, inspectOnly: boolean = false,
    retry?: CopyBinding): Promise<fs.File | undefined> {
    if (this.cache || this.cleanupWork) throw new Error('stopped')
    const saved = this.retained
    if (saved && (!this.cacheable(retry) || !this.seal)) {
      this.drop(saved)
      throw new Error('account')
    }
    if (saved && !saved.take()) this.drop(saved)
    const cache = this.retained ?? new CopyCache(this.root)
    // A held file is consumed once. It cannot extend its TTL after a failed
    // recheck, or trigger another destination-side rapid transfer attempt.
    const proof = this.retained ? this.seal : undefined
    this.retained = undefined
    this.seal = undefined
    this.cache = cache
    this.reason = undefined
    this.work = this.read(cache, check, progress, saved ? undefined : reuse, acceptLength, inspectOnly, retry, proof)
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

  private async discard(cache: CopyCache, retry?: CopyBinding): Promise<void> {
    if (this.work) {
      this.cancel()
      try { await this.work } catch {}
    }
    try {
      // The destination uploads the verified bytes after prepare() returns.
      // Keep the Wi-Fi lease during both phases, including cancellation.
      if (this.bound) {
        this.bound = false
        await WifiAccess.release().catch(() => {})
      }
      if (!this.reason && this.seal && this.cacheable(retry) && cache.hold(this.bytes, () => this.drop(cache))) {
        this.retained = cache
      } else {
        this.seal = undefined
        await cache.dispose()
      }
    } finally { this.cache = undefined }
  }

  async dispose(retry?: CopyBinding): Promise<void> {
    if (this.cleanupWork) return this.cleanupWork
    if (!this.cache) {
      if (this.retained) this.drop(this.retained)
      return
    }
    this.cleanupWork = this.discard(this.cache, retry)
    try { await this.cleanupWork } finally { this.cleanupWork = undefined }
  }
}
