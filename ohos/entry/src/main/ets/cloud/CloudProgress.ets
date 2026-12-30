// AGPL-3.0-only. Bind progress before the original directory is discarded.
// No player callback closes over the directory rows, link, grants or account.
import { util } from '@kit.ArkTS'
import { hash } from '@kit.CoreFileKit'
import { classify, hostOf, Link, publicShareRoute } from '../core/Links'
import { CloudMarks } from '../media/CloudMarks'
import { CloudMark, FolderPlaylist, FolderSource } from '../media/MediaFormat'
import { AccountStore } from './AccountStore'
import { nativeManagement } from './Capabilities'
import { contentMd5, DriveFile, hasPikpakRevision } from './Files'

function fingerprint(parts: string[]): string {
  const digest = hash.createHash('sha256')
  digest.update(new util.TextEncoder().encodeInto(JSON.stringify(parts)).buffer as ArrayBuffer)
  return digest.digest().toLowerCase()
}

function shareIdentity(link: Link, resolved: string): string {
  if (classify(hostOf(link.url)) !== link.platform) return ''
  // A resolved provider identifier is preferable to a short link. Never
  // fall back to hashing the address or its password/authorization parameters.
  if (resolved) return /^[a-zA-Z0-9_-]{1,256}$/.test(resolved) ? resolved : ''
  const parsed = publicShareRoute(link.url)
  if (parsed) return parsed.id
  const path = link.url.replace(/^https?:\/\/[^/?#]+/i, '').split(/[?#]/)[0]
  if (link.platform === 'baidu') return /^\/s\/1([\w-]{1,128})\/?$/.exec(path)?.[1] ?? ''
  if (link.platform === 'tianyi') return /^\/t\/([a-zA-Z0-9]{1,128})\/?$/.exec(path)?.[1] ?? ''
  if (link.platform === 'pan123') return /^\/(?:s|123pan)\/([\w-]{1,128})\/?$/.exec(path)?.[1] ?? ''
  if (['quark', 'uc', 'pan115', 'guangya', 'feijipan', 'pikpak'].includes(link.platform)) {
    return /^\/s\/([\w-]{1,128})\/?$/.exec(path)?.[1] ?? ''
  }
  return ''
}

function objectId(platform: string, personal: boolean, row: DriveFile): string {
  if (platform === 'baidu') {
    // Personal IDs and share directory IDs are paths. Only their fs_id
    // identifies the object. Other platforms' grant fields are never read.
    const id = personal || row.folder ? row.grant : row.id
    return id && /^[1-9]\d{0,31}$/.test(id) ? id : ''
  }
  if (!row.id || !/^[a-zA-Z0-9_:@.-]{1,512}$/.test(row.id) || row.id === '.' || row.id === '..' ||
    row.id === '0' && !row.space) return ''
  return row.id
}

function version(platform: string, personal: boolean, row: DriveFile): string {
  const id = objectId(platform, personal, row)
  if (!id || row.folder || row.space || row.downloadBlocked || row.exactBytes === false ||
    !Number.isSafeInteger(row.bytes) || row.bytes <= 0) return ''
  const modified = row.modified
  if (modified !== undefined && (!Number.isSafeInteger(modified) || modified <= 0)) return ''
  const md5 = contentMd5(row.md5 ?? '')
  if (row.md5 && !md5) return ''
  // Unicom and some shares use an ephemeral grant fingerprint as a revision.
  // Only documented original digests qualify as a persistent content version.
  let revision = ''
  if (platform === 'pikpak' && row.contentRevision) {
    if (!hasPikpakRevision(row.contentRevision)) return ''
    revision = row.contentRevision
  }
  if (['uc', 'pan123', 'guangya'].includes(platform)) {
    revision = contentMd5(row.contentRevision ?? '')
    if (row.contentRevision && !revision) return ''
    if (md5 && revision && md5 !== revision) return ''
  }
  if (!modified && !md5 && !revision) return ''
  return JSON.stringify([id, String(row.bytes), String(modified ?? ''), md5, revision])
}

function sessionLive(provider: string, owner: string): () => boolean {
  const watching = AccountStore.watching(provider)
  return (): boolean => watching() && !AccountStore.expired(provider) && AccountStore.ownerId(provider) === owner &&
    (owner ? AccountStore.ownerAvailable(provider, owner) : !AccountStore.knownWeb(provider))
}

// Defer per-item hashing until the episode is visible or selected. Large
// directories must not block the first frame to compute thousands of hashes.
function progressFor(provider: string, owner: string, scope: string, keys: string[],
  valid: () => boolean): (index: number) => CloudMark | undefined {
  const marks = new Map<number, CloudMark>()
  return (index: number): CloudMark | undefined => {
    if (!Number.isInteger(index) || !keys[index] || !valid()) return undefined
    const previous = marks.get(index)
    if (previous) return previous
    try {
      const mark = CloudMarks.bind(provider, owner, fingerprint([scope, keys[index]]), valid)
      if (mark) marks.set(index, mark)
      return mark
    } catch { return undefined }
  }
}

function single(title: string): FolderPlaylist {
  return { items: [{ title, url: '' }], initial: 0,
    episode: (_index: number): FolderSource | undefined => undefined, subtitles: (_index: number): FolderSource[] => [] }
}

export function withCloudProgress(folder: FolderPlaylist | undefined, link: Link, path: DriveFile[],
  rows: DriveFile[], selected: DriveFile, personal: boolean, authenticated: boolean,
  resolved: string): FolderPlaylist | undefined {
  try {
    const provider = link.platform
    const owner = AccountStore.ownerId(provider)
    if (!nativeManagement(provider) || (!owner && (personal || authenticated)) || path.length > 64) return folder
    const valid = sessionLive(provider, owner)
    if (!valid()) return folder
    const share = personal ? '' : shareIdentity(link, resolved)
    if (!personal && !share) return folder
    const space = selected.spaceId ?? ''
    if (space && !/^[a-zA-Z0-9_:@.-]{1,256}$/.test(space)) return folder
    if (personal && !space && ['aliyun', 'ctfile', 'tianyi', 'c139', 'wopan'].includes(provider)) return folder
    const scope = ['cloud-progress-v1', provider, owner, personal ? 'personal' : 'share', share, space]
    const parents = new Set<string>()
    for (let i = 0; i < path.length; i++) {
      const parent = path[i]
      if (!parent.folder || parent.downloadBlocked || (parent.spaceId ?? '') !== space) return folder
      if (parent.space) {
        if (!personal || !space || i !== 0 || parent.id !== space) return folder
        continue
      }
      const id = objectId(provider, personal, parent)
      if (!id || parents.has(id)) return folder
      parents.add(id)
      scope.push(id)
    }
    let selectedIndex = -1
    const duplicates = new Set<string>()
    const seen = new Set<string>()
    // A personal Baidu listing uses paths as row IDs. Reject ambiguous fs_id
    // aliases, including ones hidden from the playlist by permissions.
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]
      if (row.folder) continue
      if (row.id === selected.id) {
        if (selectedIndex >= 0) return folder
        selectedIndex = i
      }
      if (provider === 'baidu' && personal && row.grant) {
        if (seen.has(row.grant)) duplicates.add(row.grant)
        seen.add(row.grant)
      }
    }
    const initial = rows[selectedIndex]
    if (!initial || initial.name !== selected.name || initial.spaceId !== selected.spaceId ||
      version(provider, personal, initial) !== version(provider, personal, selected)) return folder
    const list = folder ?? single(selected.name)
    const keys: string[] = []
    for (let i = 0; i < list.items.length; i++) {
      const source = list.episode(i)
      const index = folder ? source?.sourceIndex ?? -1 : selectedIndex
      const row = rows[index]
      if (!row || (duplicates.size > 0 && duplicates.has(row.grant ?? '')) ||
        row.spaceId !== selected.spaceId || row.name !== list.items[i].title ||
        source && (source.title !== row.name || source.bytes !== row.bytes) ||
        i === list.initial && index !== selectedIndex) keys.push('')
      else keys.push(version(provider, personal, row))
    }
    if (!keys.some((key: string) => !!key)) return folder
    list.progress = progressFor(provider, owner, fingerprint(scope), keys, valid)
    return list
  } catch { return folder }
}
