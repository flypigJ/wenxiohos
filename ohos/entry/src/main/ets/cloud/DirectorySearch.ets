// One explicit submission, one account/share, no file operations. The adapters
// own provider pagination. Bound the combined tree separately as in cloud_search.dart.
import { AccountStore } from './AccountStore'
import { DriveLogin } from './DriveLogin'
import { directoryTypes, DirectoryGroup, DirectoryProgress, matchesDirectory } from './DirectorySearchModel'
import { DriveFile, fileKey } from './Files'
import { Personal } from './Personal'
import { ShareSession } from './ShareSession'

const MAX_DIRECTORIES = 2000
const MAX_ENTRIES = 50000
const MAX_RESULTS = 5000
const MAX_DEPTH = 64
const STOPPED = '搜索已停止'
const CHANGED = '登录状态已变更，请重新打开网盘'
const SPACE_CHANGED = '存储空间已变化，请重新选择空间'
const CACHE_MS = 45000
const CACHE_DIRECTORIES = 128
const CACHE_ROWS = 20000

function parentId(path: DriveFile[], root: string): string {
  return path.length ? path[path.length - 1].id : root
}

function usable(row: DriveFile): boolean {
  return !!row && typeof row.id === 'string' && !!row.id && !/(^|[\/\\])\.\.?([\/\\]|$)/.test(row.id) &&
    row.id.length <= 4096 && !/[\x00-\x1f\x7f]/.test(row.id) && typeof row.name === 'string' &&
    row.name.length <= 4096 && !!row.name.trim()
}

interface CachedDirectory {
  time: number
  rows: DriveFile[]
}

// Only opaque personal drive IDs are suitable cache keys. Reject the entire
// listing if a row needs a grant or another value we cannot safely reproduce.
function stableId(id: string): boolean {
  return typeof id === 'string' && /^[a-zA-Z0-9_.@:-]{1,256}$/.test(id)
}

function cacheable(row: DriveFile): boolean {
  return usable(row) && stableId(row.id) && (!row.spaceId || stableId(row.spaceId)) &&
    !row.download && !row.grant && !row.contentRevision && (!row.md5 || /^[a-f0-9]{32}$/i.test(row.md5)) &&
    row.name.length <= 512 && !/[:\/\\]/.test(row.name)
}

// Never retain the original row, a thumbnail URL or a provider-specific field.
function fileMetadata(row: DriveFile): DriveFile {
  return { id: row.id, name: row.name, folder: row.folder, bytes: row.bytes, exactBytes: row.exactBytes,
    modified: row.modified, md5: row.md5, space: row.space, spaceId: row.spaceId, readOnly: row.readOnly,
    download: '', downloadBlocked: row.downloadBlocked, restoreBlocked: row.restoreBlocked }
}

// One finder owns this cache. Search output is still a snapshot: opening,
// downloading and copying all re-read the selected entry through the provider.
export class DirectoryCache {
  private pages: Map<string, CachedDirectory> = new Map<string, CachedDirectory>()
  private count: number = 0
  private viewport: number = Date.now()
  private current: () => boolean
  private scope: string = ''
  readonly platform: string
  readonly storesPages: boolean

  constructor(platform: string, storesPages: boolean = true) {
    this.platform = platform
    this.storesPages = storesPages
    this.current = AccountStore.watching(platform)
  }

  clear(): void {
    this.pages.clear()
    this.count = 0
    this.viewport = -1
    this.scope = ''
  }

  valid(): boolean {
    if (this.current()) return true
    this.clear()
    return false
  }

  begin(stack: DriveFile[], items: DriveFile[], all: boolean): boolean {
    if (!this.valid()) throw new Error(CHANGED)
    if (!this.storesPages) return false
    const space = stack[0]?.spaceId ?? items[0]?.spaceId ?? ''
    if ((space && !stableId(space)) || stack.some((folder: DriveFile) =>
      !stableId(folder.id) || !!folder.grant || !!folder.download || !!folder.contentRevision)) {
      this.clear()
      return false
    }
    const key = JSON.stringify([space, all, stack.map((folder: DriveFile) => folder.id)])
    if (this.scope && key !== this.scope) this.clear()
    this.scope = key
    return true
  }

  retireViewport(): void {
    this.viewport = -1
  }

  useViewport(): boolean {
    if (!this.valid() || this.viewport < 0) return false
    const age = Date.now() - this.viewport
    if (age < 0 || age >= CACHE_MS) this.retireViewport()
    return this.viewport >= 0
  }

  read(parent: string): DriveFile[] | undefined {
    if (!this.valid()) return undefined
    const page = this.pages.get(parent)
    if (!page) return undefined
    this.pages.delete(parent)
    const age = Date.now() - page.time
    if (age < 0 || age >= CACHE_MS) {
      this.count -= page.rows.length
      return undefined
    }
    this.pages.set(parent, page)
    return page.rows.map(fileMetadata)
  }

  remember(parent: string, rows: DriveFile[]): void {
    if (!this.storesPages || !this.valid() || !stableId(parent)) return
    this.drop(parent)
    if (rows.length > CACHE_ROWS || !rows.every(cacheable)) return
    while (this.pages.size >= CACHE_DIRECTORIES || this.count + rows.length > CACHE_ROWS) {
      this.drop(Array.from(this.pages.keys())[0])
    }
    this.pages.set(parent, { time: Date.now(), rows: rows.map(fileMetadata) })
    this.count += rows.length
  }

  private drop(parent: string): void {
    const page = this.pages.get(parent)
    if (!page) return
    this.pages.delete(parent)
    this.count -= page.rows.length
  }
}

function snapshot(progress: DirectoryProgress): DirectoryProgress {
  return { groups: progress.groups.slice(), scanned: progress.scanned, directories: progress.directories,
    skipped: progress.skipped, partial: progress.partial, matches: progress.matches }
}

export class DirectorySearch {
  private owner?: Personal
  private isolated?: Personal
  private isolate: boolean
  private source?: ShareSession
  private cache?: DirectoryCache
  private reader?: ShareSession
  private current: () => boolean
  private stopped: boolean = false
  private started: boolean = false
  private abortRead?: () => void

  constructor(platform: string, owner?: Personal, share?: ShareSession, cache?: DirectoryCache) {
    this.owner = owner
    this.isolate = platform === 'weiyun'
    this.source = share
    this.current = AccountStore.watching(platform)
    if (cache?.platform === platform) this.cache = cache
  }

  valid(): boolean {
    return !this.stopped && (!this.cache || this.cache.valid()) && this.current()
  }

  cancel(): void {
    this.stopped = true
    this.abortRead?.()
    this.reader?.cancel()
    this.reader = undefined
    this.isolated?.close()
    this.isolated = undefined
  }

  private check(): void {
    if (this.stopped) throw new Error(STOPPED)
    if (!this.valid()) throw new Error(CHANGED)
  }

  private async children(parent: string): Promise<DriveFile[]> {
    this.check()
    const drive = this.isolated ?? this.owner
    const reading = drive ? drive.list(parent) : this.reader!.list(parent)
    try {
      return await new Promise<DriveFile[]>((resolve, reject) => {
        this.abortRead = () => { reject(new Error(STOPPED)) }
        reading.then((rows: DriveFile[]) => resolve(rows), (error: Error) => reject(error))
      })
    } finally { this.abortRead = undefined }
  }

  async start(stack: DriveFile[], items: DriveFile[], keyword: string, type: string = '全部',
    onProgress?: (progress: DirectoryProgress) => void, all: boolean = false,
    localOnly: boolean = false): Promise<DirectoryProgress> {
    this.check()
    if (this.started || !!this.owner === !!this.source) throw new Error('请重新发起搜索')
    this.started = true
    const term = keyword.trim().toLowerCase()
    if (!directoryTypes.includes(type) || term.length > 120 || /[\x00-\x1f\x7f]/.test(term)) {
      throw new Error('请检查关键词和文件类型')
    }
    const state: DirectoryProgress = { groups: [], directories: 0, scanned: 0, matches: 0, skipped: 0, partial: false }
    if (!term && type === '全部' && !localOnly) return state
    const root = this.owner ? '0' : ''
    const fromRoot = !localOnly && all && stack.length > 0
    // A new root traversal can replace the visible folder even when the
    // response carries short-lived metadata that cannot enter the cache.
    if (fromRoot || localOnly) this.cache?.retireViewport()
    // An explicit drive or family space is the session root. Listing "0"
    // instead can enumerate sibling drives or the user's personal files.
    const scope = this.owner && stack[0]?.space ? stack[0] : undefined
    if (scope && (scope.id !== scope.spaceId ||
      stack.some((dir: DriveFile, index: number) => dir.spaceId !== scope.id || (index > 0 && !!dir.space)))) {
      throw new Error(SPACE_CHANGED)
    }
    const first: DriveFile[] = fromRoot ? stack.slice(0, scope ? 1 : 0) : stack.slice()
    const known: Set<string> = new Set<string>(['', '0', '/'])
    for (const folder of first) {
      if (!usable(folder) || !folder.folder || known.has(folder.id)) throw new Error('请重新打开目录')
      known.add(folder.id)
    }
    const queue: DriveFile[][] = [first]
    const cache = this.owner && !this.isolate && this.cache?.begin(stack, items, all) ? this.cache : undefined
    let failures = 0
    let updated = 0
    try {
      // Weiyun caches parent IDs for move and delete. Late replies from a
      // cancelled search must never change the browser's parent mapping.
      if (this.isolate) this.isolated = this.owner?.forkReader()
      this.reader = this.source?.fork()
      for (let cursor = 0; cursor < queue.length; cursor++) {
        this.check()
        if (state.scanned >= MAX_ENTRIES || state.matches >= MAX_RESULTS) { state.partial = true; break }
        const path = queue[cursor]
        const parent = parentId(path, root)
        state.directories++
        let rows: DriveFile[]
        let remember = false
        try {
          const viewport = !localOnly && !cursor && !fromRoot && (!this.cache || this.cache.useViewport())
          const saved = cache?.read(parent)
          rows = saved ?? (viewport ? items : await this.children(parent))
          this.check()
          if (!Array.isArray(rows)) throw new Error('未获取完整目录')
          remember = !!cache && !saved && !viewport
          failures = 0
        } catch (error) {
          this.check()
          const reason = error as Error
          if (DriveLogin.expired(reason) || this.reader?.loginRequired) {
            cache?.clear()
            this.stopped = true
            throw reason
          }
          if (/登录状态已变|账号已变更|账号已切换|已关闭网盘|操作已取消/.test(reason.message)) {
            cache?.clear()
            this.stopped = true
            throw new Error(CHANGED)
          }
          if (!cursor) throw reason
          state.skipped++
          state.partial = true
          failures++
          if (failures >= 5 || /过于频繁|限流|请求受限|请稍后再试|安全验证/.test(reason.message)) break
          continue
        }
        const matches: DriveFile[] = []
        const before = state.scanned
        const seen = new Set<string>()
        for (const file of rows) {
          if (state.scanned >= MAX_ENTRIES || state.matches >= MAX_RESULTS) { state.partial = true; break }
          state.scanned++
          if (state.scanned % 200 === 0) {
            await new Promise<void>((resolve: () => void) => { setTimeout(() => resolve(), 0) })
            this.check()
          }
          if (!usable(file)) { state.partial = true; continue }
          if (scope && (file.space || file.spaceId !== scope.id)) {
            cache?.clear()
            throw new Error(SPACE_CHANGED)
          }
          const key = fileKey(file)
          if (seen.has(key)) continue
          seen.add(key)
          if (file.folder && !localOnly) {
            if (known.has(file.id)) continue
            if (file.downloadBlocked || queue.length >= MAX_DIRECTORIES || path.length - first.length >= MAX_DEPTH) {
              state.partial = true
              state.skipped++
            } else {
              known.add(file.id)
              queue.push(path.concat([file]))
            }
          }
          if (matchesDirectory(file, term, type)) {
            matches.push(file)
            state.matches++
          }
        }
        if (remember && state.scanned - before === rows.length) cache?.remember(parent, rows)
        if (matches.length) {
          const relative = cursor ? path.slice(first.length).map((folder: DriveFile) => folder.name).join(' / ') : fromRoot ? '全部文件' : '当前目录'
          const group: DirectoryGroup = { path: path.slice(), parent, relative, files: matches }
          state.groups.push(group)
        }
        if (onProgress && (!cursor || Date.now() - updated >= 100)) {
          this.check()
          updated = Date.now()
          onProgress(snapshot(state))
        }
      }
      this.check()
      return snapshot(state)
    } finally {
      this.reader?.cancel()
      this.reader = undefined
      this.isolated?.close()
      this.isolated = undefined
      this.source = undefined
      this.owner = undefined
    }
  }
}
