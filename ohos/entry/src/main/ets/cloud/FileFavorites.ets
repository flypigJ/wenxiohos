import { util } from '@kit.ArkTS'
import { AccountStore, FavoriteScope } from './AccountStore'
import { DriveFile } from './Files'

export interface FileFavorite {
  id: string
  path: DriveFile[]
  parent: string
  file: DriveFile
  note: string
  createdAt: number
}

const changed = '收藏已失效，请重新打开网盘'
const invalid = '此项目无法收藏'
const savedFields = ['id', 'path', 'file', 'note', 'createdAt', 'name', 'folder', 'bytes', 'modified', 'space', 'spaceId']

function safeLabel(value: string, limit: number): boolean {
  return typeof value === 'string' && value.length <= limit && !/[\x00-\x1f\x7f\u202a-\u202e]/.test(value) &&
    !/(?:[a-z][a-z0-9+.-]*:\/\/|https?%3a%2f%2f|bearer\s+|(?:cookie|authorization|bduss|__puus?|access_token|password|grant|token)\s*[:=])/i.test(value)
}

function noteOf(value: string): string {
  if (!safeLabel(value, 80)) throw new Error('备注最多 80 字，请勿填写链接或登录信息')
  return value.trim()
}

// Reconstruct from a small, explicit projection even when reading the database.
// Only the live directory, never a bookmark, can supply a transfer or preview.
function node(platform: string, file: DriveFile, first: boolean): DriveFile {
  if (!file || !safeLabel(file.id, 4096) || !file.id.trim() || file.id === '0' || file.id.startsWith('@') || file.id.startsWith('//') ||
    /(^|[\/\\])\.\.?([\/\\]|$)/.test(file.id) || !safeLabel(file.name, 1024) || !file.name.trim() ||
    /[\/\\]/.test(file.name) || file.name === '.' || file.name === '..' || file.readOnly ||
    (file.space && !first) ||
    typeof file.folder !== 'boolean' || !Number.isSafeInteger(file.bytes) || file.bytes < 0) throw new Error(invalid)
  if (platform === 'aliyun') {
    const parts = file.id.split(':')
    if (parts.length !== 2 || !/^[A-Za-z0-9_-]{1,128}$/.test(parts[0]) || !parts[1] ||
      file.spaceId !== parts[0] + ':root' || (parts[1] === 'root') !== !!file.space) throw new Error(invalid)
  } else if (platform === 'ctfile') {
    // Retain old unscoped bookmarks for editing/removal, but never infer
    // the workspace from whichever one is currently the default.
    if (file.space || (file.spaceId !== undefined &&
      (typeof file.spaceId !== 'string' || !/^(?:0|[1-9]\d{0,31})$/.test(file.spaceId)))) throw new Error(invalid)
  } else if (file.space || (file.spaceId !== undefined && file.spaceId !== '0')) throw new Error(invalid)
  const clean: DriveFile = { id: file.id, name: file.name, folder: file.folder,
    bytes: file.folder ? 0 : file.bytes, download: '' }
  if (file.space) clean.space = true
  if (file.spaceId) clean.spaceId = file.spaceId
  if (!file.folder && file.modified && Number.isSafeInteger(file.modified) && file.modified > 0) clean.modified = file.modified
  return clean
}

function bookmark(platform: string, id: string, path: DriveFile[], file: DriveFile, note: string, created: number): FileFavorite {
  if (typeof id !== 'string' || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id) ||
    !Array.isArray(path) || path.length > 64 || !Number.isSafeInteger(created) || created <= 0) throw new Error(invalid)
  const target = node(platform, file, false)
  const seen = new Set<string>([target.id])
  const trail: DriveFile[] = []
  for (const folder of path) {
    const item = node(platform, folder, !trail.length)
    if (!item.folder || seen.has(item.id) || item.spaceId !== target.spaceId) throw new Error(invalid)
    seen.add(item.id)
    trail.push(item)
  }
  const parent = trail.length ? trail[trail.length - 1].id : '0'
  return { id, path: trail, parent, file: target, note: noteOf(note), createdAt: created }
}

function unpackFavorites(platform: string, value: string): FileFavorite[] {
  try {
    const parsed = JSON.parse(value) as FileFavorite[]
    if (!Array.isArray(parsed) || parsed.length > 300) throw new Error(invalid)
    const ids = new Set<string>()
    return parsed.map((row: FileFavorite) => {
      if (ids.has(row.id)) throw new Error(invalid)
      ids.add(row.id)
      return bookmark(platform, row.id, row.path, row.file, row.note, row.createdAt)
    })
  } catch {
    throw new Error('无法读取本机文件收藏')
  }
}

function sameLocation(saved: FileFavorite, path: DriveFile[], file: DriveFile): boolean {
  return !file.readOnly && !file.space && saved.file.folder === file.folder && saved.file.id === file.id &&
    saved.file.spaceId === file.spaceId && saved.path.length === path.length &&
    path.every((p: DriveFile, i: number) => p.folder && !p.readOnly && p.id === saved.path[i].id &&
      p.spaceId === saved.path[i].spaceId && !!p.space === !!saved.path[i].space)
}

export class FileFavorites {
  private platform: string
  private scope: FavoriteScope
  private known: Map<string, string> = new Map()

  private constructor(platform: string, scope: FavoriteScope) {
    this.platform = platform
    this.scope = scope
  }

  static bind(platform: string): FileFavorites | undefined {
    const scope = AccountStore.favorites(platform)
    return scope ? new FileFavorites(platform, scope) : undefined
  }

  valid(): boolean { return this.scope.valid() }

  private async update(change?: (rows: FileFavorite[]) => void): Promise<FileFavorite[]> {
    if (!this.valid()) throw new Error(changed)
    const data = change ? await this.scope.records((value: string) => {
      const rows = unpackFavorites(this.platform, value)
      change(rows)
      if (rows.length > 300) throw new Error('收藏过多，请移除部分项目')
      return JSON.stringify(rows, savedFields)
    }) : await this.scope.records()
    if (!this.valid()) throw new Error(changed)
    const rows = unpackFavorites(this.platform, data)
    this.known.clear()
    for (const row of rows) this.known.set(row.id, JSON.stringify(row))
    return rows
  }

  list(): Promise<FileFavorite[]> { return this.update() }

  async save(path: DriveFile[], file: DriveFile, note: string = ''): Promise<FileFavorite[]> {
    const next = bookmark(this.platform, util.generateRandomUUID(true), path, file, note, Date.now())
    return this.update((rows: FileFavorite[]) => {
      const old = rows.findIndex((saved: FileFavorite) => sameLocation(saved, next.path, next.file))
      if (old >= 0) {
        next.id = rows[old].id
        next.createdAt = rows[old].createdAt
        if (!next.note) next.note = rows[old].note
        rows.splice(old, 1)
      }
      rows.unshift(next)
    })
  }

  async rename(id: string, note: string): Promise<FileFavorite[]> {
    const title = noteOf(note)
    return this.update((rows: FileFavorite[]) => {
      const row = rows.find((item: FileFavorite) => item.id === id)
      if (!row || this.known.get(id) !== JSON.stringify(row)) throw new Error(changed)
      row.note = title
    })
  }

  async remove(id: string): Promise<FileFavorite[]> {
    return this.update((rows: FileFavorite[]) => {
      const index = rows.findIndex((item: FileFavorite) => item.id === id)
      if (index < 0 || this.known.get(id) !== JSON.stringify(rows[index])) throw new Error(changed)
      rows.splice(index, 1)
    })
  }

  find(rows: FileFavorite[], path: DriveFile[], file: DriveFile): FileFavorite | undefined {
    if (!this.valid()) return undefined
    return rows.find((row: FileFavorite) => sameLocation(row, path, file) && this.known.get(row.id) === JSON.stringify(row))
  }

  locate(saved: FileFavorite, files: DriveFile[]): DriveFile | undefined {
    if (!this.valid() || this.known.get(saved.id) !== JSON.stringify(saved)) return undefined
    const matches = files.filter((file: DriveFile) => file.id === saved.file.id && file.spaceId === saved.file.spaceId)
    if (matches.length !== 1) return undefined
    const fresh = matches[0]
    if (fresh.readOnly || fresh.space || fresh.folder !== saved.file.folder || fresh.name !== saved.file.name) return undefined
    if (!fresh.folder && (fresh.bytes !== saved.file.bytes ||
      (saved.file.modified && fresh.modified && saved.file.modified !== fresh.modified))) return undefined
    return fresh
  }
}
