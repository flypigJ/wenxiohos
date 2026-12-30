// AGPL-3.0-only. The same tap can obtain a public ticket or use a private
// temporary original. Retrying an expired ticket must never submit a save.
import { Link } from '../core/Links'
import { MediaRefresh } from '../media/MediaFormat'
import { Options } from '../transfers/TransferModel'
import { AccountStore } from './AccountStore'
import { DriveLogin } from './DriveLogin'
import { shareDownload, temporaryDownload } from './Capabilities'
import { contentMd5, DriveFile, DriveSource, hasPikpakRevision } from './Files'
import { downloadRefresh, originalFile } from './Original'
import { Personal } from './Personal'
import { ShareSession } from './ShareSession'
import { TemporaryCopies, TemporaryLease, temporarySubject } from './TemporaryCopies'

export interface ShareTicket {
  source: DriveSource
  owner: string
  refresh?: MediaRefresh
  lease?: TemporaryLease
}

function video(item: DriveFile): boolean {
  return !item.folder && /\.(mp4|mkv|avi|mov|flv|ts|m4v|webm|wmv|3gp)$/i.test(item.name)
}

export function shareRoute(platform: string, signed: boolean, options: Options, direct: boolean,
  baiduMedia: boolean): string {
  if (!temporaryDownload(platform)) return 'direct'
  const guest = platform === 'quark' && options.quarkGuest || platform === 'uc' && options.ucGuest
  if (!options.temporaryShares) return direct && (signed || guest || platform !== 'uc' && platform !== 'quark') ?
    'direct' : direct ? 'login' : 'disabled'
  if (platform === 'guangya' || platform === 'baidu' && (baiduMedia || !signed) ||
    !signed && platform === 'pan123' && direct) return 'direct'
  if (!signed) return guest ? 'direct' : 'login'
  return 'copy'
}

export class ShareDownload {
  private link: Link
  private options: Options
  private session: ShareSession
  private current: () => boolean
  private beforeRestore?: () => void
  private submitted: boolean = false
  private wrote: boolean = false
  private closed: boolean = false
  private copying: boolean = false
  private source?: ShareSession
  private scan?: ShareSession
  private drive?: Personal
  private owner: string = ''
  private subject: string = ''

  constructor(link: Link, options: Options, session: ShareSession, current: () => boolean, beforeRestore?: () => void) {
    this.beforeRestore = beforeRestore
    this.link = link
    this.options = options
    this.session = session
    this.current = current
  }

  close(): void {
    this.closed = true
    this.source?.cancel()
    this.scan?.cancel()
    this.drive?.close()
    this.drive = undefined
    this.source = undefined
  }

  hasSubmitted(): boolean { return this.wrote }

  private valid(): boolean {
    return !this.closed && this.current() && (!this.owner || AccountStore.downloadId(this.link.platform) === this.owner)
  }

  private check(): void {
    if (!this.valid()) throw new Error('账号已变更或下载已停止')
  }

  private signed(): boolean {
    return !!AccountStore.ownerId(this.link.platform) || AccountStore.knownWeb(this.link.platform) ||
      this.session.usesAccount()
  }

  private login(): void {
    this.session.loginRequired = true
    throw new Error('请先登录网盘')
  }

  async select(items: DriveFile[], path: DriveFile[], afterLogin: boolean,
    purposeCopy: boolean = false): Promise<DriveFile[]> {
    this.check()
    const platform = this.link.platform
    const directPikpak = purposeCopy && platform === 'pikpak' && items.length === 1 && !items[0].folder && !!items[0].download
    const route = directPikpak ? 'direct' : shareRoute(platform, this.signed(), this.options,
      shareDownload(platform) || items.every((item: DriveFile) => !!item.download),
      items.every((item: DriveFile) => video(item)))
    if (route === 'disabled') throw new Error('此分享需开启临时转存下载')
    if (route === 'login') this.login()
    this.copying = route === 'copy'
    if (this.copying) {
      if (!items.some((row: DriveFile) => row.folder)) return items.slice()
      // Never reuse a guest token for an authenticated directory walk.
      this.scan = new ShareSession(this.link)
      try { return await this.scan.temporarySelection(items, path, (): boolean => this.valid()) }
      catch (err) {
        if (DriveLogin.expired(err as Error) || (err as Error).message.startsWith('请先登录')) this.session.loginRequired = true
        throw new Error((err as Error).message)
      }
    }
    const parent = path.length ? path[path.length - 1].id : ''
    return this.session.prepareDownload(parent, items, afterLogin, path)
  }

  async list(parent: string): Promise<DriveFile[]> {
    this.check()
    return (this.scan ?? this.session).list(parent)
  }

  private async personal(): Promise<Personal> {
    const platform = this.link.platform
    this.check()
    if (this.drive) return this.drive
    const drive = await DriveLogin.open(platform)
    if (!drive) {
      this.login()
      throw new Error('请先登录网盘')
    }
    if (!this.valid()) { drive.close(); throw new Error('已停止') }
    try {
      this.owner = await AccountStore.downloadOwner(platform)
      this.check()
      this.subject = await temporarySubject(platform, this.owner, drive)
      this.check()
      this.drive = drive
      return drive
    } catch (err) {
      drive.close()
      throw new Error((err as Error).message)
    }
  }

  private async copy(item: DriveFile, path: DriveFile[], playback: boolean, purposeCopy: boolean): Promise<ShareTicket> {
    if (item.downloadBlocked || item.restoreBlocked || path.some((row: DriveFile) =>
      row.downloadBlocked || row.restoreBlocked)) throw new Error('此分享不允许转存下载')
    const platform = this.link.platform
    // These two save APIs can acknowledge success without returning the
    // new file ID. Require a verifiable content identity before any write.
    if (purposeCopy && (platform === 'pikpak' && !hasPikpakRevision(item.contentRevision) ||
      platform === 'guangya' && !contentMd5(item.md5 ?? ''))) throw new Error('copy-save-first')
    const drive = await this.personal()
    this.check()
    const fresh = new ShareSession(this.link)
    this.source = fresh
    let lease: TemporaryLease | undefined
    try {
      const valid = (): boolean => this.valid()
      const request = await fresh.prepareRestore([item], path, valid, true)
      this.check()
      if (purposeCopy && (platform === 'pikpak' && request.items[0].contentRevision !== item.contentRevision ||
        platform === 'guangya' && request.items[0].md5 !== item.md5)) throw new Error('copy-changed')
      if (platform === 'baidu' && request.owner === this.subject) {
        const original = await fresh.direct(request.items[0])
        this.check()
        return { source: original, owner: this.owner, refresh: downloadRefresh(this.link, item, path, false, true, this.owner) }
      }
      lease = await TemporaryCopies.create(request, this.owner, this.subject, drive, valid, () => {
        this.check()
        this.beforeRestore?.()
        this.submitted = true
        this.wrote = true
      })
      this.check()
      const actual = lease.item.file
      // For a transfer out of this account the relay must prove the
      // destination file ID or verify the original digest before upload.
      if (purposeCopy && platform === 'pikpak') {
        if (!hasPikpakRevision(actual.contentRevision)) throw new Error('copy-save-first')
        if (actual.contentRevision !== item.contentRevision) throw new Error('copy-changed')
      } else if (purposeCopy && !lease.confirmed && !contentMd5(item.md5 ?? '')) {
        throw new Error('copy-save-first')
      }
      const source = platform === 'quark' ? await drive.download(actual, this.options.quarkFast && !playback && !purposeCopy, valid) :
        await drive.direct(actual, playback)
      this.check()
      if (item.bytes > 0 && item.exactBytes !== false && source.bytes !== undefined && source.bytes !== item.bytes) {
        throw new Error('转存文件大小不一致')
      }
      const refresh = downloadRefresh(this.link, actual, lease.item.path, true, false, this.owner, '', playback, source.fast === true)
      return { source, owner: this.owner, refresh, lease }
    } catch (err) {
      lease?.release()
      if (fresh.loginRequired) this.session.loginRequired = true
      throw new Error((err as Error).message)
    } finally {
      fresh.cancel()
      this.source = undefined
    }
  }

  private async guest(item: DriveFile, path: DriveFile[]): Promise<ShareTicket> {
    const guest = new ShareSession(this.link)
    this.source = guest
    try {
      const fresh = await guest.guestOriginal(item, path, (): boolean => this.valid())
      this.check()
      const source = await guest.direct(fresh)
      this.check()
      if (guest.usesAccount()) throw new Error('登录状态已变更')
      return { source, owner: '' }
    } finally {
      guest.cancel()
      this.source = undefined
    }
  }

  async ticket(item: DriveFile, path: DriveFile[], playback: boolean = false,
    purposeCopy: boolean = false): Promise<ShareTicket> {
    this.check()
    const platform = this.link.platform
    if (item.folder || item.downloadBlocked) throw new Error('此项目不允许下载')
    if (this.copying && platform === 'baidu' && video(item)) {
      const fresh = new ShareSession(this.link)
      this.source = fresh
      try {
        const current = (await fresh.prepareDownload(path.length ? path[path.length - 1].id : '', [item], true, path))[0]
        this.check()
        const source = await fresh.direct(current)
        this.check()
        const owner = await AccountStore.downloadOwner(platform)
        this.check()
        return { source, owner, refresh: downloadRefresh(this.link, item, path, false, true, owner, '', playback) }
      } catch (err) {
        if (fresh.loginRequired || DriveLogin.expired(err as Error)) this.session.loginRequired = true
        throw new Error((err as Error).message)
      } finally {
        fresh.cancel()
        this.source = undefined
      }
    }
    if (!this.copying) {
      try {
        const source = await originalFile(platform, item, this.session)
        this.check()
        const authenticated = this.session.usesAccount()
        const owner = authenticated ? await AccountStore.downloadOwner(platform) : ''
        this.check()
        return { source, owner, refresh: downloadRefresh(this.link, item, path, false, authenticated, owner, '', playback) }
      } catch (err) {
        if (platform !== 'guangya' || !this.options.temporaryShares ||
          (err as Error).message !== '光鸭要求先转存，此文件无法直接下载') throw new Error((err as Error).message)
        if (purposeCopy && !contentMd5(item.md5 ?? '')) throw new Error('copy-save-first')
        if (!this.signed()) this.login()
      }
    }
    this.submitted = false
    try { return await this.copy(item, path, playback, purposeCopy) }
    catch (error) {
      const reason = (error as Error).message
      if (DriveLogin.expired(error as Error) || reason.startsWith('请先登录')) this.session.loginRequired = true
      const fallback = platform === 'uc' && this.options.ucGuest || platform === 'quark' && this.options.quarkGuest
      if (fallback && !this.submitted && !this.session.loginRequired && this.valid() &&
        !(purposeCopy && /限流|rate-limit|HTTP 429/.test(reason)) &&
        !/拒绝|不允许|权限|变化|变更|频繁|未确认|停止|取消|不一致|失效/.test(reason)) {
        try { return await this.guest(item, path) } catch {}
      }
      throw new Error(reason)
    }
  }
}
