// Resolve only an authorized original. Playback, preview and download share
// the same file permission boundary. Refresh never invokes restore or upload.
import { Link, hostOf } from '../core/Links'
import { MediaRefresh, MediaSourceTicket } from '../media/MediaFormat'
import { shareDownload } from './Capabilities'
import { DriveFile } from './Files'
import { Personal } from './Personal'
import { ShareSession } from './ShareSession'

interface FileSource {
  url: string
  headers: Record<string, string>
}

export async function originalFile(platform: string, file: DriveFile, session: ShareSession,
  drive?: Personal): Promise<FileSource> {
  if (file.folder || file.downloadBlocked) throw new Error('网盘不允许下载此项目')
  if (drive) {
    const url = await drive.direct(file)
    return { url, headers: drive.downloadHeaders(url) }
  }
  if (shareDownload(platform)) return session.direct(file)
  if (!file.download || !file.download.startsWith('https://') || !hostOf(file.download)) {
    throw new Error('网盘没有返回可用的文件地址')
  }
  return session.publicDownload(file)
}

// Keep only stable identity fields. Temporary grants, thumbnails and old
// origin headers must never become input to the next authorization.
function fileIdentity(row: DriveFile, baidu: boolean): DriveFile {
  return { id: row.id, name: row.name, folder: row.folder, bytes: row.bytes, exactBytes: row.exactBytes, download: '',
    spaceId: row.spaceId, contentRevision: row.contentRevision, modified: row.modified,
    md5: row.md5, grant: baidu ? row.grant : undefined }
}

function matchOriginal(rows: DriveFile[], selected: DriveFile): DriveFile {
  const matches = rows.filter((item: DriveFile) => item.id === selected.id && item.folder === selected.folder)
  const row = matches[0]
  if (matches.length !== 1 || !selected.id || row.downloadBlocked || row.name !== selected.name ||
    row.spaceId !== selected.spaceId || selected.grant && row.grant !== selected.grant ||
    (!selected.folder && (row.bytes !== selected.bytes || (selected.exactBytes !== false && row.exactBytes === false) ||
    selected.md5 && row.md5 !== selected.md5 || selected.modified && row.modified !== selected.modified ||
    selected.contentRevision && row.contentRevision !== selected.contentRevision))) throw new Error('文件已变化，请重新打开')
  return row
}

export function mediaRefresh(link: Link, file: DriveFile, stack: DriveFile[], drive: Personal | undefined,
  authenticated: boolean, active: () => boolean): MediaRefresh {
  const baidu = !!drive && link.platform === 'baidu'
  const selected = fileIdentity(file, baidu)
  const path = stack.map((row: DriveFile): DriveFile => fileIdentity(row, baidu))
  return async (current: () => boolean): Promise<MediaSourceTicket> => {
    const check = (): void => {
      if (!current() || !active()) throw new Error('登录状态已变更')
    }
    check()
    const session = new ShareSession(link)
    try {
      let fresh: DriveFile
      if (drive) {
        const rows = await drive.list(path.length ? path[path.length - 1].id : '0')
        check()
        fresh = matchOriginal(rows, selected)
      } else {
        // An expired share grant can also refer to an expired ancestor.
        // Walk a fresh path and use only the grants from this attempt.
        const parents: DriveFile[] = []
        let rows = authenticated ? await session.listAfterLogin('', parents) : await session.list('', parents)
        check()
        for (const ancestor of path) {
          const folder = matchOriginal(rows, ancestor)
          parents.push(folder)
          rows = await session.list(folder.id, parents)
          check()
        }
        fresh = matchOriginal(rows, selected)
        const prepared = await session.prepareDownload(parents.length ? parents[parents.length - 1].id : '',
          [fresh], authenticated, parents)
        check()
        fresh = matchOriginal(prepared, selected)
      }
      const source = await originalFile(link.platform, fresh, session, drive)
      check()
      return { url: source.url, headers: source.headers, bytes: fresh.exactBytes === false ? 0 : fresh.bytes }
    } finally { session.cancel() }
  }
}
