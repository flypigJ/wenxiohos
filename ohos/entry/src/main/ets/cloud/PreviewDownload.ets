// AGPL-3.0-only. The player supplies only a playlist position. All
// permissions and original-file resolution stay with the directory.
import { Link } from '../core/Links'
import { DocumentReceipt, FolderPlaylist, SaveOriginal } from '../media/MediaFormat'
import { Queue } from '../transfers/Queue'
import { AccountStore } from './AccountStore'
import { DriveLogin } from './DriveLogin'
import { DriveFile } from './Files'
import { downloadRefresh, verifiedPersonalFile } from './Original'
import { Personal } from './Personal'
import { SharePlayback } from './SharePlayback'
import { TemporaryLease } from './TemporaryCopies'

export interface PreviewOrigin {
  link: Link
  first: DriveFile
  rows: DriveFile[]
  folder?: FolderPlaylist
  player?: SharePlayback
  owner: string
  lease?: TemporaryLease
  valid: () => boolean
  download: (file: DriveFile, document?: DocumentReceipt) => Promise<boolean>
  added: () => void
}

function selected(origin: PreviewOrigin, index: number): DriveFile | undefined {
  const folder = origin.folder
  if (!folder) return index === -1 ? origin.first : undefined
  if (!Number.isInteger(index) || index < 0 || index >= folder.items.length) return undefined
  if (index === folder.initial) return origin.first
  const episode = folder.episode(index)
  if (!episode || episode.sourceIndex === undefined) return undefined
  const file = origin.rows[episode.sourceIndex]
  if (!file || file.spaceId !== origin.first.spaceId || episode.title !== file.name ||
    episode.bytes !== (file.exactBytes === false ? 0 : file.bytes)) return undefined
  return file
}

// Hand off a preview's private copy without replaying the restore POST.
// The queue pins the same cleanup receipt before the borrowed hold ends.
async function fromCopy(origin: PreviewOrigin, lease: TemporaryLease, chosen: DriveFile,
  document?: DocumentReceipt): Promise<boolean> {
  const owner = origin.owner
  const platform = origin.link.platform
  const valid = (): boolean => origin.valid() && !!owner && !AccountStore.expired(platform) &&
    AccountStore.downloadId(platform) === owner && AccountStore.ownerId(platform) === owner
  const check = (): void => {
    if (!valid()) throw new Error('网盘账号已变更')
  }
  check()
  const drop = lease.retain()
  let drive: Personal | undefined
  try {
    const copy = lease.item.file
    if (copy.folder || copy.downloadBlocked || copy.name !== chosen.name ||
      chosen.bytes > 0 && chosen.exactBytes !== false && copy.bytes !== chosen.bytes) return false
    drive = await DriveLogin.open(platform)
    if (!drive) return false
    const path = lease.item.path
    const file = await verifiedPersonalFile(drive, platform, path, copy, check)
    check()
    const source = platform === 'quark' ? await drive.download(file, Queue.options().quarkFast, valid) :
      await drive.direct(file)
    check()
    if (file.bytes > 0 && source.bytes !== undefined && source.bytes !== file.bytes) return false
    const refresh = downloadRefresh(origin.link, file, path, true, false, owner, '', false, source.fast === true)
    await Queue.add(source.url, chosen.name, source.headers, undefined, source.bytes ?? file.bytes, platform, owner,
      valid, refresh, source.fast === true, lease.id, source.fastReason ?? '', lease.confirmed ? { file, path } : undefined,
      undefined, document)
    // The queue commit is authoritative even if its screen has closed.
    try { origin.added() } catch {}
    return true
  } finally {
    try { drive?.close() } catch {}
    drop()
  }
}

export function previewDownload(origin: PreviewOrigin): SaveOriginal {
  const submitted = new Set<number>()
  let reserving = false
  return async (index: number, document?: DocumentReceipt): Promise<boolean> => {
    if (reserving || document?.pending || !origin.valid()) return false
    if (submitted.has(index)) return true
    const file = selected(origin, index)
    if (!file || file.folder || file.space || file.downloadBlocked) return false
    reserving = true
    try {
      const lease = origin.player ? origin.player.copyFor(file.id) : file === origin.first ? origin.lease : undefined
      if (lease && document) document.pending = true
      const added = lease ? await fromCopy(origin, lease, file, document) : await origin.download(file, document)
      if (added) submitted.add(index)
      return added
    } finally {
      if (document) document.pending = false
      reserving = false
    }
  }
}
