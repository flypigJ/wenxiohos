import { DriveFile } from '../cloud/Files'
import { Download, Phase, savingDownload } from './TransferModel'

export interface Batch {
  id: string
  title: string
  path: string
  // The provider may bind grants to the exact listed objects. Keep this
  // chain in memory only. It is never the path used for an export.
  parents?: DriveFile[]
  safePath?: string[]
}

export class BatchResult {
  added: number = 0
  empty: number = 0
  emptyPaths: string[][] = []
  failed: number = 0
  stopped: boolean = false
  reason?: string
}

const TOO_LARGE = '目录层级或文件数量过多，请分批下载'

// Keep a component below the filesystem byte limit even when it is all CJK.
// A suffix must survive truncation, otherwise long names can collide forever.
export function batchName(raw: string, suffix: string = ''): string {
  let name = raw.normalize('NFC').replace(/[\\/:*?"<>|#%\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/g, '_')
    .replace(/^[.\s]+|[.\s]+$/g, '')
  // A malformed provider name must not make the entire group unexportable.
  try { encodeURIComponent(name) } catch { name = name.replace(/[\uD800-\uDFFF]/g, '_') }
  if (!name) name = 'download'
  if (/^(?:con|prn|aux|nul|com\d|lpt\d)(?:\.|$)/i.test(name)) name = '_' + name
  const ext = /\.[a-z0-9]{1,12}$/i.exec(name)?.[0] ?? ''
  const stem = name.slice(0, name.length - ext.length).slice(0, 72 - suffix.length - ext.length)
    .replace(/[\uD800-\uDBFF]$/, '').replace(/[.\s]+$/, '')
  return (stem || 'download') + suffix + ext
}

class SiblingNames {
  private next: Map<string, number> = new Map()

  take(raw: string): string {
    const name = batchName(raw)
    const key = name.toLowerCase()
    let index = this.next.get(key) ?? 0
    let candidate = name
    while (this.next.has(candidate.toLowerCase())) candidate = batchName(name, ' (' + (++index) + ')')
    this.next.set(key, index)
    this.next.set(candidate.toLowerCase(), 0)
    return candidate
  }
}

interface Collected {
  file: DriveFile
  batch: Batch
}

export class FolderJob {
  private cancelled: boolean = false
  private interrupted: boolean = false
  private fatal?: (error: Error) => boolean
  private result: BatchResult = new BatchResult()
  private rootNames: SiblingNames = new SiblingNames()
  private collectedCount: number = 0
  private visited: number = 0
  private seen: Set<string> = new Set<string>()
  private current: () => boolean = () => true

  cancel(): void { this.cancelled = true }

  summary(): BatchResult {
    this.result.stopped = this.stopped() || this.interrupted
    return this.result
  }

  failSelection(count: number, error: Error): void {
    if (this.stopped() || !count) return
    this.failed(error)
    this.result.failed += count - 1
  }

  interrupt(count: number, reason: Error): void {
    this.failSelection(count, reason)
    this.interrupted = true
    this.result.stopped = true
  }

  private stopped(): boolean {
    if (!this.cancelled && !this.current()) this.cancelled = true
    return this.cancelled
  }

  private failed(error: Error): void {
    if (this.stopped()) return
    this.result.failed++
    const message = error?.message ?? ''
    if (!this.result.reason && /^[\u4e00-\u9fff][\u4e00-\u9fff0-9 ，。、：；]+$/.test(message)) {
      this.result.reason = message.slice(0, 72)
    }
  }

  async start(id: string, title: string, roots: DriveFile[], list: (dir: DriveFile) => Promise<DriveFile[]>,
    enqueue: (file: DriveFile, batch: Batch) => Promise<void>, update: (n: number) => void,
    current: () => boolean = () => true, fatal?: (error: Error) => boolean): Promise<BatchResult> {
    this.current = current
    this.fatal = fatal
    if (this.interrupted) return this.summary()
    const collected: Collected[] = []
    // A limit violation or cancellation while listing must not leave the
    // first half of a tree downloading with no way to identify the rest.
    await this.visit(id, title, roots, [], [], list, collected)
    for (let i = 0; i < collected.length; i++) {
      const task = collected[i]
      if (this.stopped()) break
      try {
        await enqueue(task.file, task.batch)
      } catch (error) {
        if (fatal?.(error as Error)) {
          this.interrupt(collected.length - i, error as Error)
          break
        }
        this.failed(error as Error)
        continue
      }
      this.result.added++
      update(this.result.added)
    }
    this.result.stopped = this.stopped() || this.interrupted
    return this.result
  }

  private async visit(id: string, title: string, rows: DriveFile[], path: string[], parents: DriveFile[],
    list: (dir: DriveFile) => Promise<DriveFile[]>, collected: Collected[]): Promise<void> {
    if (!rows.length && path.length) {
      this.result.empty++
      this.result.emptyPaths.push(path)
    }
    const names = parents.length ? new SiblingNames() : this.rootNames
    for (const item of rows) {
      if (++this.visited % 128 === 0) await new Promise<void>((resolve) => setTimeout(resolve, 0))
      if (this.stopped()) return
      if (parents.length > 32 || this.visited > 20000) throw new Error(TOO_LARGE)
      if (item.downloadBlocked) {
        this.failed(new Error('网盘不允许下载此项目'))
        continue
      }
      const next = path.concat([names.take(item.name)])
      if (!item.folder) {
        if (++this.collectedCount > 10000) throw new Error(TOO_LARGE)
        const batch: Batch = { id, title, path: next.join('/'), safePath: next, parents: parents.slice() }
        collected.push({ file: item, batch })
        continue
      }
      if (!item.id || this.seen.has(item.id)) {
        this.failed(new Error('目录重复或过深'))
        continue
      }
      if (this.seen.size >= 10000) throw new Error(TOO_LARGE)
      this.seen.add(item.id)
      let children: DriveFile[]
      try {
        children = await list(item)
        if (!Array.isArray(children)) throw new Error('目录内容不完整')
      } catch (error) {
        if (this.fatal?.(error as Error)) throw error as Error
        this.failed(error as Error)
        continue
      }
      if (this.stopped()) return
      await this.visit(id, title, children, next, parents.concat([item]), list, collected)
    }
  }
}

export class TransferSection {
  id: string = ''
  title: string = ''
  items: Download[] = []
  count: number = 0
  notAdded: number = 0
  added: number = 0
  removed: number = 0
  emptyPaths: string[][] = []
  stopped: boolean = false
  done: number = 0
  failed: number = 0
  received: number = 0
  total: number = 0
}

export function sections(rows: Download[], all: Download[] = rows): TransferSection[] {
  const groups: Map<string, TransferSection> = new Map<string, TransferSection>()
  const result: TransferSection[] = []
  for (const row of rows) {
    const key = row.batchId || row.tid
    let group = groups.get(key)
    if (!group) {
      group = new TransferSection()
      group.id = key
      group.title = row.batchTitle || ''
      groups.set(key, group)
      result.push(group)
    }
    group.items.push(row)
  }
  // Filters restrict which rows users can act on, never the denominator.
  for (const row of all) {
    const group = groups.get(row.batchId || row.tid)
    if (!group) continue
    group.count++
    if (row.batchId) {
      if (row.batchStopped) group.stopped = true
      const added = row.batchAdded ?? 0
      if (Number.isSafeInteger(added) && added > group.added) group.added = added
      const failed = row.batchFailed ?? 0
      if (Number.isSafeInteger(failed) && failed > group.notAdded) group.notAdded = failed
      if (Array.isArray(row.batchEmptyPaths) && row.batchEmptyPaths.length) group.emptyPaths = row.batchEmptyPaths
    }
    if (row.phase === Phase.Done && !savingDownload(row)) group.done++
    if (row.phase === Phase.Failed || row.phase === Phase.Invalid || row.phase === Phase.Lost) group.failed++
    group.received += row.received
    group.total += Math.max(0, row.total)
  }
  for (const group of result) {
    // Count removals against the original queue, even in the completed-only view.
    group.removed = Math.max(0, group.added - group.count)
    group.failed += group.notAdded
    group.count += group.notAdded
  }
  return result
}
