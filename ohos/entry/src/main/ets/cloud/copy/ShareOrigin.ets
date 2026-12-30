// AGPL-3.0-only. A share is a read-only source. Only the freshly resolved
// original may enter the relay. Never send a public URL to the destination.
import { Link } from '../../core/Links'
import { MediaRefresh } from '../../media/MediaFormat'
import { Options } from '../../transfers/TransferModel'
import { AccountStore, CopyBinding } from '../AccountStore'
import { baiduMedia } from '../ContentLinks'
import { DriveFile, DriveSource, contentMd5, copyEntryKey, hasPikpakRevision } from '../Files'
import { shareDownload } from '../Capabilities'
import { ShareDownload, shareRoute } from '../ShareDownload'
import { ShareSession } from '../ShareSession'
import { TemporaryLease } from '../TemporaryCopies'
import { copyRateLimited, copySelection } from './CopyPolicy'

export function shareEntry(file: DriveFile, platform: string = ''): boolean {
  return !!file && typeof file.folder === 'boolean' && !!file.id && file.id !== '0' &&
    file.id !== '.' && file.id !== '..' && !file.id.includes('\\') && !file.restoreBlocked &&
    Number.isSafeInteger(file.bytes) && file.bytes >= 0 && copySelection(file, platform)
}

function shareError(error: Error): Error {
  const message = error.message || ''
  if (copyRateLimited(message)) return new Error('rate-limit')
  if (['copy-login', 'copy-denied', 'copy-changed', 'copy-reply', 'copy-save-first', 'copy-network', 'copy-wifi', 'account',
    'stopped', 'tree'].includes(message)) return new Error(message)
  if (/登录|登陆|账号|身份验证|授权已过期/.test(message)) return new Error('copy-login')
  if (/不允许|禁止|权限|拒绝|需开启临时转存/.test(message)) return new Error('copy-denied')
  if (/变化|不存在|不匹配|不一致|已失效|已删除|已移除|取消分享|撤回/.test(message)) return new Error('copy-changed')
  if (/不支持|未提供|直链|地址无效|文件地址|不完整|提取码|临时(?:转存)?文件未确认/.test(message)) return new Error('copy-reply')
  return new Error('copy-network')
}

// Only identity fields survive a retry. Baidu uses paths for directories,
// so the path must be paired with the original folder's stable fs_id.
export function shareIdentity(file: DriveFile, platform: string): DriveFile {
  return { name: file.name, id: file.id, folder: file.folder, bytes: file.bytes, download: '',
    exactBytes: file.exactBytes, modified: file.modified, spaceId: file.spaceId,
    contentRevision: file.contentRevision, md5: contentMd5(file.md5 ?? ''),
    grant: platform === 'baidu' && file.folder ? file.grant : undefined }
}

export class ShareOrigin {
  readonly link: Link
  readonly path: DriveFile[]
  readonly selected: DriveFile
  readonly options: Options
  readonly owner: string
  private readonly requested: () => boolean
  private restoring: boolean = false
  private readonly binding: CopyBinding

  constructor(link: Link, path: DriveFile[], selected: DriveFile, options: Options,
    current: () => boolean, binding: CopyBinding) {
    this.link = link
    this.options = options
    this.requested = current
    this.binding = binding
    this.owner = AccountStore.ownerId(link.platform)
    this.validate(selected)
    if (path.length > 64) throw new Error('tree')
    const seen = new Set<string>([copyEntryKey(link.platform, selected)])
    this.path = []
    for (const folder of path) {
      this.validate(folder)
      const key = copyEntryKey(link.platform, folder)
      if (!folder.folder || seen.has(key)) throw new Error('copy-changed')
      this.path.push(shareIdentity(folder, link.platform))
      seen.add(key)
    }
    this.selected = shareIdentity(selected, link.platform)
  }

  valid(): boolean {
    return this.requested() && this.binding.valid() && this.binding.platform !== this.link.platform &&
      AccountStore.ownerId(this.link.platform) === this.owner
  }

  validate(row: DriveFile): void {
    if (!row || row.downloadBlocked || row.restoreBlocked || row.readOnly) throw new Error('copy-denied')
    if (!shareEntry(row, this.link.platform) || row.md5 && !contentMd5(row.md5)) throw new Error('copy-reply')
    if (this.link.platform === 'baidu') {
      if (!/^[1-9]\d{0,31}$/.test(row.folder ? row.grant ?? '' : row.id)) throw new Error('copy-reply')
    } else if (this.link.platform === 'pikpak' && row.folder) {
      const ids = row.id.split('/')
      if (ids.some((id: string) => !/^[a-zA-Z0-9_-]{1,128}$/.test(id)) ||
        new Set<string>(ids).size !== ids.length) throw new Error('copy-reply')
    } else if (this.link.platform === 'lanzou' && row.folder) {
      if (!/^\/[\w-]{2,128}$/.test(row.id)) throw new Error('copy-reply')
    } else if (row.id.includes('/')) throw new Error('copy-reply')
  }

  compare(expected: DriveFile, actual: DriveFile): void {
    this.validate(actual)
    if (actual.id !== expected.id || actual.name !== expected.name || actual.folder !== expected.folder ||
      actual.bytes !== expected.bytes || actual.exactBytes !== expected.exactBytes ||
      actual.spaceId !== expected.spaceId || actual.modified !== expected.modified ||
      actual.contentRevision !== expected.contentRevision || contentMd5(actual.md5 ?? '') !== expected.md5 ||
      expected.grant && expected.grant !== actual.grant) throw new Error('copy-changed')
  }

  // Inspect fresh rows before creating destination directories. A login
  // requirement or missing direct grant is not an empty destination folder.
  checkRoute(row: DriveFile): void {
    const platform = this.link.platform
    if (platform === 'pikpak') {
      if (row.download) return
      if (!hasPikpakRevision(row.contentRevision)) throw new Error('copy-save-first')
    }
    // A directory may be public even though the service requires login
    // to serve its children. Discover that before creating the target tree.
    if (!this.owner && (['pan115', 'tianyi', 'wopan'].includes(platform) ||
      platform === 'baidu' && !baiduMedia(row.download))) throw new Error('copy-login')
    const direct = shareDownload(platform) || !!row.download
    const route = shareRoute(platform, !!this.owner, this.options, direct, false, true)
    if (route === 'login') throw new Error('copy-login')
    if (route === 'disabled' || route === 'direct' && !direct) throw new Error('copy-denied')
  }

  child(path: DriveFile[], child: DriveFile): ShareOrigin {
    return new ShareOrigin(this.link, this.path.concat(path), child, this.options, () => this.valid(), this.binding)
  }

  guardRestore(submit: boolean): void {
    if (this.restoring) throw new Error('copy-reply')
    if (submit) this.restoring = true
  }

  restored(): void { this.restoring = false }

  open(check: () => void): ShareReader { return new ShareReader(this, check) }
}

// One reader per attempt. A cancelled, late response can only release its
// own temporary object, never the next attempt's lease.
export class ShareReader {
  private readonly origin: ShareOrigin
  private readonly guard: () => void
  private session?: ShareSession
  private download?: ShareDownload
  private lease?: TemporaryLease
  private refresh?: MediaRefresh
  private ticketBytes?: number
  private renewing: boolean = false
  private cancelRefresh?: () => void
  private parents: DriveFile[] = []
  private stopped: boolean = false

  constructor(origin: ShareOrigin, guard: () => void) {
    this.origin = origin
    this.guard = guard
  }

  close(): void {
    if (this.stopped) return
    this.stopped = true
    this.refresh = undefined
    try { this.cancelRefresh?.() } catch {}
    this.cancelRefresh = undefined
    try { this.session?.cancel() } catch {}
    try { this.download?.close() } finally { this.lease?.release() }
    this.session = undefined
    this.download = undefined
    this.lease = undefined
    this.parents = []
  }

  private check(): void {
    if (this.stopped) throw new Error('stopped')
    this.guard()
    if (!this.origin.valid()) throw new Error('account')
    // The legacy browser slot cannot prove which person owns a ticket.
    if (!this.origin.owner && (this.session?.usesAccount() || AccountStore.knownWeb(this.origin.link.platform))) {
      throw new Error('copy-login')
    }
  }

  private current(): boolean {
    try { this.check(); return true } catch { return false }
  }

  private match(rows: DriveFile[], expected: DriveFile): DriveFile {
    const platform = this.origin.link.platform
    const key = copyEntryKey(platform, expected)
    const matches = rows.filter((row: DriveFile) => copyEntryKey(platform, row) === key)
    if (matches.length !== 1) throw new Error('copy-changed')
    this.origin.compare(expected, matches[0])
    return matches[0]
  }

  async list(relative: DriveFile[]): Promise<DriveFile[]> {
    try {
      this.check()
      this.session?.cancel()
      const session = new ShareSession(this.origin.link)
      this.session = session
      const path = this.origin.path.concat(relative)
      if (path.length > 64) throw new Error('tree')
      const parents: DriveFile[] = []
      let rows = this.origin.owner ? await session.listAfterLogin('', parents) : await session.list('', parents)
      this.check()
      for (const expected of path) {
        const folder = this.match(rows, expected)
        if (!folder.folder) throw new Error('copy-changed')
        parents.push(folder)
        rows = await session.list(folder.id, parents)
        this.check()
      }
      this.parents = parents
      return rows
    } catch (error) { throw shareError(error as Error) }
  }

  async ticket(): Promise<DriveSource> {
    try {
      const selected = this.match(await this.list([]), this.origin.selected)
      this.check()
      const session = this.session
      if (!session || selected.folder || this.download) throw new Error('copy-reply')
      this.origin.checkRoute(selected)
      this.origin.guardRestore(false)
      const download = new ShareDownload(this.origin.link, this.origin.options, session, () => this.current(),
        () => this.origin.guardRestore(true))
      this.download = download
      const ready = await download.select([selected], this.parents, !!this.origin.owner, true)
      this.check()
      const fresh = this.match(ready, this.origin.selected)
      const ticket = await download.ticket(fresh, this.parents, false, true)
      if (ticket.lease) this.origin.restored()
      if (this.stopped) {
        ticket.lease?.release()
        throw new Error('stopped')
      }
      this.lease = ticket.lease
      this.check()
      if (ticket.owner && ticket.owner !== this.origin.owner) throw new Error('account')
      if (ticket.source.fast || (ticket.lease && !ticket.owner)) throw new Error('copy-reply')
      // CTFile's share adapter validates the original length while issuing
      // a ticket. Compare that value with the CDN, not the empty list cell.
      if (this.origin.link.platform === 'ctfile' && !this.origin.selected.bytes && fresh.bytes > 0) {
        if (ticket.source.bytes !== undefined && ticket.source.bytes !== fresh.bytes) throw new Error('copy-changed')
        ticket.source.bytes = fresh.bytes
      }
      this.ticketBytes = ticket.source.bytes
      this.refresh = ticket.refresh
      return ticket.source
    } catch (error) { throw shareError(error as Error) }
  }

  // A temporary original can outlive its public share. Recheck the complete
  // share path first, then renew only the original ticket under the same lease.
  async renew(bytes: number): Promise<DriveSource> {
    this.check()
    const refresh = this.refresh
    if (!refresh) throw new Error('copy-denied')
    if (this.renewing) throw new Error('copy-reply')
    const item = this.origin.selected
    if (!Number.isSafeInteger(bytes) || bytes <= 0 || this.ticketBytes !== undefined && this.ticketBytes !== bytes ||
      item.exactBytes !== false && item.bytes > 0 && item.bytes !== bytes) throw new Error('copy-changed')
    this.renewing = true
    let active = true
    const current = (): boolean => active && this.current()
    try {
      const selected = this.match(await this.list([]), item)
      this.check()
      this.origin.checkRoute(selected)
      const next = await refresh(current, (cancel: () => void): void => {
        if (current()) this.cancelRefresh = cancel
        else cancel()
      }, false)
      // A resolver that owns another object is not a renewal of this file.
      if (next?.release) {
        try { next.release() } catch {}
        throw new Error('copy-reply')
      }
      this.check()
      if (!next || next.fast || !next.headers || typeof next.headers !== 'object' || Array.isArray(next.headers) ||
        typeof next.url !== 'string' || !next.url.startsWith('https://')) throw new Error('copy-reply')
      if (next.bytes !== bytes) throw new Error('copy-changed')
      return { url: next.url, headers: next.headers, bytes }
    } catch (error) {
      this.check()
      // The shared download resolver deliberately masks service errors.
      // An inconclusive read does not establish that a login expired.
      if ((error as Error).message === '无法确认原文件或登录状态，请重新打开') throw new Error('copy-reply')
      throw shareError(error as Error)
    } finally {
      active = false
      this.cancelRefresh = undefined
      this.renewing = false
    }
  }

  async verify(): Promise<void> {
    this.match(await this.list([]), this.origin.selected)
    this.check()
  }
}
