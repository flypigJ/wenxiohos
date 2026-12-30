import { MediaRefresh, MediaSourceTicket } from '../media/MediaFormat'
import { AccountStore } from './AccountStore'
import { DriveLogin } from './DriveLogin'
import { DriveFile } from './Files'
import { Personal } from './Personal'
import { ShareTicket } from './ShareDownload'
import { UcQuality, ucFilename, ucVideo } from './UcContent'

function ucIdentity(row: DriveFile): DriveFile {
  return { id: row.id, name: row.name, folder: row.folder, bytes: row.bytes, exactBytes: row.exactBytes,
    modified: row.modified, md5: row.md5, contentRevision: row.contentRevision,
    downloadBlocked: row.downloadBlocked, download: '' }
}

function ucMatch(rows: DriveFile[], original: DriveFile, temporaryFolder: boolean = false): DriveFile {
  const matches = rows.filter((file: DriveFile) => file.id === original.id)
  const row = matches[0]
  if (matches.length !== 1 || !row || row.folder !== original.folder || row.name !== original.name ||
    row.space || row.readOnly || row.downloadBlocked || (!temporaryFolder && row.modified !== original.modified) ||
    !row.folder && (row.bytes !== original.bytes || row.md5 !== original.md5 ||
    (row.exactBytes === false) !== (original.exactBytes === false))) {
    throw new Error('文件已变化，请刷新后重试')
  }
  return row
}

// Safe to retain until the task ends. Only directory identities and the
// confirmed MP4 rendition are captured, never browser cookies or the URL.
export class UcPlayable {
  private readonly file: DriveFile
  private readonly path: DriveFile[]
  private temporaryPath: boolean = false

  constructor(file: DriveFile, folders: DriveFile[]) {
    if (!ucVideo(file) || folders.length > 64 || folders.some((folder: DriveFile) =>
      !folder.folder || folder.space || folder.readOnly || folder.downloadBlocked || folder.id === '0' ||
      !/^[a-zA-Z0-9_-]{1,512}$/.test(folder.id))) throw new Error('请在个人网盘中选择可下载的视频')
    this.file = ucIdentity(file)
    this.path = folders.map((row: DriveFile) => ucIdentity(row))
  }

  name(quality: UcQuality): string { return ucFilename(this.file.name, quality) }

  // A guest URL is not an owned file. Bind playback, revalidation and
  // renewal to the exact private copy proved by the restore receipt.
  temporary(ticket: ShareTicket, owner: string): UcPlayable {
    const lease = ticket.lease
    if (!owner || ticket.owner !== owner || !lease || !lease.confirmed || !lease.id || !lease.item.path.length ||
      AccountStore.ownerId('uc') !== owner || AccountStore.downloadId('uc') !== owner || AccountStore.expired('uc')) {
      throw new Error('未能确认当前账号的临时副本')
    }
    const actual = lease.item.file
    const digest = this.file.contentRevision || this.file.md5
    if (actual.id === this.file.id || actual.name !== this.file.name || actual.bytes <= 0 ||
      actual.exactBytes === false || actual.bytes !== ticket.source.bytes ||
      (this.file.exactBytes !== false && this.file.bytes > 0 && actual.bytes !== this.file.bytes) ||
      (digest && actual.md5 && digest !== actual.md5)) {
      throw new Error('无法确认分享原件，请刷新后重试')
    }
    const copy = new UcPlayable(actual, lease.item.path)
    copy.temporaryPath = true
    return copy
  }

  async quality(drive: Personal): Promise<UcQuality> { return drive.ucQuality(this.file) }

  async confirmed(drive: Personal, quality: UcQuality, current: () => boolean,
    renew: boolean = false): Promise<MediaSourceTicket> {
    const check = (): void => {
      if (!current()) throw new Error('账号已变更或下载已停止')
    }
    check()
    let parent = '0'
    if (renew) {
      for (const ancestor of this.path) {
        const rows = await drive.list(parent)
        check()
        // Creating the copy can change its parent mtime after the receipt
        // path was recorded. Keep exact ancestor IDs, names and permissions.
        parent = ucMatch(rows, ancestor, this.temporaryPath).id
      }
    } else if (this.path.length) parent = this.path[this.path.length - 1].id
    const rows = await drive.list(parent)
    check()
    const source = await drive.ucVersion(ucMatch(rows, this.file), quality)
    check()
    if (source.bytes !== quality.size) throw new Error('所选画质已变化，请重新选择')
    return { url: source.url, headers: source.headers, bytes: quality.size }
  }

  refresh(owner: string, quality: UcQuality): MediaRefresh | undefined {
    const watching = AccountStore.watching('uc')
    const bound = (): boolean => watching() && !AccountStore.expired('uc') &&
      AccountStore.ownerId('uc') === owner && AccountStore.downloadId('uc') === owner
    if (!owner || !bound() || this.file.exactBytes === false || !Number.isSafeInteger(this.file.bytes) ||
      this.file.bytes <= 0) return undefined
    const chosen: UcQuality = { resolution: quality.resolution, width: quality.width,
      height: quality.height, size: quality.size }
    return async (current: () => boolean, register?: (cancel: () => void) => void): Promise<MediaSourceTicket> => {
      let drive: Personal | undefined
      let stopped = false
      const close = (): void => {
        stopped = true
        drive?.close()
        drive = undefined
      }
      const valid = (): boolean => !stopped && current() && bound()
      try {
        register?.(close)
        if (!valid()) throw new Error('已停止')
        const opened = await DriveLogin.open('uc')
        drive = opened
        if (!opened || !valid()) throw new Error('已停止')
        return await this.confirmed(opened, chosen, valid, true)
      } catch {
        throw new Error('无法确认原视频或所选画质，请重新打开')
      } finally { close() }
    }
  }
}
