import { Download, Phase } from '../transfers/TransferModel'
import { TemporaryRecord, validTemporary } from './TemporaryDownload'

// Never use a live queue snapshot to infer deletion. At startup and after
// enqueue we wait for a successfully committed index. The separate in-memory
// hold covers the time before queue insertion and an open online preview.
export class TemporaryBook {
  private rows: TemporaryRecord[]
  private persist: (rows: TemporaryRecord[]) => void
  private held: Set<string> = new Set<string>()
  private pinned?: Set<string>
  private reusable: Set<string> = new Set<string>()
  private releasing: Set<string> = new Set<string>()

  constructor(rows: TemporaryRecord[], persist: (rows: TemporaryRecord[]) => void) {
    if (!Array.isArray(rows) || rows.some((row: TemporaryRecord) => !validTemporary(row)) ||
      new Set<string>(rows.map((row: TemporaryRecord) => row.id)).size !== rows.length) {
      throw new Error('上次临时转存记录损坏，已停止自动清理')
    }
    this.rows = rows
    this.persist = persist
  }

  // Only a verified completion or a transition from a known task to
  // deliberate removal may release a queued original. A missing, skipped
  // or damaged row at startup is never evidence of successful deletion.
  saved(items: Download[]): void {
    const pending = new Set<string>()
    const reusable = new Set<string>()
    const finished = new Set<string>()
    const linked = new Map<string, TemporaryRecord>()
    for (const row of this.rows) linked.set(row.id, row)
    for (const item of items) {
      if (!item.temporary) continue
      const receipt = linked.get(item.temporary)
      if (item.phase === Phase.Done && receipt && item.owner === receipt.owner && item.platform === receipt.platform &&
        item.tid && item.file && item.received === item.total && item.received > 0 &&
        (!item.expectedSize || item.received === item.expectedSize)) finished.add(item.temporary)
      else {
        pending.add(item.temporary)
        if (receipt && item.owner === receipt.owner && item.platform === receipt.platform &&
          item.phase !== Phase.Done && item.tid && item.file) reusable.add(item.temporary)
      }
    }
    const previous = this.pinned
    // A failed ledger write must not lose an observed removal. Pin every
    // live task immediately, including tasks added during storage pressure.
    this.pinned = pending
    this.reusable = reusable
    for (const row of this.rows) {
      if (pending.has(row.id)) this.releasing.delete(row.id)
      else if (!row.ready && (finished.has(row.id) || previous?.has(row.id))) this.releasing.add(row.id)
    }
    this.flush()
  }

  private flush(): void {
    if (!this.releasing.size) return
    const next = this.rows.map((row: TemporaryRecord): TemporaryRecord => {
      if (row.ready || !this.releasing.has(row.id) || this.pinned?.has(row.id)) return row
      const updated = JSON.parse(JSON.stringify(row)) as TemporaryRecord
      updated.ready = true
      return updated
    })
    this.persist(next)
    this.rows = next
    this.releasing.clear()
  }

  hold(id: string): void {
    if (!this.pinned || this.held.has(id) || this.pinned.has(id) || this.rows.some((r: TemporaryRecord) => r.id === id)) {
      throw new Error('未能开始临时转存')
    }
    this.held.add(id)
  }

  // A player may return to an episode after giving its copy to the
  // queue. A stale or damaged task still blocks deletion, but cannot
  // authorize taking a new playback hold.
  original(item: Download, capture: boolean): string {
    const id = item.temporary
    if (!id || (capture ? !this.held.has(id) : !this.reusable.has(id))) return ''
    const row = this.rows.find((r: TemporaryRecord) => r.id === id)
    if (!row || !row.copy || row.ready || row.owner !== item.owner || row.platform !== item.platform) return ''
    return JSON.stringify([row.account, row.space, row.base, row.folder, row.copy, row.created])
  }

  canReclaim(record: TemporaryRecord): boolean {
    return this.reusable.has(record.id) && !this.held.has(record.id) &&
      this.rows.some((r: TemporaryRecord) => !r.ready && r.id === record.id &&
        r.owner === record.owner && r.platform === record.platform && r.account === record.account &&
        r.folder === record.folder && r.base === record.base && r.space === record.space && r.copy === record.copy)
  }

  reclaim(record: TemporaryRecord): boolean {
    if (!this.canReclaim(record)) return false
    this.held.add(record.id)
    return true
  }

  stage(record: TemporaryRecord): void {
    const id = record.id
    if (record.ready || !validTemporary(record) || !this.held.has(id)) throw new Error('临时转存记录无效')
    const next = this.rows.slice()
    // Make the durable view independent of later edits to the receipt.
    const entry = JSON.parse(JSON.stringify(record)) as TemporaryRecord
    const index = next.findIndex((r: TemporaryRecord) => r.id === id)
    if (index >= 0) {
      const old = next[index]
      if (old.folder !== entry.folder || old.account !== entry.account || old.platform !== entry.platform ||
        old.owner !== entry.owner || old.copy || !entry.copy) throw new Error('临时转存记录已变化')
      next[index] = entry
    } else next.push(entry)
    this.persist(next)
    this.rows = next
  }

  release(id: string): void {
    if (!this.held.delete(id)) return
    if (this.pinned && !this.pinned.has(id) && this.rows.some((r: TemporaryRecord) => r.id === id && !r.ready)) {
      this.releasing.add(id)
      this.flush()
    }
  }

  available(row: TemporaryRecord): boolean {
    return row.ready && !!this.pinned && !this.pinned.has(row.id) && !this.held.has(row.id) && this.rows.includes(row)
  }

  // Unfinished rows with no live consumer after an interruption may be
  // inspected. Their absence from the queue never makes them deletable.
  detached(): TemporaryRecord[] {
    if (!this.pinned) return []
    return this.rows.filter((row: TemporaryRecord) => !this.held.has(row.id) && !this.pinned?.has(row.id))
  }

  pending(): TemporaryRecord[] {
    if (!this.pinned) return []
    return this.rows.filter((row: TemporaryRecord) => row.ready && !this.held.has(row.id) && !this.pinned?.has(row.id))
  }

  forget(row: TemporaryRecord): void {
    if (!this.available(row)) return
    const next = this.rows.filter((r: TemporaryRecord) => r.id !== row.id)
    this.persist(next)
    this.rows = next
  }
}
