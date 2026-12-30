import { DriveFile, DriveSource } from './Files'
import { independentContent, pan123Thumbnail } from './ContentLinks'
import { shareDownload } from './Capabilities'
import { DirectoryGroup, refreshSearchGroup } from './DirectorySearchModel'
import { originalFile } from './Original'
import { Personal } from './Personal'
import { ShareSession } from './ShareSession'

// Direct links are short-lived. Never serialize an authenticated request
// into a clipboard command or turn a request for a URL into a cloud write.
export function canCopyDownload(platform: string, personal: boolean, item: DriveFile): boolean {
  return !item.space && !item.folder && !item.downloadBlocked &&
    (personal || shareDownload(platform) || !!item.download)
}

function standalone(source: DriveSource, file: DriveFile): string {
  const address = independentContent(source.url, '')
  if (!address || source.fast || pan123Thumbnail(address) ||
    (source.bytes !== undefined && file.exactBytes !== false && file.bytes > 0 && file.bytes !== source.bytes)) return ''
  for (const name of Object.keys(source.headers)) {
    if (!['user-agent', 'origin', 'referer', 'accept', 'accept-language', 'accept-encoding'].includes(name.toLowerCase())) {
      return ''
    }
  }
  // Account parameters must not reach the clipboard, including nested
  // escaping in a signed redirect. Never unwrap and copy a nested target.
  let value = address
  for (let depth = 0; depth < 3; depth++) {
    if (/[?&;](?:authorization|app_?token|access_?token|refresh_?token|token|cookie|sid|seid|session(?:_?id)?|bduss(?:_bfess)?|bdstoken|stoken|sekey|__puus?|pwd|password|pass_?code(?:_token)?|share_(?:pwd|token)|g_tk|wyctoken)=/i.test(value)) return ''
    if (!/%[a-f0-9]{2}/i.test(value)) return address
    try { value = decodeURIComponent(value) } catch { return '' }
  }
  return ''
}

export async function copyableOriginal(platform: string, file: DriveFile, path: DriveFile[],
  session: ShareSession, drive: Personal | undefined, current: () => boolean): Promise<string> {
  const unavailable = '该网盘未提供可单独使用的下载链接'
  if (!current() || !canCopyDownload(platform, !!drive, file) ||
    path.some((parent: DriveFile) => !!parent.downloadBlocked)) throw new Error(unavailable)
  if (drive && platform === 'ctfile') {
    if (!file.spaceId) throw new Error(unavailable)
    await drive.connect(false, file.spaceId)
    if (!current() || drive.readWorkspace() !== file.spaceId) throw new Error(unavailable)
  }
  const selection: DirectoryGroup = { path, files: [file], parent: '', relative: '' }
  const live = await refreshSearchGroup(platform, selection, !!drive,
    (id: string, parents: DriveFile[]) => drive ? drive.list(id) : session.list(id, parents), current)
  const fresh = live.files[0]
  if (!current() || !canCopyDownload(platform, !!drive, fresh)) throw new Error(unavailable)
  let target = fresh
  if (!drive && shareDownload(platform)) {
    const rows = await session.prepareDownload(live.parent, [fresh], false, live.path)
    if (!current() || rows.length !== 1 || !canCopyDownload(platform, false, rows[0]) ||
      rows[0].id !== fresh.id || rows[0].spaceId !== fresh.spaceId || rows[0].name !== fresh.name ||
      rows[0].bytes !== fresh.bytes || rows[0].modified !== fresh.modified || rows[0].md5 !== fresh.md5 ||
      rows[0].contentRevision !== fresh.contentRevision) throw new Error(unavailable)
    target = rows[0]
  }
  const source = await originalFile(platform, target, session, drive)
  const url = standalone(source, target)
  if (!current() || !url) throw new Error(unavailable)
  return url
}
