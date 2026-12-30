import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { AccountStore, FavoriteScope } from './AccountStore'
import { DriveFile, filterFiles } from './Files'
import { namePinyin } from './NameTransliterator'

export interface FileFavorite {
  id: string
  path: DriveFile[]
  parent: string
  file: DriveFile
  note: string
  createdAt: number
  identities?: string[]
  folderId?: string
  pinned?: boolean
  lastOpenedAt?: number
}

export interface FavoriteFolder {
  id: string
  name: string
}

export type FavoriteSort = 'manual' | 'newest' | 'recent' | 'name'

export interface FavoriteChange {
  kind: 'add' | 'edit' | 'remove' | 'pin' | 'sort' | 'reorder' | 'create' | 'rename' | 'delete'
  id?: string
  name?: string
  folderId?: string
  pinned?: boolean
  sort?: FavoriteSort
  ids?: string[]
}

interface FavoriteData {
  version: number
  folders: FavoriteFolder[]
  sort: FavoriteSort
  rows: FileFavorite[]
}

export interface FavoriteLanding {
  path: DriveFile[]
  files: DriveFile[]
  focus?: DriveFile
}

const moved = '原文件已移动或变化，请重新收藏'

// A Baidu pathname can be reused. Never persist a live transfer grant.
function baiduIdentity(file: DriveFile): string {
  if (!file.grant || !/^[1-9]\d{0,31}$/.test(file.grant)) throw new Error(moved)
  const digest = hash.createHash('sha256')
  const identity = JSON.stringify([file.id, file.folder, file.grant])
  digest.update(new util.TextEncoder().encodeInto(identity).buffer as ArrayBuffer)
  return digest.digest().toLowerCase()
}

const changed = '收藏已失效，请重新打开网盘'
const invalid = '此项目无法收藏'
const savedFields = ['version', 'folders', 'sort', 'rows', 'id', 'path', 'file', 'note', 'createdAt', 'name',
  'folder', 'bytes', 'modified', 'space', 'spaceId', 'identities', 'folderId', 'pinned', 'lastOpenedAt']
const favoriteId = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const sorts: FavoriteSort[] = ['manual', 'newest', 'recent', 'name']

function safeLabel(value: string, limit: number): boolean {
  return typeof value === 'string' && value.length <= limit && !/[\x00-\x1f\x7f\u202a-\u202e]/.test(value) &&
    !/(?:[a-z][a-z0-9+.-]*:\/\/|https?%3a%2f%2f|bearer\s+|(?:cookie|authorization|bduss|__puus?|access_token|password|grant|token)\s*[:=])/i.test(value)
}

function noteOf(value: string): string {
  if (!safeLabel(value, 80)) throw new Error('备注最多 80 字，请勿填写链接或登录信息')
  return value.trim()
}

function folderName(value: string, folders: FavoriteFolder[], id: string = ''): string {
  if (!safeLabel(value, 80) || !value.trim()) throw new Error('分类名称需为 1 至 80 字，请勿填写链接或登录信息')
  const name = value.trim()
  if (folders.some((folder: FavoriteFolder) => folder.id !== id && folder.name.toLowerCase() === name.toLowerCase())) {
    throw new Error('已有同名分类')
  }
  return name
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
  if (typeof id !== 'string' || !favoriteId.test(id) ||
    !Array.isArray(path) || path.length > 64 || !Number.isSafeInteger(created) || created <= 0) throw new Error(invalid)
  const target = node(platform, file, false)
  const seen = new Set<string>(platform === 'pan123' && !target.folder ? [] : [target.id])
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

function unpackFavorites(platform: string, value: string): FavoriteData {
  try {
    // Legacy shelves were arrays. Do not rewrite them until a successful edit.
    const parsed = JSON.parse(value) as FileFavorite[] | FavoriteData
    const book: FavoriteData = Array.isArray(parsed) ?
      { version: 1, rows: parsed as FileFavorite[], sort: 'manual', folders: [] } : parsed as FavoriteData
    if (book.version !== 1 || !sorts.includes(book.sort) || !Array.isArray(book.rows) || book.rows.length > 300 ||
      !Array.isArray(book.folders) || book.folders.length > 200) throw new Error(invalid)
    const folders: FavoriteFolder[] = []
    const folderIds = new Set<string>()
    for (const folder of book.folders) {
      if (typeof folder.id !== 'string' || !favoriteId.test(folder.id) || folderIds.has(folder.id)) throw new Error(invalid)
      folders.push({ id: folder.id, name: folderName(folder.name, folders) })
      folderIds.add(folder.id)
    }
    const ids = new Set<string>()
    const rows = book.rows.map((row: FileFavorite) => {
      if (ids.has(row.id)) throw new Error(invalid)
      ids.add(row.id)
      const saved = bookmark(platform, row.id, row.path, row.file, row.note, row.createdAt)
      if (row.identities !== undefined) {
        if (platform !== 'baidu' || !Array.isArray(row.identities) || row.identities.length !== saved.path.length + 1 ||
          row.identities.some((value: string) => typeof value !== 'string' || !/^[a-f0-9]{64}$/.test(value))) throw new Error(invalid)
        saved.identities = row.identities.slice()
      }
      if (row.folderId !== undefined && row.folderId !== '') {
        if (!folderIds.has(row.folderId)) throw new Error(invalid)
        saved.folderId = row.folderId
      }
      if (row.pinned !== undefined && typeof row.pinned !== 'boolean') throw new Error(invalid)
      if (row.pinned) saved.pinned = true
      if (row.lastOpenedAt !== undefined) {
        if (!Number.isSafeInteger(row.lastOpenedAt) || row.lastOpenedAt < 0) throw new Error(invalid)
        saved.lastOpenedAt = row.lastOpenedAt
      }
      return saved
    })
    return { version: 1, rows, sort: book.sort, folders }
  } catch {
    throw new Error('无法读取本机文件收藏')
  }
}

// The stored row sequence is the manual order. Stable sorting retains it as
// the tie breaker in all other views, including equal titles or timestamps.
function orderedFavorites(book: FavoriteData): FileFavorite[] {
  let rows = book.rows.slice()
  if (book.sort === 'name') {
    const names = rows.map((row: FileFavorite): DriveFile => {
      return { id: row.id, name: row.note || row.file.name, folder: false, bytes: 0, download: '' }
    })
    const byId = new Map<string, FileFavorite>()
    for (const row of rows) byId.set(row.id, row)
    rows = filterFiles(names, '', '名称', false, namePinyin).map((file: DriveFile) => byId.get(file.id) as FileFavorite)
  } else if (book.sort === 'newest') {
    rows.sort((a: FileFavorite, b: FileFavorite) => b.createdAt - a.createdAt)
  } else if (book.sort === 'recent') {
    rows.sort((a: FileFavorite, b: FileFavorite) => (b.lastOpenedAt ?? 0) - (a.lastOpenedAt ?? 0))
  }
  return rows.filter((row: FileFavorite) => !!row.pinned).concat(rows.filter((row: FileFavorite) => !row.pinned))
}

export function visibleFavorites(rows: FileFavorite[], folders: FavoriteFolder[], filter: string, query: string,
  drive: string): FileFavorite[] {
  const word = query.trim().toLowerCase()
  const names = new Map<string, string>()
  if (word) for (const folder of folders) names.set(folder.id, folder.name)
  return rows.filter((row: FileFavorite) => {
    if (filter !== '*' && (row.folderId ?? '') !== filter) return false
    if (!word) return true
    const path = drive + row.path.map((item: DriveFile) => ' / ' + item.name).join('')
    return [row.file.name, row.note, path, names.get(row.folderId ?? '') ?? '未分类'].join('\n').toLowerCase().includes(word)
  })
}

export function moveFavorite(rows: FileFavorite[], from: number, to: number): FileFavorite[] {
  const result = rows.slice()
  if (!Number.isInteger(from) || !Number.isInteger(to) || !rows[from] || !rows[to]) return result
  const pins = rows.filter((row: FileFavorite) => !!row.pinned).length
  const target = rows[from].pinned ? Math.min(to, pins - 1) : Math.max(to, pins)
  result.splice(from, 1)
  result.splice(target, 0, rows[from])
  return result
}

function sameLocation(saved: FileFavorite, path: DriveFile[], file: DriveFile): boolean {
  return !file.readOnly && !file.space && saved.file.folder === file.folder && saved.file.id === file.id &&
    saved.file.spaceId === file.spaceId && saved.path.length === path.length &&
    path.every((p: DriveFile, i: number) => p.folder && !p.readOnly && p.id === saved.path[i].id &&
      p.spaceId === saved.path[i].spaceId && !!p.space === !!saved.path[i].space)
}

function assignFolder(book: FavoriteData, row: FileFavorite, id: string): void {
  if (id !== '' && !book.folders.some((folder: FavoriteFolder) => folder.id === id)) {
    throw new Error('分类已删除，请重新选择')
  }
  row.folderId = id || undefined
}

function placeFirst(rows: FileFavorite[], row: FileFavorite): void {
  const index = row.pinned ? 0 : rows.findIndex((item: FileFavorite) => !item.pinned)
  rows.splice(index < 0 ? rows.length : index, 0, row)
}

// A filtered drag replaces only the visible slots in the current ordering.
// Hidden rows stay in place and pins cannot cross the group boundary.
function reorder(book: FavoriteData, ids: string[]): void {
  const selected = new Set<string>(ids)
  if (ids.length < 2 || selected.size !== ids.length) throw new Error(changed)
  const rows = orderedFavorites(book)
  const byId = new Map<string, FileFavorite>()
  for (const row of rows) byId.set(row.id, row)
  let index = 0
  book.rows = rows.map((row: FileFavorite) => {
    if (!selected.has(row.id)) return row
    const replacement = byId.get(ids[index++])
    if (!replacement || !!replacement.pinned !== !!row.pinned) throw new Error(changed)
    return replacement
  })
  if (index !== ids.length) throw new Error(changed)
  book.sort = 'manual'
}

export class FileFavorites {
  private platform: string
  private scope: FavoriteScope
  private known: Map<string, string> = new Map()
  private snapshot?: string
  private categories: FavoriteFolder[] = []
  private ordering: FavoriteSort = 'manual'

  private constructor(platform: string, scope: FavoriteScope) {
    this.platform = platform
    this.scope = scope
  }

  static bind(platform: string): FileFavorites | undefined {
    const scope = AccountStore.favorites(platform)
    return scope ? new FileFavorites(platform, scope) : undefined
  }

  valid(): boolean { return this.scope.valid() }

  folders(): FavoriteFolder[] {
    return this.valid() ? this.categories.map((folder: FavoriteFolder): FavoriteFolder => {
      return { id: folder.id, name: folder.name }
    }) : []
  }

  sort(): FavoriteSort { return this.valid() ? this.ordering : 'manual' }

  private async update(change?: (book: FavoriteData) => void, checkSnapshot: boolean = false): Promise<FileFavorite[]> {
    if (!this.valid()) throw new Error(changed)
    const data = change ? await this.scope.records((value: string) => {
      if (checkSnapshot && (this.snapshot ?? '[]') !== value) throw new Error(changed)
      const book = unpackFavorites(this.platform, value)
      change(book)
      if (book.rows.length > 300) throw new Error('收藏过多，请移除部分项目')
      return JSON.stringify(book, savedFields)
    }) : await this.scope.records()
    if (!this.valid()) throw new Error(changed)
    const book = unpackFavorites(this.platform, data)
    const rows = orderedFavorites(book)
    this.snapshot = data
    this.categories = book.folders
    this.ordering = book.sort
    this.known.clear()
    for (const row of rows) this.known.set(row.id, JSON.stringify(row))
    return rows
  }

  list(): Promise<FileFavorite[]> { return this.update() }

  async save(path: DriveFile[], file: DriveFile, note: string = '', folderId?: string): Promise<FileFavorite[]> {
    const next = bookmark(this.platform, util.generateRandomUUID(true), path, file, note, Date.now())
    if (this.platform === 'baidu') next.identities = path.concat([file]).map((item: DriveFile) => baiduIdentity(item))
    return this.update((book: FavoriteData) => {
      const rows = book.rows
      const old = rows.findIndex((saved: FileFavorite) => sameLocation(saved, next.path, next.file))
      if (old >= 0) {
        next.id = rows[old].id
        next.createdAt = rows[old].createdAt
        if (!next.note) next.note = rows[old].note
        next.pinned = rows[old].pinned
        next.lastOpenedAt = rows[old].lastOpenedAt
        next.folderId = rows[old].folderId
      }
      if (folderId !== undefined) assignFolder(book, next, folderId)
      if (old >= 0) rows[old] = next
      else placeFirst(rows, next)
    })
  }

  async rename(id: string, note: string): Promise<FileFavorite[]> {
    return this.organize({ kind: 'edit', id, name: note })
  }

  async remove(id: string): Promise<FileFavorite[]> {
    return this.organize({ kind: 'remove', id })
  }

  async organize(operation: FavoriteChange): Promise<FileFavorite[]> {
    return this.update((book: FavoriteData) => {
      const folders = book.folders
      const rows = book.rows
      const id = operation.id ?? ''
      if (operation.kind === 'create') {
        if (folders.length >= 200) throw new Error('最多可新建 200 个分类')
        folders.push({ id: util.generateRandomUUID(true), name: folderName(operation.name ?? '', folders) })
      } else if (operation.kind === 'rename' || operation.kind === 'delete') {
        const pos = folders.findIndex((folder: FavoriteFolder) => folder.id === id)
        if (pos < 0) throw new Error('分类已删除')
        if (operation.kind === 'rename') folders[pos].name = folderName(operation.name ?? '', folders, id)
        else {
          folders.splice(pos, 1)
          for (const row of rows) if (row.folderId === id) row.folderId = undefined
        }
      } else if (operation.kind === 'sort') {
        if (!operation.sort || !sorts.includes(operation.sort)) throw new Error(changed)
        book.sort = operation.sort
      } else if (operation.kind === 'reorder') {
        reorder(book, operation.ids ?? [])
      } else {
        const index = rows.findIndex((row: FileFavorite) => row.id === id)
        if (index < 0) throw new Error(changed)
        const row = rows[index]
        if (operation.kind === 'remove') rows.splice(index, 1)
        else if (operation.kind === 'edit') {
          if (operation.name !== undefined) row.note = noteOf(operation.name)
          if (operation.folderId !== undefined) assignFolder(book, row, operation.folderId)
        } else if (operation.kind === 'pin' && typeof operation.pinned === 'boolean') {
          if (!!row.pinned === operation.pinned) return
          row.pinned = operation.pinned
          rows.splice(index, 1)
          placeFirst(rows, row)
        } else throw new Error(changed)
      }
    }, true)
  }

  async opened(id: string): Promise<FileFavorite[]> {
    return this.update((book: FavoriteData) => {
      const target = book.rows.find((row: FileFavorite) => row.id === id)
      if (!target || this.known.get(id) !== JSON.stringify(target)) throw new Error(changed)
      let now = Date.now()
      for (const row of book.rows) now = Math.max(now, (row.lastOpenedAt ?? 0) + 1)
      if (!Number.isSafeInteger(now)) throw new Error(changed)
      target.lastOpenedAt = now
    })
  }

  find(rows: FileFavorite[], path: DriveFile[], file: DriveFile): FileFavorite | undefined {
    if (!this.valid()) return undefined
    return rows.find((row: FileFavorite) => sameLocation(row, path, file) && this.known.get(row.id) === JSON.stringify(row))
  }

  locate(saved: FileFavorite, files: DriveFile[]): DriveFile | undefined {
    if (!this.valid() || this.known.get(saved.id) !== JSON.stringify(saved)) return undefined
    const matches = files.filter((file: DriveFile) => file.id === saved.file.id && file.folder === saved.file.folder &&
      file.spaceId === saved.file.spaceId)
    if (matches.length !== 1) return undefined
    const fresh = matches[0]
    if (fresh.readOnly || fresh.space || fresh.folder !== saved.file.folder || fresh.name !== saved.file.name) return undefined
    if (!fresh.folder && (fresh.bytes !== saved.file.bytes ||
      (saved.file.modified && fresh.modified && saved.file.modified !== fresh.modified))) return undefined
    if (saved.identities && saved.identities[saved.path.length] !== baiduIdentity(fresh)) return undefined
    return fresh
  }

  async open(saved: FileFavorite, list: (parent: string) => Promise<DriveFile[]>,
    current: () => boolean): Promise<FavoriteLanding> {
    const check = (): void => {
      if (!current() || !this.valid() || this.known.get(saved.id) !== JSON.stringify(saved)) throw new Error(changed)
    }
    check()
    // Rebuild all live ancestors. In particular, writes need each Baidu
    // folder's current fs_id, which cannot be derived from a saved pathname.
    const path: DriveFile[] = []
    let parent = saved.path[0]?.space ? '@spaces' : '0'
    for (let i = 0; i < saved.path.length; i++) {
      const expected = saved.path[i]
      const children = await list(parent)
      check()
      const matches = children.filter((row: DriveFile) => row.folder && row.id === expected.id &&
        row.spaceId === expected.spaceId && !!row.space === !!expected.space)
      if (matches.length !== 1 || matches[0].readOnly || matches[0].name !== expected.name) throw new Error(moved)
      const actual = matches[0]
      if (this.platform === 'baidu') {
        const identity = baiduIdentity(actual)
        if (saved.identities && saved.identities[i] !== identity) throw new Error(moved)
      }
      path.push(actual)
      parent = actual.id
    }
    const files = await list(parent)
    check()
    const focus = this.locate(saved, files)
    if (!focus) throw new Error(moved)
    // Legacy Baidu bookmarks have no stable ID. Reveal the live entry
    // without automatically entering a possibly replaced folder.
    if (!focus.folder || (this.platform === 'baidu' && !saved.identities)) return { path, files, focus }
    const children = await list(focus.id)
    check()
    return { path: path.concat([focus]), files: children }
  }
}
