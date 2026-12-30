import { kind } from '../core/Links'
import { captionMatches } from '../media/FolderCaptions'
import { extension, FolderPlaylist, FolderSource, MediaItem, MediaRefresh, mimeOf } from '../media/MediaFormat'
import { DriveFile } from './Files'

const MAX_TRACKS = 16
const CAPTION_LIMIT = 2 * 1024 * 1024

function mediaGroup(name: string): string {
  if (kind(name) !== 'media') return ''
  const ext = extension(name, '')
  if (ext === 'm3u8') return ''
  const mime = mimeOf(ext)
  return mime.startsWith('video/') ? 'video' : mime.startsWith('audio/') ? 'audio' : ''
}

function accessible(row: DriveFile, direct: boolean): boolean {
  return !row.folder && !row.space && !row.downloadBlocked && typeof row.id === 'string' && !!row.id.trim() &&
    typeof row.name === 'string' && !!row.name.trim() && !/[\\/\x00-\x1f\x7f]/.test(row.name) &&
    Number.isSafeInteger(row.bytes) && row.bytes >= 0 && (direct || typeof row.download === 'string' && !!row.download.trim())
}

function sameVersion(row: DriveFile, selected: DriveFile): boolean {
  return row.name === selected.name && row.bytes === selected.bytes &&
    (row.exactBytes === false) === (selected.exactBytes === false) && row.spaceId === selected.spaceId &&
    row.modified === selected.modified && row.contentRevision === selected.contentRevision &&
    row.md5 === selected.md5 && row.grant === selected.grant
}

// Only bound resolvers survive opening the player. In particular the returned
// callbacks do not capture the directory, CloudPanel or its authorize callback.
function playlist(episodes: FolderSource[], initial: number, tracks: FolderSource[]): FolderPlaylist {
  const items = episodes.map((source: FolderSource): MediaItem => ({ title: source.title, url: '' }))
  const episode = (index: number): FolderSource | undefined => Number.isInteger(index) ? episodes[index] : undefined
  const subtitles = (index: number): FolderSource[] => {
    const source = episode(index)
    if (!source) return []
    if (episodes.length === 1) return tracks.slice()
    const matches: FolderSource[] = []
    for (const track of tracks) {
      if (captionMatches(source.title, track.title)) matches.push(track)
      if (matches.length === MAX_TRACKS) break
    }
    return matches
  }
  return { items, initial, episode, subtitles }
}

export function folderPlaylist(rows: DriveFile[], selected: DriveFile, direct: boolean,
  authorize: (file: DriveFile) => MediaRefresh | undefined): FolderPlaylist | undefined {
  if (!accessible(selected, direct)) return undefined
  const group = mediaGroup(selected.name)
  if (!group) return undefined

  // A hidden or blocked duplicate is still ambiguous when the account
  // reopens this directory. Folders have a separate ID namespace.
  const files = new Map<string, DriveFile | undefined>()
  for (const row of rows) {
    if (!row.folder) files.set(row.id, files.has(row.id) ? undefined : row)
  }
  const current = files.get(selected.id)
  if (!current || !sameVersion(current, selected)) return undefined

  const episodes: FolderSource[] = []
  const captions: DriveFile[] = []
  let initial = -1
  for (const row of files.values()) {
    if (!row || row.spaceId !== selected.spaceId || !accessible(row, direct)) continue
    const bytes = row.exactBytes === false ? 0 : row.bytes
    if (bytes <= CAPTION_LIMIT && /\.(srt|vtt)$/i.test(row.name)) {
      captions.push(row)
    } else if (mediaGroup(row.name) === group) {
      const refresh = authorize(row)
      if (!refresh) continue
      if (row === current) initial = episodes.length
      episodes.push({ title: row.name, bytes, refresh })
    }
  }
  if (initial < 0) return undefined

  const tracks: FolderSource[] = []
  for (const row of captions) {
    if (episodes.length === 1 && !captionMatches(current.name, row.name)) continue
    const refresh = authorize(row)
    if (!refresh) continue
    tracks.push({ title: row.name, bytes: row.exactBytes === false ? 0 : row.bytes, refresh })
    if (episodes.length === 1 && tracks.length === MAX_TRACKS) break
  }
  if (episodes.length === 1 && !tracks.length) return undefined
  return playlist(episodes, initial, tracks)
}
