import { DriveFile } from '../cloud/Files'
import { Download, Phase } from './TransferModel'

export interface Batch {
  id: string
  title: string
  path: string
}

export class BatchResult {
  added: number = 0
  empty: number = 0
  failed: number = 0
  stopped: boolean = false
  reason?: string
}

export class FolderJob {
  private cancelled: boolean = false
  private result: BatchResult = new BatchResult()
  private visited: number = 0
  private seen: Set<string> = new Set<string>()

  cancel(): void { this.cancelled = true }

  async start(id: string, title: string, roots: DriveFile[], list: (dir: DriveFile) => Promise<DriveFile[]>,
    enqueue: (file: DriveFile, batch: Batch) => Promise<void>, update: (n: number) => void): Promise<BatchResult> {
    await this.visit(id, title, roots, '', 0, list, enqueue, update)
    this.result.stopped = this.cancelled
    return this.result
  }

  private async visit(id: string, title: string, rows: DriveFile[], path: string, depth: number,
    list: (dir: DriveFile) => Promise<DriveFile[]>, enqueue: (file: DriveFile, batch: Batch) => Promise<void>,
    update: (n: number) => void): Promise<void> {
    if (rows.length === 0) this.result.empty++
    for (const item of rows) {
      if (this.cancelled) return
      if (++this.visited > 1000) {
        this.cancelled = true
        return
      }
      // Display paths never participate in local file IO. Queue generates a UUID per payload.
      const name = item.name.replace(/[\\/\x00-\x1f]/g, '_').slice(0, 128)
      const next = path ? path + '/' + name : name
      try {
        if (item.downloadBlocked) throw new Error('网盘不允许下载此项目')
        if (item.folder) {
          if (depth >= 24 || !item.id || this.seen.has(item.id)) throw new Error('目录重复或过深')
          this.seen.add(item.id)
          const children = await list(item)
          if (!this.cancelled) await this.visit(id, title, children, next, depth + 1, list, enqueue, update)
        } else {
          await enqueue(item, { id, title, path: next })
          this.result.added++
          update(this.result.added)
        }
      } catch (error) {
        if (!this.cancelled) {
          this.result.failed++
          const message = (error as Error).message || ''
          if (!this.result.reason && /^[\u4e00-\u9fff][\u4e00-\u9fff0-9 ，。、：；]+$/.test(message)) {
            this.result.reason = message.slice(0, 72)
          }
        }
      }
    }
  }
}

export class TransferSection {
  id: string = ''
  title: string = ''
  items: Download[] = []
  done: number = 0
  failed: number = 0
  received: number = 0
  total: number = 0
}

export function sections(rows: Download[]): TransferSection[] {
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
    if (row.phase === Phase.Done) group.done++
    if (row.phase === Phase.Failed || row.phase === Phase.Invalid || row.phase === Phase.Lost) group.failed++
    group.received += row.received
    group.total += Math.max(0, row.total)
  }
  return result
}
