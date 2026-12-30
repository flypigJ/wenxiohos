// A shared folder is a list of file identities, not a batch of restore jobs.
// Reopen only the episode or subtitle that the player actually requests.
import { Link, kind } from '../core/Links'
import { FolderPlaylist, MediaRefresh, MediaSourceTicket } from '../media/MediaFormat'
import { captionName } from '../media/FolderCaptions'
import { Options } from '../transfers/TransferModel'
import { AccountStore } from './AccountStore'
import { DriveFile } from './Files'
import { folderPlaylist } from './FolderPlaylist'
import { ShareDownload, ShareTicket } from './ShareDownload'
import { ShareSession } from './ShareSession'
import { TemporaryLease } from './TemporaryCopies'

export interface SharePlayback {
  folder: FolderPlaylist
  copyFor: (id: string) => TemporaryLease | undefined
  release: () => void
}

interface PlayingCopy {
  id: string
  refresh?: MediaRefresh
  lease?: TemporaryLease
}

function selectedIdentity(file: DriveFile, baidu: boolean): DriveFile {
  return { id: file.id, name: file.name, bytes: file.bytes, folder: file.folder, download: '',
    modified: file.modified, contentRevision: file.contentRevision, exactBytes: file.exactBytes, md5: file.md5,
    grant: baidu ? file.grant : undefined, restoreBlocked: file.restoreBlocked, downloadBlocked: file.downloadBlocked }
}

class SharePlayer {
  private link: Link
  private path: DriveFile[]
  private owner: string
  private account: () => boolean
  private options: Options = new Options()
  private playing?: PlayingCopy
  private queued = new Map<string, PlayingCopy>()
  private stopped: boolean = false
  private requests: Set<() => void> = new Set<() => void>()
  private sequence: number = 0
  private unresolved: Set<string> = new Set<string>()

  constructor(link: Link, path: DriveFile[], options: Options, first: DriveFile, receipt: ShareTicket) {
    this.link = { platform: link.platform, url: link.url, code: link.code, label: '', name: '' }
    this.path = path.map((file: DriveFile) => selectedIdentity(file, link.platform === 'baidu'))
    this.account = AccountStore.watching(link.platform)
    this.owner = receipt.owner
    this.options.quarkFast = false
    this.options.quarkGuest = options.quarkGuest
    this.options.ucGuest = options.ucGuest
    this.options.temporaryShares = options.temporaryShares
    this.playing = { id: first.id, refresh: receipt.refresh, lease: receipt.lease }
  }

  valid(): boolean {
    return !this.stopped && this.account() && !AccountStore.expired(this.link.platform) &&
      !!this.owner && AccountStore.ownerId(this.link.platform) === this.owner &&
      AccountStore.downloadId(this.link.platform) === this.owner
  }

  close(): void {
    if (this.stopped) return
    this.stopped = true
    this.requests.forEach((cancel: () => void) => cancel())
    this.requests.clear()
    this.queued.clear()
    this.playing?.lease?.release()
    this.playing = undefined
  }

  copyFor(id: string): TemporaryLease | undefined {
    if (!this.valid() || !this.playing || this.playing.id !== id || this.unresolved.has(id)) {
      throw new Error('请等待本集打开')
    }
    return this.playing.lease
  }

  bind(row: DriveFile): MediaRefresh | undefined {
    if (!row.id || row.downloadBlocked || row.restoreBlocked || row.readOnly ||
      row.exactBytes === false || row.bytes <= 0 || row.id === '0') return undefined
    const selected = selectedIdentity(row, this.link.platform === 'baidu')
    return (current: () => boolean, register?: (cancel: () => void) => void): Promise<MediaSourceTicket> =>
      this.resolve(selected, current, register)
  }

  private async resolve(selected: DriveFile, current: () => boolean,
    register?: (cancel: () => void) => void): Promise<MediaSourceTicket> {
    if (!current() || !this.valid()) throw new Error('已停止')
    const caption = captionName(selected.name)
    const turn = caption ? this.sequence : ++this.sequence
    let cancelled = false
    const active = (): boolean => !cancelled && this.sequence === turn && current() && this.valid()
    // Retry a previously selected episode against its existing copy. It is
    // never permission to create another copy, message or download task.
    if (!caption && this.playing?.id === selected.id) {
      const renew = this.playing.refresh
      if (!renew) throw new Error('请重新打开此文件')
      return renew(active, register)
    }
    // Foreground recovery can retry a cancelled load. A missing response
    // after submitting a restore does not authorize another server write.
    if (this.unresolved.has(selected.id)) throw new Error('转存结果未确认，请先核对网盘目录')
    if (!caption) {
      const previous = this.playing
      this.playing = undefined
      previous?.lease?.release()
      // Only a queue handoff keeps a relinquished copy reusable. Never
      // cache a media URL or keep the queue's cleanup blocked off screen.
      if (previous?.lease?.available?.()) this.queued.set(previous.id, previous)
      const old = this.queued.get(selected.id)
      this.queued.delete(selected.id)
      const lease = old?.lease?.reopen()
      if (old && lease) {
        const renew = old.refresh
        this.playing = { id: selected.id, refresh: renew, lease }
        if (!renew) throw new Error('请重新打开此文件')
        return renew(active, register)
      }
    }
    const session = new ShareSession(this.link)
    const route = new ShareDownload(this.link, this.options, session, active, () => {
      if (!active() || this.unresolved.has(selected.id)) throw new Error('转存结果未确认，请先核对网盘目录')
      this.unresolved.add(selected.id)
    })
    const stop = (): void => {
      if (cancelled) return
      cancelled = true
      route.close()
      session.cancel()
    }
    this.requests.add(stop)
    let receipt: ShareTicket | undefined = undefined
    let delivered = false
    try {
      register?.(stop)
      if (!active()) throw new Error('已停止')
      const target = await route.select([selected], this.path, true)
      if (!active() || target.length !== 1 || target[0].id !== selected.id || target[0].bytes !== selected.bytes ||
        target[0].name !== selected.name || target[0].folder || target[0].downloadBlocked) throw new Error('文件已变化')
      receipt = await route.ticket(target[0], this.path, true)
      if (!active() || receipt.owner && receipt.owner !== this.owner || receipt.lease && !receipt.owner ||
        receipt.source.bytes !== undefined && receipt.source.bytes !== selected.bytes) throw new Error('文件或账号已变化')
      const ticket: MediaSourceTicket = { url: receipt.source.url, headers: receipt.source.headers, bytes: selected.bytes }
      if (caption) ticket.release = receipt.lease?.release
      else this.playing = { id: selected.id, refresh: receipt.refresh, lease: receipt.lease }
      this.unresolved.delete(selected.id)
      delivered = true
      return ticket
    } finally {
      this.requests.delete(stop)
      stop()
      if (!delivered) receipt?.lease?.release()
    }
  }
}

export function sharePlayback(link: Link, path: DriveFile[], rows: DriveFile[], first: DriveFile,
  receipt: ShareTicket, options: Options): SharePlayback | undefined {
  if (!receipt.owner || !options.temporaryShares || !receipt.lease && link.platform !== 'baidu' ||
    path.length > 64 || path.some((dir: DriveFile) => !dir.folder || dir.downloadBlocked || dir.restoreBlocked) ||
    kind(first.name) !== 'media') return undefined
  const player = new SharePlayer(link, path, options, first, receipt)
  if (!player.valid()) return undefined
  const folder = folderPlaylist(rows, first, true, (entry: DriveFile) => player.bind(entry))
  return folder ? { folder, copyFor: (id: string): TemporaryLease | undefined => player.copyFor(id),
    release: (): void => player.close() } : undefined
}
