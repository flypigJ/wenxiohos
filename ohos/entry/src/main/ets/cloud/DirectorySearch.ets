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

function parentId(path: DriveFile[], root: string): string {
  return path.length ? path[path.length - 1].id : root
}

function usable(row: DriveFile): boolean {
  return !!row && typeof row.id === 'string' && !!row.id && !/(^|[\/\\])\.\.?([\/\\]|$)/.test(row.id) &&
    row.id.length <= 4096 && !/[\x00-\x1f\x7f]/.test(row.id) && typeof row.name === 'string' &&
    row.name.length <= 4096 && !!row.name.trim()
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
  private reader?: ShareSession
  private current: () => boolean
  private stopped: boolean = false
  private started: boolean = false
  private abortRead?: () => void

  constructor(platform: string, owner?: Personal, share?: ShareSession) {
    this.owner = owner
    this.isolate = platform === 'weiyun'
    this.source = share
    this.current = AccountStore.watching(platform)
  }

  valid(): boolean {
    return !this.stopped && this.current()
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
    if (!this.current()) throw new Error(CHANGED)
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
    onProgress?: (progress: DirectoryProgress) => void, all: boolean = false): Promise<DirectoryProgress> {
    this.check()
    if (this.started || !!this.owner === !!this.source) throw new Error('请重新发起搜索')
    this.started = true
    const term = keyword.trim().toLowerCase()
    if (!directoryTypes.includes(type) || term.length > 120 || /[\x00-\x1f\x7f]/.test(term)) {
      throw new Error('请检查关键词和文件类型')
    }
    const state: DirectoryProgress = { groups: [], directories: 0, scanned: 0, matches: 0, skipped: 0, partial: false }
    if (!term && type === '全部') return state
    const root = this.owner ? '0' : ''
    const fromRoot = all && stack.length > 0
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
        try {
          rows = cursor || fromRoot ? await this.children(parent) : items
          this.check()
          if (!Array.isArray(rows)) throw new Error('未获取完整目录')
          failures = 0
        } catch (error) {
          this.check()
          const reason = error as Error
          if (DriveLogin.expired(reason) || this.reader?.loginRequired) {
            this.stopped = true
            throw reason
          }
          if (/登录状态已变|账号已变更|账号已切换|已关闭网盘|操作已取消/.test(reason.message)) {
            this.stopped = true
            throw new Error(CHANGED)
          }
          if (fromRoot && !cursor) throw reason
          state.skipped++
          state.partial = true
          failures++
          if (failures >= 5 || /过于频繁|限流|请求受限|请稍后再试|安全验证/.test(reason.message)) break
          continue
        }
        const matches: DriveFile[] = []
        const seen = new Set<string>()
        for (const file of rows) {
          if (state.scanned >= MAX_ENTRIES || state.matches >= MAX_RESULTS) { state.partial = true; break }
          state.scanned++
          if (state.scanned % 200 === 0) {
            await new Promise<void>((resolve: () => void) => { setTimeout(() => resolve(), 0) })
            this.check()
          }
          if (!usable(file)) { state.partial = true; continue }
          if (scope && (file.space || file.spaceId !== scope.id)) throw new Error(SPACE_CHANGED)
          const key = fileKey(file)
          if (seen.has(key)) continue
          seen.add(key)
          if (file.folder) {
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
