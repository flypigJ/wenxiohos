// AGPL-3.0-only. A restart hint for personal originals. The caller owns
// the queue binding and requires a confirmed, live receipt for a temporary
// copy. A hint conveys no authority to create, restore or remove anything.
import { util } from '@kit.ArkTS'
import { hash } from '@kit.CoreFileKit'
import { hostOf } from '../core/Links'
import { MediaRefresh, MediaSourceTicket } from '../media/MediaFormat'
import { AccountStore } from './AccountStore'
import { nativeManagement, temporaryDownload } from './Capabilities'
import { providerContent } from './ContentLinks'
import { DriveLogin } from './DriveLogin'
import { contentMd5, DriveFile, hasPikpakRevision } from './Files'
import { stablePersonalEntry } from './Original'
import { Personal } from './Personal'

const localId = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/
const unavailable = '无法确认原文件或登录状态，请重新打开'

function digest(fields: string[]): string {
  const key = hash.createHash('sha256')
  key.update(new util.TextEncoder().encodeInto(JSON.stringify(fields)).buffer as ArrayBuffer)
  return key.digest().toLowerCase()
}

// Version, root kind, account scope, 0..64 chained ancestors, file and
// checksum. The checksum detects truncation, it never replaces re-listing.
export function validOriginalStamp(value: string): boolean {
  if (typeof value !== 'string' || value.length < 198 || value.length > 4358 ||
    !/^o1[rs](?:\.[a-f0-9]{64}){3,67}$/.test(value) ||
    (value.startsWith('o1s') && value.length < 263)) return false
  try { return digest(['check', value.slice(0, -65)]) === value.slice(-64) }
  catch { return false }
}

function signedIn(platform: string, owner: string): boolean {
  return !AccountStore.expired(platform) && AccountStore.ownerId(platform) === owner &&
    AccountStore.downloadId(platform) === owner && AccountStore.ownerAvailable(platform, owner)
}

function scope(platform: string, owner: string, bytes: number, temporary: string, root: string, depth: number): string {
  if (!nativeManagement(platform) || platform === 'wopan' || platform === 'lanzou' ||
    !Number.isSafeInteger(bytes) || bytes <= 0 || depth < 0 || depth > 64 ||
    !localId.test(owner) || !signedIn(platform, owner) ||
    typeof temporary !== 'string' || temporary && (!localId.test(temporary) || !temporaryDownload(platform))) return ''
  const subject = AccountStore.active(platform)?.subject
  // These two adapters have no authenticated profile endpoint. They use the
  // immutable installed login row, never the changeable legacy browser slot.
  if (typeof subject !== 'string' || !subject && platform !== 'c139' && platform !== 'xunlei' ||
    subject && (!/^[a-zA-Z0-9_-]{1,128}$/.test(subject) ||
      /^(?:0+|-1|null|undefined|unknown|guest|anonymous|true|false)$/i.test(subject))) return ''
  return digest([root, platform, owner, subject, String(bytes), temporary, String(depth)])
}

function temporaryPath(platform: string, path: DriveFile[], temporary: string): boolean {
  const names = path.map((folder: DriveFile) => folder.name)
  if (!temporary) return !names.some((name: string) => /^AsterLink临时转存_[0-9a-f-]{36}$/.test(name)) &&
    !(names[0] === '文析助手临时转存' && names[1]?.startsWith('tr_'))
  if (platform === 'quark' || platform === 'uc' || platform === 'baidu') {
    if (names.length !== 2 || names[0] !== '文析助手临时转存') return false
    if (platform === 'baidu') return names[1] === 'tr_' + temporary
    return /^tr_[1-9]\d{0,15}_[0-9a-f]{8}$/.test(names[1]) && names[1].endsWith('_' + temporary.slice(0, 8))
  }
  return names.length === (platform === 'aliyun' ? 2 : 1) &&
    names[names.length - 1] === 'AsterLink临时转存_' + temporary
}

function personalSpace(platform: string): boolean {
  return platform === 'c139' || platform === 'tianyi'
}

function entryDigest(previous: string, platform: string, parent: string, row: DriveFile, folder: boolean): string {
  if (row.readOnly || row.downloadBlocked || row.folder !== folder ||
    typeof row.name !== 'string' || !row.name.trim() || row.name.length > 1024 ||
    row.name === '.' || row.name === '..' || /[\/\\\x00-\x1f\x7f]/.test(row.name)) return ''
  const space = row.spaceId ?? ''
  if (typeof space !== 'string') return ''
  if (parent === '@spaces') {
    if (!folder || !row.space) return ''
    if (platform === 'ctfile') {
      return /^[1-9]\d{0,31}$/.test(space) && row.id === '@ctfile:' + space ?
        digest([previous, 'ctfile', space]) : ''
    }
    if (row.id !== space || !(personalSpace(platform) && space === '0' ||
      platform === 'aliyun' && /^[a-zA-Z0-9_-]+:root$/.test(space))) return ''
    return digest([previous, 'space', space, row.name])
  }
  if (row.space || !stablePersonalEntry(platform, row, folder)) return ''
  let id = row.id
  if (platform === 'baidu') {
    // The id is a reusable absolute path. Require the exact parent and
    // authenticate each component with its independent provider fs_id.
    if (space || id.length > 8192 || typeof row.grant !== 'string' ||
      id !== (parent === '0' ? '' : parent) + '/' + row.name) return ''
    id = row.grant
  } else {
    if (!/^[a-zA-Z0-9_.:=-]{1,512}$/.test(id)) return ''
    if (platform === 'ctfile') {
      if (!/^[1-9]\d{0,31}$/.test(space) || !(folder ? /^d[1-9]\d*$/ : /^f[1-9]\d*$/).test(id)) return ''
    } else if (platform === 'aliyun') {
      if (!/^[a-zA-Z0-9_-]{1,128}:[a-zA-Z0-9_-]{1,160}$/.test(id) || id === space ||
        id.split(':')[0] + ':root' !== space) return ''
    } else if (space !== (personalSpace(platform) ? '0' : '')) return ''
  }
  // Child mutations can change directory mtime without changing identity.
  if (folder) return row.md5 || row.contentRevision ? '' : digest([previous, 'directory', space, id, row.name])
  if (row.exactBytes !== undefined && row.exactBytes !== true) return ''
  const md5 = contentMd5(row.md5 ?? '')
  let revision = ''
  if (row.contentRevision) {
    if (platform === 'pikpak' && hasPikpakRevision(row.contentRevision)) revision = row.contentRevision
    else if (platform === 'uc' || platform === 'pan123' || platform === 'guangya') {
      revision = contentMd5(row.contentRevision)
      if (md5 && md5 !== revision) return ''
    }
    if (!revision) return ''
  }
  if (!row.modified && !md5 && !revision || /^0+$/.test(md5) || /^(?:gcid:)?0+$/.test(revision)) return ''
  return digest([previous, 'file', space, id, row.name, String(row.bytes), String(row.modified ?? ''), md5, revision])
}

export function originalStamp(platform: string, owner: string, path: DriveFile[], file: DriveFile,
  temporary: string = ''): string {
  try {
    const ct = platform === 'ctfile'
    const root = ct || path[0]?.space ? 'o1s' : 'o1r'
    const depth = path.length + (ct ? 1 : 0)
    const initial = scope(platform, owner, file.bytes, temporary, root, depth)
    if (!initial || !temporaryPath(platform, path, temporary) || ct && !file.spaceId) return ''
    const parts = [root, initial]
    // CTFile uses a selected workspace outside the directory breadcrumb.
    if (ct) parts.push(digest([initial, 'ctfile', file.spaceId ?? '']))
    // Aliyun can expose a single space directly at '0'. Preserve that
    // exact route and still verify the drive prefix on every descendant.
    let parent = root === 'o1s' && !ct ? '@spaces' : '0'
    const folders = new Set<string>()
    for (const dir of path) {
      const identity = platform === 'baidu' ? dir.grant ?? '' : dir.id
      if (folders.has(identity) || dir.spaceId !== file.spaceId) return ''
      const part = entryDigest(parts[parts.length - 1], platform, parent, dir, true)
      if (!part) return ''
      folders.add(identity)
      parts.push(part)
      parent = dir.id
    }
    if (platform === 'baidu' && folders.has(file.grant ?? '')) return ''
    const leaf = entryDigest(parts[parts.length - 1], platform, parent, file, false)
    if (!leaf) return ''
    parts.push(leaf)
    const value = parts.join('.')
    return value + '.' + digest(['check', value])
  } catch { return '' }
}

async function matchingEntry(rows: DriveFile[], platform: string, parent: string, folder: boolean, bytes: number,
  previous: string, expected: string, check: () => void): Promise<DriveFile> {
  let chosen: DriveFile | undefined = undefined
  for (let i = 0; i < rows.length; i++) {
    if (i && i % 256 === 0) {
      await new Promise<void>((resolve) => setTimeout(resolve, 0))
      check()
    }
    const row = rows[i]
    if (row.folder !== folder || !folder && row.bytes !== bytes ||
      entryDigest(previous, platform, parent, row, folder) !== expected) continue
    if (chosen) throw new Error(unavailable)
    chosen = row
  }
  if (!chosen) throw new Error(unavailable)
  // A second row with the same identity is ambiguous even if denied,
  // partially populated or a different version.
  for (const other of rows) {
    if (other !== chosen && other.folder === folder &&
      (other.id === chosen.id || platform === 'baidu' && other.grant === chosen.grant)) throw new Error(unavailable)
  }
  return chosen
}

interface DirectoryRead {
  key: string
  rows: Promise<DriveFile[]>
  watching: () => boolean
  readers: number
  retire?: () => void
}

// Quark and UC issue original links by file id, independent of the listing
// client. Only overlap a read in progress. Each caller still verifies its
// own account, path, file and final ticket using its own Personal instance.
class OriginalListings {
  private static running: Map<string, DirectoryRead> = new Map()
  private readonly drive: Personal
  private readonly platform: string
  private readonly scope: string
  private joined?: DirectoryRead
  private leading: boolean = false

  constructor(drive: Personal, platform: string, owner: string, group: string) {
    this.drive = drive
    this.platform = platform
    this.scope = digest([platform, owner, group])
  }

  private static forget(read: DirectoryRead): void {
    if (OriginalListings.running.get(read.key) === read) OriginalListings.running.delete(read.key)
  }

  private leave(): void {
    const read = this.joined
    if (!read) return
    this.joined = undefined
    read.readers--
    if (!read.readers) {
      OriginalListings.forget(read)
      read.retire?.()
    }
  }

  close(): void {
    // Cancelling the initiator cannot close the request under a sibling.
    if (this.joined && this.leading) this.joined.retire = (): void => this.drive.close()
    else this.drive.close()
    this.leave()
  }

  async list(parent: string, path: DriveFile[], subject: string): Promise<DriveFile[]> {
    const key = digest([this.scope, subject, parent, JSON.stringify(path.map((row: DriveFile) => [row.id, row.name]))])
    let read = OriginalListings.running.get(key)
    this.leading = false
    if (!read || !read.watching()) {
      const start: DirectoryRead = { key, watching: AccountStore.watching(this.platform),
        rows: this.drive.list(parent), readers: 0 }
      OriginalListings.running.set(key, start)
      start.rows.then(() => OriginalListings.forget(start), () => OriginalListings.forget(start))
      read = start
      this.leading = true
    }
    this.joined = read
    read.readers++
    try { return await read.rows } finally { this.leave() }
  }
}

async function reread(drive: Personal, platform: string, owner: string, parts: string[], bytes: number,
  temporary: string, check: () => void, listings?: OriginalListings): Promise<DriveFile> {
  await drive.connect()
  check()
  let verified = ''
  if (listings) {
    verified = await drive.identify()
    check()
    if (!verified || verified !== AccountStore.active(platform)?.subject) throw new Error(unavailable)
  }
  const path: DriveFile[] = []
  let parent = parts[0] === 'o1s' ? '@spaces' : '0'
  let workspace = ''
  for (let i = 2; i < parts.length - 1; i++) {
    const rows = listings ? await listings.list(parent, path, verified) : await drive.list(parent)
    check()
    if (workspace && drive.readWorkspace() !== workspace) throw new Error(unavailable)
    // Aliyun and Weiyun establish their verified profile when opening
    // the first listing. Check before following any descendant identifier.
    if (!listings && i === 2) {
      const subject = await drive.identify()
      check()
      if (subject !== AccountStore.active(platform)?.subject) throw new Error(unavailable)
    }
    const folder = i < parts.length - 2
    if (!folder && temporary && rows.length !== 1) throw new Error(unavailable)
    const row = await matchingEntry(rows, platform, parent, folder, bytes, parts[i - 1], parts[i], check)
    check()
    if (!folder) {
      if (originalStamp(platform, owner, path, row, temporary) !== parts.join('.')) throw new Error(unavailable)
      return row
    }
    if (platform === 'ctfile' && parent === '@spaces') {
      workspace = row.spaceId ?? ''
      await drive.connect(false, workspace)
      check()
      if (!workspace || drive.readWorkspace() !== workspace) throw new Error(unavailable)
      parent = '0'
    } else {
      path.push(row)
      parent = row.id
    }
  }
  throw new Error(unavailable)
}

// Resolve lazily at admission or on resume. Keep only the local owner and
// digest chain, never a Personal, a login or a signed download address.
export function reopenOriginal(platform: string, owner: string, stamp: string, bytes: number,
  temporary: string = '', batch: string = '', firstSelf?: () => boolean): MediaRefresh | undefined {
  if (!validOriginalStamp(stamp)) return undefined
  const parts = stamp.split('.')
  const matches = (): boolean =>
    scope(platform, owner, bytes, temporary, parts[0], parts.length - 4) === parts[1]
  try { if (!matches()) return undefined } catch { return undefined }
  const watching = AccountStore.watching(platform)
  return async (current: () => boolean, register?: (cancel: () => void) => void,
    allowFast: boolean = false): Promise<MediaSourceTicket> => {
    const click = firstSelf
    firstSelf = undefined
    let release: (() => void) | undefined = undefined
    let closed = false
    const active = (): boolean => !closed && current() && watching() && signedIn(platform, owner)
    const check = (): void => { if (!active()) throw new Error(unavailable) }
    const cancel = (): void => {
      closed = true
      const stop = release
      release = undefined
      try { stop?.() } catch {}
    }
    // One call may be paging for a while after the active account changes.
    const timer = setInterval(() => { try { check() } catch { cancel() } }, 300)
    try {
      register?.(cancel)
      check()
      if (!matches()) throw new Error(unavailable)
      const drive = await DriveLogin.open(platform)
      if (!drive) throw new Error(unavailable)
      const listings = batch && !temporary && !allowFast && (platform === 'quark' || platform === 'uc') ?
        new OriginalListings(drive, platform, owner, batch) : undefined
      release = (): void => { if (listings) listings.close(); else drive.close() }
      check()
      const file = await reread(drive, platform, owner, parts, bytes, temporary, check, listings)
      check()
      const reuse = allowFast === true && platform === 'quark'
      const create = reuse && !batch && !temporary && click?.() === true
      const live = (): boolean => active() && (!create || click?.() === true)
      const ticket = reuse ? await drive.download(file, true, live, create) : await drive.direct(file)
      check()
      if (!matches() || ticket.bytes !== undefined && ticket.bytes !== bytes || ticket.fast && !reuse ||
        !ticket.url.startsWith('https://') || !hostOf(ticket.url) ||
        (platform === 'quark' || platform === 'uc') && !providerContent(ticket.url, [platform + '.cn'])) {
        throw new Error(unavailable)
      }
      const result: MediaSourceTicket = { url: ticket.url, headers: ticket.headers, bytes }
      if (ticket.fast === true) result.fast = true
      else if (reuse && ticket.fastReason) result.fastReason = ticket.fastReason
      return result
    } catch (error) {
      // Keep only an explicit login verdict for the still-selected profile.
      if (active() && DriveLogin.expired(error as Error)) throw new Error('登录已过期')
      // Provider messages can contain one-time authorizations.
      throw new Error(unavailable)
    } finally {
      clearInterval(timer)
      cancel()
    }
  }
}
