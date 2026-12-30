// AGPL-3.0-only. Keep requests, login material, share routes and source
// listings out of the database. Only the root needs a human-readable name.
import { relationalStore } from '@kit.ArkData'
import { DriveFile, contentMd5 } from '../Files'
import { CopyJournal, CopyNode, CopyPlan } from '../copy/CopySource'
import { validName, validParent } from './UploadFile'
import { UploadLocks, uploadKey } from './UploadTask'

export interface CopyRecord {
  id: string
  platform: string
  ownerId: string
  parent: string
  workspace: string
  from: string
  sourceOwner: string
  sourceParent: string
  sourceSpace: string
  name: string
  folder: boolean
  wifi: boolean
  origin: string
  target: string
  shape: string
  total: number
  files: number
}

interface CopyReceipt {
  target: string
  identity: string
  bytes: number // -1 in flight, 0 directory, positive verified file size
  proof?: string
}

const COPY_HASH = /^[a-f0-9]{64}$/i
const COPY_ID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i
const SPACE_ID = /^[1-9]\d{0,31}$/

export function itemFingerprint(item: DriveFile): string {
  return uploadKey(JSON.stringify([item.id, item.name, item.folder, item.bytes, item.modified, item.exactBytes,
    item.spaceId, item.grant, item.md5, item.contentRevision]))
}

function validRecord(entry: CopyRecord): boolean {
  const space = entry.platform === 'ctfile' || entry.platform === 'baidu' && entry.parent !== '0' && entry.parent !== '/'
  return typeof entry.id === 'string' && entry.id.startsWith('copy-') && COPY_ID.test(entry.id.slice(5)) &&
    typeof entry.ownerId === 'string' && typeof entry.sourceOwner === 'string' &&
    COPY_ID.test(entry.ownerId) && COPY_ID.test(entry.sourceOwner) && entry.ownerId !== entry.sourceOwner &&
    typeof entry.parent === 'string' && validParent(entry.platform, entry.parent) &&
    typeof entry.sourceParent === 'string' && validParent(entry.from, entry.sourceParent) &&
    typeof entry.workspace === 'string' && typeof entry.sourceSpace === 'string' &&
    (space ? SPACE_ID.test(entry.workspace) : entry.workspace === '') &&
    (entry.from === 'ctfile' ? SPACE_ID.test(entry.sourceSpace) : entry.sourceSpace === '') &&
    typeof entry.name === 'string' && validName(entry.name) &&
    typeof entry.folder === 'boolean' && typeof entry.wifi === 'boolean' &&
    typeof entry.origin === 'string' && typeof entry.target === 'string' && typeof entry.shape === 'string' &&
    COPY_HASH.test(entry.origin) && COPY_HASH.test(entry.target) &&
    Number.isSafeInteger(entry.total) && entry.total >= 0 && Number.isInteger(entry.files) && entry.files >= 0 &&
    (entry.folder ? entry.shape === '' ? entry.total === 0 && entry.files === 0 :
      COPY_HASH.test(entry.shape) && entry.files <= 3000 : entry.files === 1 && entry.shape === '')
}

export class CopyCheckpoint implements CopyJournal {
  readonly entry: CopyRecord
  private db: relationalStore.RdbStore
  private receipts: Map<string, CopyReceipt> = new Map()
  private slots: WeakMap<CopyNode, string> = new WeakMap()
  private writing: number = 0
  private closed: boolean = false
  completed: number = 0
  done: number = 0

  constructor(db: relationalStore.RdbStore, entry: CopyRecord) {
    if (!validRecord(entry)) throw new Error('copy-history')
    this.db = db
    this.entry = entry
  }

  close(): void {
    this.closed = true
  }

  store(): void {
    if (this.closed) throw new Error('stopped')
    try {
      this.db.executeSync('INSERT OR REPLACE INTO copies (id, state) VALUES (?, ?)',
        [this.entry.id, JSON.stringify(this.entry)])
    } catch { throw new Error('copy-history') }
  }

  private accept(slot: string, value: CopyReceipt): void {
    if (this.receipts.get(slot)?.bytes === -1) this.writing--
    if (value.bytes === -1) this.writing++
    this.receipts.set(slot, value)
    if (value.bytes > 0) {
      this.completed++
      this.done += value.bytes
    }
  }

  load(slot: string, text: string): void {
    const item = JSON.parse(text) as CopyReceipt
    if (!COPY_HASH.test(slot) || typeof item.target !== 'string' || typeof item.identity !== 'string' ||
      !COPY_HASH.test(item.target) || !Number.isSafeInteger(item.bytes) ||
      (item.proof !== undefined && (this.entry.folder || item.bytes !== -1 ||
        typeof item.proof !== 'string' || !COPY_HASH.test(item.proof))) ||
      item.bytes < -1 || (item.bytes === -1 ? item.identity !== '' : !/^[a-zA-Z0-9_:-]{1,320}$/.test(item.identity)) ||
      (this.entry.folder ? !this.entry.shape || this.receipts.size >= 13000 :
        slot !== this.entry.origin || item.target !== this.entry.target || item.bytes === 0) ||
      this.receipts.has(slot)) throw new Error('copy-history')
    this.accept(slot, item)
    if (this.completed > this.entry.files || this.entry.total && this.done > this.entry.total) {
      throw new Error('copy-history')
    }
  }

  uncertain(blocked?: UploadLocks): boolean {
    if (blocked && this.writing) {
      blocked.hold(this.entry.id, this.entry.target)
      for (const item of this.receipts.values()) {
        if (item.bytes === -1) blocked.hold(this.entry.id, item.target)
      }
    }
    return this.writing > 0
  }

  // Store only a commitment bound to this job, never a raw checksum or a
  // download URL. Older records may have only the original fingerprint.
  private proof(digest: string): string {
    const md5 = contentMd5(digest)
    const e = this.entry
    if (!md5 || /^0+$/.test(md5) || e.folder || !e.total) return ''
    return uploadKey([e.id, e.origin, e.target, String(e.total), md5].join('\n'))
  }

  hasProof(): boolean {
    return !!this.receipts.get(this.entry.origin)?.proof
  }

  matchesContent(source: string, target: string): boolean {
    const pending = this.receipts.get(this.entry.origin)
    const value = this.proof(target)
    if (!pending || pending.bytes !== -1 || pending.target !== this.entry.target || !value) return false
    if (source && this.proof(source) !== value) return false
    return pending.proof ? pending.proof === value : !!source
  }

  // Rebuild the entire source manifest, including empty folders and measured
  // lengths. A change in listing order alone must not invalidate a receipt.
  apply(plan: CopyPlan): void {
    const slots = new WeakMap<CopyNode, string>()
    const paths = new Set<string>()
    let matched = 0
    for (const node of plan.directories.concat(plan.files)) {
      const item = node.directory ?? node.source?.origin?.()?.item
      const parent = node.parent ? slots.get(node.parent) : this.entry.origin
      const bytes = node.source?.bytes ?? 0
      if (!item || !parent || item.name !== node.name || item.folder !== !node.source ||
        !node.parent && itemFingerprint(item) !== this.entry.origin) throw new Error('copy-changed')
      const slot = uploadKey(parent + '\n' + itemFingerprint(item) + '\n' + bytes)
      if (paths.has(slot)) throw new Error('copy-changed')
      paths.add(slot)
      slots.set(node, slot)
      const prior = this.receipts.get(slot)
      if (!prior) {
        if (node.identity) throw new Error('replaced')
        continue
      }
      // A paused in-process multipart upload may retain its own reservation.
      // Cold-start records with such a marker are never admitted to apply().
      if (prior.bytes === -1 && !node.identity) { matched++; continue }
      if (prior.bytes !== bytes || node.skipped || node.parent && !node.parent.identity ||
        node.identity && node.identity !== prior.identity) throw new Error('replaced')
      node.identity = prior.identity
      matched++
    }
    const shape = uploadKey(Array.from(paths).sort().join('\n'))
    if (this.entry.shape && (shape !== this.entry.shape || this.entry.files !== plan.files.length ||
      this.entry.total !== plan.total) || matched !== this.receipts.size) throw new Error('copy-changed')
    if (!this.entry.shape) {
      this.entry.shape = shape
      this.entry.files = plan.files.length
      this.entry.total = plan.total
      try { this.store() } catch {
        this.entry.shape = ''
        this.entry.files = 0
        this.entry.total = 0
        throw new Error('copy-history')
      }
    }
    this.slots = slots
  }

  private key(node?: CopyNode): string {
    if (this.closed) throw new Error('stopped')
    const slot = node ? this.slots.get(node) : this.entry.folder ? undefined : this.entry.origin
    if (!slot) throw new Error('copy-changed')
    return slot
  }

  private save(slot: string, item: CopyReceipt): void {
    try {
      this.db.executeSync('INSERT OR REPLACE INTO receipts (job, slot, state) VALUES (?, ?, ?)',
        [this.entry.id, slot, JSON.stringify(item)])
    } catch { throw new Error('copy-history') }
    this.accept(slot, item)
  }

  // This runs synchronously before the adapter may submit a remote write.
  // A crash between this commit and the response leaves a locked destination.
  submitting(node: CopyNode | undefined, target: string, digest: string = ''): void {
    const slot = this.key(node)
    const prior = this.receipts.get(slot)
    if (prior) {
      if (prior.bytes !== -1 || prior.target !== target) throw new Error('replaced')
      return
    }
    const receipt: CopyReceipt = { target, identity: '', bytes: -1 }
    const proof = this.proof(digest)
    if (proof) receipt.proof = proof
    this.save(slot, receipt)
  }

  confirmed(node: CopyNode | undefined, target: string, identity: string, bytes: number): void {
    const slot = this.key(node)
    const prior = this.receipts.get(slot)
    if (!/^[a-zA-Z0-9_:-]{1,320}$/.test(identity) || prior && prior.target !== target) throw new Error('receipt')
    if (prior && prior.bytes >= 0) {
      if (identity !== prior.identity || bytes !== prior.bytes) throw new Error('replaced')
      return
    }
    this.save(slot, { target, identity, bytes })
  }

  declined(node: CopyNode | undefined, target: string): void {
    if (!target || this.closed) return
    const slot = this.key(node)
    const prior = this.receipts.get(slot)
    if (!prior || prior.bytes !== -1 || prior.target !== target) return
    // Clearing session.submitted after a confirmed response also comes
    // through here. Only a pending marker may be removed.
    this.db.executeSync('DELETE FROM receipts WHERE job = ? AND slot = ?', [this.entry.id, slot])
    this.receipts.delete(slot)
    this.writing--
  }
}
