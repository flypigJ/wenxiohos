// Resolve only an authorized original. Playback, preview and download share
// the same file permission boundary. Refresh never invokes restore or upload.
import { Link, classify, hostOf, kind } from '../core/Links'
import { driveLength, MeasuredFile } from '../transfers/DriveLength'
import { MediaRefresh, MediaSourceTicket } from '../media/MediaFormat'
import { checkFor } from './AccountCookies'
import { accountCookie, AccountStore } from './AccountStore'
import { nativeManagement, shareDownload } from './Capabilities'
import { providerContent, publicContent } from './ContentLinks'
import { DriveLogin } from './DriveLogin'
import { contentMd5, DriveFile, DriveSource } from './Files'
import { Personal } from './Personal'
import { ShareSession } from './ShareSession'

export async function originalFile(platform: string, file: DriveFile, session: ShareSession,
  drive?: Personal, playback: boolean = false): Promise<DriveSource> {
  if (file.folder || file.downloadBlocked) throw new Error('网盘不允许下载此项目')
  if (drive) return drive.direct(file, playback)
  if (shareDownload(platform)) return session.direct(file)
  if (!file.download || !file.download.startsWith('https://') || !hostOf(file.download)) {
    throw new Error('网盘没有返回可用的文件地址')
  }
  if (platform === 'pan123') return session.pan123Download(file)
  return session.publicDownload(file)
}

// Keep only stable identity fields. Temporary grants, thumbnails and old
// origin headers must never become input to the next authorization.
function fileIdentity(row: DriveFile, baidu: boolean): DriveFile {
  return { id: row.id, name: row.name, folder: row.folder, bytes: row.bytes, exactBytes: row.exactBytes, download: '',
    space: row.space, spaceId: row.spaceId, readOnly: row.readOnly, contentRevision: row.contentRevision, modified: row.modified,
    md5: row.md5, grant: baidu ? row.grant : undefined }
}

function matchOriginal(rows: DriveFile[], selected: DriveFile, strict: boolean = false): DriveFile {
  const matches = rows.filter((item: DriveFile) => item.id === selected.id && item.folder === selected.folder)
  const row = matches[0]
  if (matches.length !== 1 || !selected.id || row.downloadBlocked || row.name !== selected.name ||
    row.spaceId !== selected.spaceId || selected.grant && row.grant !== selected.grant ||
    // A child write can advance its parent's mtime. Verify folder identity,
    // name, permissions and space above, and the actual file version below.
    (strict && (!!row.space !== !!selected.space || !!row.readOnly !== !!selected.readOnly ||
      !selected.folder && row.modified !== selected.modified || row.contentRevision !== selected.contentRevision ||
      row.md5 !== selected.md5)) ||
    (!selected.folder && (row.bytes !== selected.bytes || (selected.exactBytes !== false && row.exactBytes === false) ||
    selected.md5 && row.md5 !== selected.md5 || selected.modified && row.modified !== selected.modified ||
    selected.contentRevision && row.contentRevision !== selected.contentRevision))) throw new Error('文件已变化，请重新打开')
  return row
}

// Reopen the whole path before accepting a renewed authorization or
// downloading an existing playback copy. Never trust the old media URL.
export async function verifiedPersonalFile(drive: Personal, platform: string, path: DriveFile[],
  selected: DriveFile, check: () => void): Promise<DriveFile> {
  check()
  if (platform === 'ctfile') {
    await drive.connect(false, selected.spaceId)
    if (drive.readWorkspace() !== selected.spaceId) throw new Error('存储空间已变更，请重新选择')
  } else await drive.connect()
  check()
  let rows = await drive.list(path[0]?.space ? '@spaces' : '0')
  check()
  for (const ancestor of path) {
    const folder = matchOriginal(rows, fileIdentity(ancestor, platform === 'baidu'), true)
    rows = await drive.list(folder.id)
    check()
  }
  return matchOriginal(rows, fileIdentity(selected, platform === 'baidu'), true)
}

async function shareOriginal(session: ShareSession, path: DriveFile[], selected: DriveFile, authenticated: boolean,
  check: () => void, download: string = '', guestOnly: boolean = false): Promise<DriveFile> {
  // Some providers bind a login only in prepareDownload. Once present it
  // must never disappear; a guest may not be promoted at any point.
  const strict = !!download
  // A guest Quark/UC grant is independent of the browser profile. It
  // can neither consume that profile nor turn into an account grant.
  const guest = !authenticated && strict && !guestOnly ? checkFor(download) : undefined
  let bound = false
  const verify = (ready: boolean): void => {
    check()
    if (!strict) return
    const using = session.usesAccount()
    if ((using && !authenticated) || (!using && (bound || ready && authenticated))) throw new Error('登录状态已变更')
    bound = using
  }
  const parents: DriveFile[] = []
  if (guest) {
    if (await accountCookie(guest.origin)) throw new Error('登录状态已变更')
    check()
  }
  let rows = authenticated ? await session.listAfterLogin('', parents) : await session.list('', parents)
  verify(false)
  for (const ancestor of path) {
    const folder = matchOriginal(rows, ancestor, strict)
    parents.push(folder)
    rows = await session.list(folder.id, parents)
    verify(false)
  }
  const fresh = matchOriginal(rows, selected, strict)
  // A login may also arrive in the original browser profile while the
  // folder list is loading, without replacing a stored account.
  if (guest) {
    if (await accountCookie(guest.origin)) throw new Error('登录状态已变更')
    check()
  }
  const prepared = await session.prepareDownload(parents.length ? parents[parents.length - 1].id : '',
    [fresh], authenticated, parents, guestOnly)
  verify(true)
  return matchOriginal(prepared, selected, strict)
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
        const guestOnly = !authenticated && (link.platform === 'quark' || link.platform === 'uc')
        fresh = await shareOriginal(session, path, selected, authenticated, check, '', guestOnly)
        if (guestOnly && session.usesAccount()) throw new Error('登录状态已变更')
        check()
      }
      const source = await originalFile(link.platform, fresh, session, drive, baidu && kind(fresh.name) === 'media')
      check()
      return { url: source.url, headers: source.headers, bytes: source.bytes ?? (fresh.exactBytes === false ? 0 : fresh.bytes) }
    } finally { session.cancel() }
  }
}

function stableEntry(row: DriveFile, folder: boolean, baidu: boolean, personal: boolean, measured: boolean = false): boolean {
  if (row.folder !== folder || row.downloadBlocked || typeof row.name !== 'string' || !row.name.trim() ||
    typeof row.id !== 'string' || !row.id.trim() || row.id === '0' || row.id.startsWith('@') ||
    row.id === '.' || row.id === '..' || /[\\\x00-\x1f\x7f]/.test(row.id) ||
    row.md5 && !contentMd5(row.md5) || row.modified !== undefined &&
    (!Number.isSafeInteger(row.modified) || row.modified <= 0)) return false
  if (!folder && (row.space || (!measured && row.exactBytes === false) || !Number.isSafeInteger(row.bytes) || row.bytes < 0 || (!measured && row.bytes === 0))) return false
  // Baidu's directory and personal IDs are reusable paths. Only the original
  // fs_id authorizes a re-open; its public file IDs are already fs_ids.
  if (baidu) return /^[1-9]\d{0,31}$/.test(personal || folder ? row.grant ?? '' : row.id)
  return !row.id.includes('/')
}

// A persisted fingerprint must obey the same checks as a live personal
// reader. An estimated length cannot be carried over to a new process.
export function stablePersonalEntry(platform: string, row: DriveFile, folder: boolean): boolean {
  return stableEntry(row, folder, platform === 'baidu', true)
}

// This resolver is valid only in memory. Do not retain a closed Personal,
// a live share grant, the original request headers or any page references.
export function downloadRefresh(link: Link, file: DriveFile, stack: DriveFile[], personal: boolean,
  authenticated: boolean, owner: string, publicViewer: string = '', playback: boolean = false,
  fast: boolean = false, measured?: MeasuredFile): MediaRefresh | undefined {
  const platform = link.platform
  if (measured && (file.exactBytes !== false || !Number.isSafeInteger(measured.bytes) || measured.bytes <= 0 ||
    !['ilanzou', 'feijipan', 'ctfile', 'lanzou'].includes(platform))) return undefined
  const verified = measured?.bytes
  const wifi = measured?.wifi === true
  const baidu = platform === 'baidu'
  if (personal && platform === 'ctfile' && (!file.spaceId || !/^[1-9]\d{0,31}$/.test(file.spaceId) ||
    stack.some((dir: DriveFile) => dir.spaceId !== file.spaceId))) return undefined
  // Only a 123 public playlist can have an unrelated signed-in viewer.
  // Preserve guest verification and revoke the resolver on any profile change.
  if (publicViewer && (platform !== 'pan123' || personal || authenticated || owner ||
    !publicContent(platform, file.download))) return undefined
  const guestOnly = !personal && !authenticated && (platform === 'quark' || platform === 'uc')
  // The viewer invalidates the operation on account switch. It grants
  // no authority to use credentials for an anonymously issued ticket.
  const profile = guestOnly ? AccountStore.downloadId(platform) : publicViewer || owner
  if (!nativeManagement(platform) || !stableEntry(file, false, baidu, personal, !!measured) || stack.length > 64 ||
    (personal ? !owner : authenticated !== !!owner || classify(hostOf(link.url)) !== platform) ||
    (personal && platform === 'wopan' && !file.contentRevision)) return undefined
  const seen = new Set<string>()
  for (const folder of stack) {
    if (!stableEntry(folder, true, baidu, personal) || seen.has(folder.id) ||
      (folder.space && (!personal || seen.size !== 0)) ||
      (folder.spaceId && file.spaceId && folder.spaceId !== file.spaceId)) return undefined
    seen.add(folder.id)
  }
  const watching = AccountStore.watching(platform)
  // A browser-profile download ID does not prove that its underlying
  // browser cookies still identify the same user. Only use a stored owner.
  const active = (): boolean => watching() && !AccountStore.expired(platform) &&
    AccountStore.downloadId(platform) === profile && (guestOnly || AccountStore.ownerId(platform) === profile)
  if (!active()) return undefined
  const route: Link = { platform, url: personal ? '' : link.url, code: personal ? '' : link.code, name: '', label: '' }
  const path = stack.map((row: DriveFile): DriveFile => fileIdentity(row, baidu))
  const selected = fileIdentity(file, baidu && personal)
  return async (current: () => boolean, register?: (cancel: () => void) => void,
    allowFast: boolean = false): Promise<MediaSourceTicket> => {
    const reuse = allowFast && fast && personal && !playback && platform === 'quark'
    let release: (() => void) | undefined = undefined
    let closed = false
    const close = (): void => {
      closed = true
      const stop = release
      release = undefined
      try { stop?.() } catch {}
    }
    const check = (): void => {
      if (closed || !current() || !active()) throw new Error('登录状态已变更')
    }
    // A single list() can issue many page requests before resolving.
    const timer = setInterval(() => { try { check() } catch { close() } }, 300)
    try {
      register?.(close)
      check()
      let ticket: DriveSource
      if (personal) {
        const drive = await DriveLogin.open(platform)
        if (!drive) throw new Error('登录状态已变更')
        // Cancellation may have arrived while opening. Install cleanup
        // before checking so even that late handle is closed in finally.
        release = (): void => drive.close()
        check()
        const fresh = await verifiedPersonalFile(drive, platform, path, selected, check)
        ticket = reuse ?
          await drive.download(fresh, true, (): boolean => !closed && current() && active(), false) :
          await drive.direct(fresh, baidu && playback && kind(fresh.name) === 'media')
        check()
      } else {
        const session = new ShareSession(route)
        release = (): void => session.cancel()
        const fresh = await shareOriginal(session, path, selected, authenticated, check, platform, guestOnly)
        check()
        ticket = await originalFile(platform, fresh, session)
        check()
        if (session.usesAccount() !== authenticated) throw new Error('登录状态已变更')
      }
      // Compare the rounded listing to its previous listing, then require the
      // newly signed object to match the size actually measured at enqueue.
      const expected = verified ?? selected.bytes
      if (ticket.bytes !== undefined && ticket.bytes !== expected) throw new Error('文件已变化，请重新打开')
      if (verified !== undefined) {
        const length = await driveLength(ticket.url, ticket.headers, wifi, (): boolean => !closed && current() && active())
        check()
        if (length !== verified) throw new Error('文件已变化，请重新打开')
      }
      if (!ticket.url.startsWith('https://') || !hostOf(ticket.url)) throw new Error('文件地址无效')
      if ((platform === 'quark' || platform === 'uc') &&
        !providerContent(ticket.url, [platform + '.cn'])) throw new Error('文件地址无效')
      const renewed: MediaSourceTicket = { url: ticket.url, headers: ticket.headers, bytes: expected }
      if (ticket.fast === true) {
        if (!reuse) throw new Error('文件授权方式已变更')
        renewed.fast = true
      }
      return renewed
    } catch {
      // Provider failures may include signed addresses or extraction codes.
      throw new Error('无法确认原文件或登录状态，请重新打开')
    } finally {
      clearInterval(timer)
      close()
    }
  }
}
