// One explicit submission, one account/share, no file operations. The adapters
// own provider pagination. Bound the combined tree separately as in cloud_search.dart.
import { AccountStore } from './AccountStore'
import { DriveLogin } from './DriveLogin'
import { directoryTypes, DirectoryGroup, DirectoryProgress, DirectoryIssue, matchesDirectory } from './DirectorySearchModel'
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

function personalWopan(row: DriveFile): boolean {
  return !row.space && !row.readOnly && !row.id.startsWith('@') && (!row.spaceId || row.spaceId === '0')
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

function cacheable(row: DriveFile, platform: string, parent: string): boolean {
  if (row.listedParent !== undefined || row.listedVersion !== undefined) {
    if (platform !== 'pan123' || row.listedParent !== parent || !/^\d{1,32}$/.test(parent) ||
      !/^[a-f0-9]{64}$/i.test(row.listedVersion ?? '')) return false
  }
  return usable(row) && stableId(row.id) && (!row.spaceId || stableId(row.spaceId)) &&
    !row.download && !row.grant && !row.contentRevision && (!row.md5 || /^[a-f0-9]{32}$/i.test(row.md5)) &&
    row.name.length <= 512 && !/[:\/\\]/.test(row.name)
}

// Retain the 123 parent and version for revalidation, never the original
// row, thumbnail, download grant or storage metadata.
function fileMetadata(row: DriveFile): DriveFile {
  return { id: row.id, name: row.name, folder: row.folder, bytes: row.bytes, exactBytes: row.exactBytes,
    modified: row.modified, md5: row.md5, space: row.space, spaceId: row.spaceId, readOnly: row.readOnly,
    listedParent: row.listedParent, listedVersion: row.listedVersion,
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
    if (rows.length > CACHE_ROWS || !rows.every((row: DriveFile) => cacheable(row, this.platform, parent))) return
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

// Keep only display names and fixed reasons, never server responses, IDs,
// signed links or grants. Issues are scoped to one active search.
function reportIssue(state: DirectoryProgress, path: DriveFile[], reason: string): void {
  state.partial = true
  state.issueCount++
  if (state.issues.length >= 30) return
  const parts = path.slice(-6).map((folder: DriveFile) => {
    const name = folder.name.replace(/[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/g, '').trim()
    if (!name || /:\/\/|(?:token|sign|pwd|code|pass|key|cookie)=/i.test(name)) return '文件夹'
    return name.length > 80 ? name.slice(0, 79).replace(/[\ud800-\udbff]$/, '') + '…' : name
  })
  const location = (path.length > 6 ? '… / ' : '') + (parts.join(' / ') || '全部文件')
  const issue: DirectoryIssue = { location, reason }
  state.issues.push(issue)
}

function searchLimit(state: DirectoryProgress, path: DriveFile[]): boolean {
  if (state.matches < MAX_RESULTS && state.scanned < MAX_ENTRIES) return false
  reportIssue(state, path, state.matches >= MAX_RESULTS ? '已达到 5000 条结果上限' : '已检查 5 万个项目')
  return true
}

function snapshot(progress: DirectoryProgress): DirectoryProgress {
  return { groups: progress.groups.slice(), issues: progress.issues.slice(), issueCount: progress.issueCount,
    scanned: progress.scanned, directories: progress.directories,
    skipped: progress.skipped, partial: progress.partial, matches: progress.matches }
}

export class DirectorySearch {
  private owner?: Personal
  private isolated?: Personal
  private readonly platform: string
  private source?: ShareSession
  private cache?: DirectoryCache
  private reader?: ShareSession
  private current: () => boolean
  private stopped: boolean = false
  private started: boolean = false
  private abortRead?: () => void

  constructor(platform: string, owner?: Personal, share?: ShareSession, cache?: DirectoryCache) {
    this.owner = owner
    this.platform = platform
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

  // Wopan's scoped keys are issued by one reader. Rebuild the path on
  // the fork before listing its children, never by falling back to "0".
  private async bindWopan(path: DriveFile[]): Promise<void> {
    let parent = '@spaces'
    for (const expected of path) {
      const rows = await this.children(parent)
      this.check()
      const matches = rows.filter((row: DriveFile) => row.folder && row.id === expected.id)
      if (matches.length !== 1) throw new Error(SPACE_CHANGED)
      const current = matches[0]
      if (current.name !== expected.name || current.spaceId !== expected.spaceId ||
        !!current.space !== !!expected.space || !!current.readOnly !== !!expected.readOnly ||
        !!current.downloadBlocked !== !!expected.downloadBlocked) throw new Error(SPACE_CHANGED)
      parent = current.id
    }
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
    const state: DirectoryProgress = { groups: [], issues: [], issueCount: 0, directories: 0, scanned: 0, matches: 0, skipped: 0, partial: false }
    if (!term && type === '全部' && !localOnly) return state
    const root = this.owner ? '0' : ''
    const fromRoot = !localOnly && all && stack.length > 0
    // An explicit drive or family space is the session root. Listing "0"
    // instead can enumerate sibling drives or the user's personal files.
    const scope = this.owner && stack[0]?.space ? stack[0] : undefined
    if (scope && (scope.id !== scope.spaceId ||
      stack.some((dir: DriveFile, index: number) => dir.spaceId !== scope.id || (index > 0 && !!dir.space)))) {
      throw new Error(SPACE_CHANGED)
    }
    const wopan = !!this.owner && this.platform === 'wopan'
    // A scoped Wopan reader also needs a fresh first page to issue child
    // directory keys. The browser's viewport cannot authorize those reads.
    const scopedWopan = wopan && !!scope
    if (fromRoot || localOnly || scopedWopan) this.cache?.retireViewport()
    const first: DriveFile[] = fromRoot ? stack.slice(0, scope ? 1 : 0) : stack.slice()
    // Even a root search must validate the original breadcrumb before
    // dropping its tail. ID 0 is a space only in the first position.
    const selected = new Set<string>(['', '0', '/'])
    for (let i = 0; i < stack.length; i++) {
      const folder = stack[i]
      const personalRoot = i === 0 && !!scope && folder.id === '0' && !folder.readOnly
      if (!usable(folder) || !folder.folder || !personalRoot && selected.has(folder.id)) throw new Error('请重新打开目录')
      if (wopan && !scope && !personalWopan(folder)) throw new Error(SPACE_CHANGED)
      selected.add(folder.id)
    }
    const known = new Set<string>(['', '0', '/'])
    for (const folder of first) known.add(folder.id)
    const queue: DriveFile[][] = [first]
    const cache = this.owner && !wopan && this.platform !== 'weiyun' &&
      this.cache?.begin(stack, items, all) ? this.cache : undefined
    let failures = 0
    let updated = 0
    try {
      // These adapters retain parent IDs, trash metadata or download grants.
      // A failed or cancelled search must never update the browser's copy.
      if (this.owner && ['weiyun', 'pan123', 'wopan'].includes(this.platform)) {
        this.isolated = this.owner.forkReader()
        if (scopedWopan) await this.bindWopan(first)
      }
      this.reader = this.source?.fork()
      for (let cursor = 0; cursor < queue.length; cursor++) {
        this.check()
        const path = queue[cursor]
        if (searchLimit(state, path)) break
        const parent = parentId(path, root)
        state.directories++
        let rows: DriveFile[]
        let remember = false
        try {
          const viewport = !localOnly && !cursor && !fromRoot && !scopedWopan && (!this.cache || this.cache.useViewport())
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
          failures++
          const limited = /过于频繁|限流|请求受限|请稍后再试|安全验证/.test(reason.message)
          reportIssue(state, path, limited ? '网盘限制了请求，搜索已停止' :
            failures >= 5 ? '连续 5 个目录读取失败，搜索已停止' :
            /无权|权限|禁止|拒绝访问/.test(reason.message) ? '无权访问此目录' :
            /不存在|已删除|已移除|失效/.test(reason.message) ? '目录不存在或已失效' :
            /超时/.test(reason.message) ? '读取超时' : '无法读取此目录')
          if (failures >= 5 || limited) break
          continue
        }
        const matches: DriveFile[] = []
        const before = state.scanned
        const seen = new Set<string>()
        let invalid = false
        let reached = false
        for (const file of rows) {
          if (searchLimit(state, path)) { reached = true; break }
          state.scanned++
          if (state.scanned % 200 === 0) {
            await new Promise<void>((resolve: () => void) => { setTimeout(() => resolve(), 0) })
            this.check()
          }
          if (!usable(file)) {
            if (!invalid) reportIssue(state, path, '已跳过信息不完整的项目')
            invalid = true
            continue
          }
          if (scope && (file.space || file.spaceId !== scope.id || wopan && !!file.readOnly !== !!scope.readOnly) ||
            wopan && !scope && !personalWopan(file)) {
            cache?.clear()
            throw new Error(SPACE_CHANGED)
          }
          const key = fileKey(file)
          if (seen.has(key)) continue
          seen.add(key)
          if (file.folder && !localOnly) {
            if (known.has(file.id)) continue
            if (file.downloadBlocked || queue.length >= MAX_DIRECTORIES || path.length - first.length >= MAX_DEPTH) {
              reportIssue(state, path.concat([file]), file.downloadBlocked ? '无权搜索此目录' :
                queue.length >= MAX_DIRECTORIES ? '已达到 2000 个目录上限' : '已达到 64 层目录上限')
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
        if (reached) break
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
