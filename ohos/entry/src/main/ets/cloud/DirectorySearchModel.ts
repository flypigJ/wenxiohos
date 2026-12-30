// Categories and filename handling follow lib/domain/cloud_search_options.dart
// and lib/domain/file_types.dart.
import { filePreviewCategory } from '../media/MediaFormat'
import { DriveFile, fileKey } from './Files'

export const directoryTypes: string[] = ['全部', '视频', '文档', '图片', '音频', '压缩包', '文件夹', '其他']

export interface DirectoryGroup {
  path: DriveFile[]
  relative: string
  parent: string
  files: DriveFile[]
}

export interface DirectoryHit {
  file: DriveFile
  path: DriveFile[]
  location: string
}

// Save and download are separate grants. A no-download share may still be
// saved to the signed-in user's own drive.
export function restorableHit(path: DriveFile[], files: DriveFile[]): boolean {
  return files.length > 0 && path.concat(files).every((file: DriveFile) =>
    !!file.id && !file.restoreBlocked && !file.readOnly && !file.space)
}

// Scope keys to the whole breadcrumb, never a translated label. Some
// providers reuse an ID for a file and folder or across storage spaces.
function searchKey(file: DriveFile): string {
  return JSON.stringify([file.spaceId ?? '', fileKey(file)])
}

function selectionPath(path: DriveFile[]): string {
  if (path.length > 64) throw new Error('目录层级过多')
  const seen = new Set<string>()
  let key = ''
  for (const dir of path) {
    const next = searchKey(dir)
    if (!dir.folder || !dir.id || seen.has(next)) throw new Error('目录已变化，请重新搜索')
    seen.add(next)
    key += next
  }
  return key
}

export function directorySelection(hits: DirectoryHit[]): DirectoryGroup[] {
  const folders = new Set<string>()
  const files = new Map<string, DriveFile>()
  const paths = new Map<DriveFile[], string>()
  const groups = new Map<string, DirectoryGroup>()
  for (const hit of hits) {
    if (!paths.has(hit.path)) paths.set(hit.path, selectionPath(hit.path))
    if (hit.file.folder) folders.add(paths.get(hit.path)! + searchKey(hit.file))
  }
  for (const hit of hits) {
    const row = hit.file
    const parent = paths.get(hit.path)!
    let covered = false
    let prefix = ''
    for (const dir of hit.path) {
      prefix += searchKey(dir)
      if (folders.has(prefix)) { covered = true; break }
    }
    if (covered) continue
    if (!row.id || row.space || (row.folder && hit.path.some((dir: DriveFile) => searchKey(dir) === searchKey(row)))) {
      throw new Error('请选择有效文件或文件夹')
    }
    const key = parent + searchKey(row)
    const other = files.get(key)
    if (other) {
      if (other.name !== row.name || other.bytes !== row.bytes || other.modified !== row.modified ||
        other.contentRevision !== row.contentRevision || other.md5 !== row.md5 || other.grant !== row.grant ||
        other.listedParent !== row.listedParent || other.listedVersion !== row.listedVersion ||
        other.downloadBlocked !== row.downloadBlocked || other.restoreBlocked !== row.restoreBlocked ||
        other.readOnly !== row.readOnly) throw new Error('文件已变化，请重新搜索')
      continue
    }
    files.set(key, row)
    let group = groups.get(parent)
    if (!group) {
      group = { path: hit.path.slice(), parent: hit.path.length ? hit.path[hit.path.length - 1].id : '0',
        relative: hit.location, files: [] }
      groups.set(parent, group)
    }
    group.files.push(row)
  }
  return Array.from(groups.values())
}

// Search results may be several navigation steps old. Reissue grants from
// the selected root and reject any replaced parent before reading its child.
export async function refreshSearchGroup(platform: string, group: DirectoryGroup, personal: boolean,
  list: (parent: string, path: DriveFile[]) => Promise<DriveFile[]>, current: () => boolean,
  inspecting: boolean = false, changed: string = '搜索结果已变化，请重新搜索'): Promise<DirectoryGroup> {
  const path: DriveFile[] = []
  let parent = personal ? (group.path[0]?.space ? '@spaces' : '0') : ''
  const read = async (): Promise<Map<string, DriveFile>> => {
    if (!current()) throw new Error('已停止')
    const rows = await list(parent, path.slice())
    if (!current()) throw new Error('已停止')
    const entries = new Map<string, DriveFile>()
    for (const row of rows) {
      const key = searchKey(row)
      if (entries.has(key)) throw new Error(changed)
      entries.set(key, row)
    }
    return entries
  }
  const match = (file: DriveFile, entries: Map<string, DriveFile>, target: boolean = false): DriveFile => {
    const row = entries.get(searchKey(file))
    if (!row || row.name !== file.name || !!row.space !== !!file.space || !!row.readOnly !== !!file.readOnly ||
      (!inspecting && (row.downloadBlocked || (!personal && row.restoreBlocked && !file.restoreBlocked))) ||
      (platform === 'baidu' && (personal || file.folder) && (!file.grant || row.grant !== file.grant)) ||
      // A selected folder must still match the displayed row before a
      // reader is adopted. Ancestors may have changed unrelated siblings.
      (file.listedParent !== undefined && row.listedParent !== file.listedParent) ||
      ((target || !file.folder) && (row.bytes !== file.bytes || row.modified !== file.modified || row.md5 !== file.md5 ||
        row.listedVersion !== file.listedVersion ||
        row.contentRevision !== file.contentRevision || (file.exactBytes !== false && row.exactBytes === false)))) {
      throw new Error(changed)
    }
    return row
  }
  for (const expected of group.path) {
    const folder = match(expected, await read())
    path.push(folder)
    parent = folder.id
  }
  const rows = await read()
  const files = group.files.map((file: DriveFile) => match(file, rows, true))
  return { path, files, parent, relative: group.relative }
}

export interface DirectoryIssue {
  location: string
  reason: string
}

export interface DirectoryProgress {
  issues: DirectoryIssue[]
  issueCount: number
  groups: DirectoryGroup[]
  scanned: number
  directories: number
  skipped: number
  partial: boolean
  matches: number
}

function category(file: DriveFile): string {
  if (file.folder) return '文件夹'
  const type = filePreviewCategory(file.name)
  if (type === 'video') return '视频'
  if (type === 'image') return '图片'
  if (type === 'audio') return '音频'
  if (type === 'document') return '文档'
  const name = file.name.toLowerCase()
  const ext = name.slice(name.lastIndexOf('.') + 1)
  if (ext === 'epub') return '文档'
  if (['zip', 'rar', '7z', 'gz', 'tar', 'iso'].includes(ext)) return '压缩包'
  return '其他'
}

export function matchesDirectory(file: DriveFile, keyword: string, type: string = '全部'): boolean {
  return (type === '全部' || category(file) === type) && file.name.toLowerCase().includes(keyword.trim().toLowerCase())
}

// Personal-drive history stays in the encrypted account store. Public resource
// search and share sessions never receive that storage handle or its terms.
export interface DirectoryStorage {
  valid: () => boolean
  records: (next?: string) => Promise<string>
}

// Keep the same traversal root as DirectorySearch.start. A family, album or
// drive selector at the head of the path is itself the "all files" root.
function historyRoot(space: string, path: DriveFile[], all: boolean): string {
  if (!space || path.length > 64) return ''
  const physical = space.startsWith('@ctfile:') ? space.slice(8) : space
  const ids: string[] = []
  for (let i = 0; i < path.length; i++) {
    const dir = path[i]
    if (!dir.folder || !dir.id || dir.id.length > 4096 || (dir.spaceId ?? '0') !== physical ||
      (dir.space && (i !== 0 || dir.id !== space)) || /[\u0000-\u001f\u007f]/.test(dir.id)) return ''
    if (!dir.space && !all) ids.push(dir.id)
  }
  return JSON.stringify([space, ids])
}

export class DirectoryHistory {
  private enabled: boolean = false
  private terms: string[] = []
  private current?: () => boolean
  private scope: string = ''
  private space: string = ''
  private root: string = ''
  private storage?: DirectoryStorage
  private resolve?: (root: string) => DirectoryStorage | undefined
  private local: boolean = false
  private version: number = 0

  bind(current: () => boolean): void {
    this.version++
    this.storage = undefined
    this.resolve = undefined
    this.root = ''
    this.setEnabled(false)
    this.current = current
    this.scope = ''
  }

  // An exiting finder can still deliver menu callbacks. Retire its handle
  // instead of rebinding it to another account, space or personal/share mode.
  forScope(platform: string, personal: boolean, space: string, current: () => boolean,
    resolve?: (root: string) => DirectoryStorage | undefined): DirectoryHistory {
    const key = JSON.stringify([platform, personal ? 'personal' : 'share', personal ? space : '', !!resolve])
    if (key === this.scope && this.current?.() && current()) return this
    this.bind(() => false)
    const next = new DirectoryHistory()
    next.bind(current)
    next.scope = key
    next.space = space
    if (personal && space) next.resolve = resolve
    return next
  }

  async open(path: DriveFile[], all: boolean): Promise<void> {
    if (!this.resolve || !this.current?.()) return
    const root = historyRoot(this.space, path, all)
    if (root === this.root && this.enabled && !this.local) return
    const version = ++this.version
    this.setEnabled(false)
    this.root = root
    this.storage = undefined
    if (!root) return
    const storage = this.resolve(root)
    if (!storage) return
    const saved = await storage.records()
    if (version !== this.version || !this.current() || !storage.valid()) return
    this.storage = storage
    if (!saved) return
    const items: string[] = JSON.parse(saved) as string[]
    if (!Array.isArray(items) || items.length > 12 || items.some((value: string) =>
      typeof value !== 'string' || !value.trim() || value.length > 120 || /[\u0000-\u001f\u007f]/.test(value))) {
      throw new Error('无法读取搜索记录')
    }
    this.local = true
    this.enabled = true
    this.terms = items
  }

  canSave(): boolean {
    return !!this.current?.() && !!this.storage?.valid()
  }

  mode(): string {
    return this.isEnabled() ? (this.local ? '保存在本机' : '仅本次') : '关闭'
  }

  async choose(mode: string): Promise<void> {
    if (!['关闭', '仅本次', '保存在本机'].includes(mode) || mode === this.mode() ||
      (this.current && !this.current())) return
    const local = mode === '保存在本机'
    const storage = this.storage
    if (local || this.local) {
      if (!storage || !this.canSave()) return
      const version = ++this.version
      // Stop immediately, including for a finder reopened before the write
      // completes. Never migrate session-only terms when opting in.
      this.setEnabled(false)
      try { await storage.records(local ? '[]' : '') }
      catch {
        if (version === this.version) this.storage = undefined
        throw new Error('无法确认搜索记录设置')
      }
      if (version !== this.version || !this.canSave()) return
    }
    this.clear()
    this.setEnabled(mode === '仅本次' || local)
    this.local = local
  }

  async save(): Promise<void> {
    if (this.local && this.canSave()) await this.storage?.records(JSON.stringify(this.terms))
  }

  isEnabled(): boolean {
    if (this.current && !this.current() || this.local && !this.storage?.valid()) this.setEnabled(false)
    return this.enabled
  }

  setEnabled(on: boolean): void {
    this.enabled = on && (!this.current || this.current())
    if (!this.enabled) {
      this.local = false
      this.clear()
    }
  }

  list(): string[] {
    return this.isEnabled() ? this.terms.slice() : []
  }

  add(keyword: string): void {
    const term = keyword.trim()
    if (!this.isEnabled() || !term || term.length > 120 || /[\u0000-\u001f\u007f]/.test(term)) return
    this.remove(term)
    this.terms = [term].concat(this.terms).slice(0, 12)
  }

  remove(keyword: string): void {
    const key = keyword.trim().toLowerCase()
    this.terms = this.terms.filter((value: string) => value.toLowerCase() !== key)
  }

  clear(): void {
    this.terms = []
  }
}
