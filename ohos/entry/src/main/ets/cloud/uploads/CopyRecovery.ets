// AGPL-3.0-only. Dormant copies have no source reader or upload credentials.
// Only an explicit continue action may re-bind an interrupted transfer.
import { common } from '@kit.AbilityKit'
import { relationalStore } from '@kit.ArkData'
import { util } from '@kit.ArkTS'
import { deviceInfo } from '@kit.BasicServicesKit'
import { Queue } from '../../transfers/Queue'
import { WifiAccess } from '../../transfers/WifiAccess'
import { AccountStore, CopyBinding } from '../AccountStore'
import { DriveLogin } from '../DriveLogin'
import { DriveFile } from '../Files'
import { Personal } from '../Personal'
import { copySelection } from '../copy/CopyPolicy'
import { CopySource } from '../copy/CopySource'
import { CopyTree } from '../copy/CopyTree'
import { DriveCopy } from '../copy/DriveCopy'
import { CopyCheckpoint, CopyRecord, itemFingerprint } from './CopyCheckpoint'
import { copyByteLimit } from './UploadFile'
import { uploadAccess, uploadParent } from './UploadSession'
import { UploadLocks, UploadRow, UploadTask, uploadKey, uploadTarget } from './UploadTask'
import { uploadError } from './PersonalUpload'
import { LocalRecovery } from './LocalRecovery'

// Only providers exposing a complete original digest can settle a lost
// receipt. Ordinary Baidu listings have to be followed by a metadata read.
const DIGEST_LISTS: string[] = ['uc', 'aliyun', 'xunlei', 'pan123', 'guangya', 'tianyi']

function canCheckReceipt(checkpoint: CopyCheckpoint): boolean {
  const entry = checkpoint.entry
  return !entry.folder && entry.files === 1 && entry.total > 0 && checkpoint.uncertain() &&
    (entry.platform === 'baidu' || DIGEST_LISTS.includes(entry.platform)) &&
    (checkpoint.hasProof() || DIGEST_LISTS.includes(entry.from))
}

class Recheck {
  targetDigest: string = ''
  drive?: Personal
  cancelled: boolean = false

  cancel(): void {
    this.cancelled = true
    this.drive?.close()
  }

  async list(entry: CopyRecord, target: CopyBinding, source: boolean, guard: () => void,
    receipt: boolean = false): Promise<DriveFile[]> {
    const id = source ? entry.from : entry.platform
    const parent = source ? entry.sourceParent : entry.parent
    const workspace = source ? entry.sourceSpace : entry.workspace
    guard()
    const account = await DriveLogin.open(id, source ? undefined : target)
    if (!account) throw new Error('account')
    this.drive = account
    try {
      guard()
      await account.connect(false, id === 'ctfile' ? workspace : undefined)
      guard()
      if (id === 'ctfile' && (source ? account.readWorkspace() : account.uploadSpace()) !== workspace) {
        throw new Error('space')
      }
      const rows = await account.list(parent)
      guard()
      const subject = await account.identify()
      guard()
      if (!subject || (source ? AccountStore.active(id)?.subject !== subject : !AccountStore.verifyCopy(target, subject))) {
        throw new Error('account')
      }
      if (!source && id === 'baidu' && workspace) {
        await account.verifyDestination(parent, workspace)
        guard()
      }
      if (receipt && !source) {
        const folded = entry.name.normalize('NFC').toLowerCase()
        const hits = rows.filter((item: DriveFile) => item.name.normalize('NFC').toLowerCase() === folded)
        const file = hits[0]
        if (hits.length !== 1 || file.name !== entry.name || file.folder || !copySelection(file, id) ||
          file.exactBytes === false || file.bytes !== entry.total || file.id === parent || file.id === '0' ||
          rows.some((other: DriveFile) => other !== file && other.id === file.id)) throw new Error('no-match')
        this.targetDigest = id === 'baidu' ? await account.transferMd5(file) : file.md5 ?? ''
        guard()
      }
      return rows
    } finally {
      account.close()
      this.drive = undefined
    }
  }
}

function visible(entry: CopyRecord): boolean {
  return AccountStore.ownerId(entry.from) === entry.sourceOwner && AccountStore.ownerAvailable(entry.platform, entry.ownerId)
}

function verifiedOwners(entry: CopyRecord): boolean {
  return AccountStore.canRelogin(entry.from, entry.sourceOwner) && AccountStore.canRelogin(entry.platform, entry.ownerId)
}

export class CopyRecovery {
  local?: LocalRecovery
  private db: relationalStore.RdbStore
  private blocked: UploadLocks
  private dormant: Map<string, CopyCheckpoint> = new Map()
  private live: Map<UploadTask, CopyCheckpoint> = new Map()
  private owners: WeakMap<UploadTask, CopyRecord> = new WeakMap()
  private checking: Map<string, Recheck> = new Map()
  private errors: Map<string, string> = new Map()
  private checked: Map<string, CopyRecord> = new Map()

  private constructor(db: relationalStore.RdbStore, blocked: UploadLocks) {
    this.db = db
    this.blocked = blocked
  }

  static async open(context: common.UIAbilityContext, blocked: UploadLocks): Promise<CopyRecovery> {
    const config: relationalStore.StoreConfig = {
      name: 'wenxi_copies.db', encrypt: true, securityLevel: relationalStore.SecurityLevel.S4, allowRebuild: false
    }
    const db = await relationalStore.getRdbStore(context, config)
    await db.executeSql('CREATE TABLE IF NOT EXISTS copies (id TEXT PRIMARY KEY, state TEXT NOT NULL)')
    await db.executeSql('CREATE TABLE IF NOT EXISTS receipts (job TEXT, slot TEXT, state TEXT NOT NULL, PRIMARY KEY(job, slot))')
    const recovery = new CopyRecovery(db, blocked)
    const jobs = await db.querySql('SELECT id, state FROM copies ORDER BY rowid')
    try {
      while (jobs.goToNextRow()) {
        const entry = JSON.parse(jobs.getString(1)) as CopyRecord
        if (entry.id !== jobs.getString(0)) throw new Error('copy-history')
        recovery.dormant.set(entry.id, new CopyCheckpoint(db, entry))
      }
    } finally { jobs.close() }
    const rows = await db.querySql('SELECT job, slot, state FROM receipts')
    try {
      while (rows.goToNextRow()) {
        const checkpoint = recovery.dormant.get(rows.getString(0))
        if (!checkpoint) throw new Error('copy-history')
        checkpoint.load(rows.getString(1), rows.getString(2))
      }
    } finally { rows.close() }
    for (const checkpoint of Array.from(recovery.dormant.values())) {
      // A confirmed single file may have crashed during cache cleanup.
      if (!checkpoint.entry.folder && checkpoint.completed === 1) recovery.erase(checkpoint)
      else checkpoint.uncertain(blocked)
    }
    recovery.local = await LocalRecovery.open(db, blocked)
    return recovery
  }

  private transaction(operation: () => void): void {
    try { this.db.beginTransaction() } catch { throw new Error('copy-history') }
    try {
      operation()
      this.db.commit()
    } catch {
      try { this.db.rollBack() } catch {}
      throw new Error('copy-history')
    }
  }

  register(sources: CopySource[], tasks: UploadTask[], workspace: string): void {
    const additions = new Map<UploadTask, CopyCheckpoint>()
    for (let i = 0; i < sources.length; i++) {
      const source = sources[i]
      const origin = source.origin?.()
      const task = tasks[i]
      if (!origin || !task.ownerId) continue
      const entry: CopyRecord = {
        id: 'copy-' + util.generateRandomUUID(true), platform: task.platform, ownerId: task.ownerId,
        parent: task.parent, workspace, name: task.name, folder: task.folder, target: task.target,
        from: origin.platform, sourceOwner: origin.ownerId, sourceParent: origin.parent,
        sourceSpace: origin.platform === 'ctfile' ? origin.item.spaceId ?? '' : '',
        wifi: origin.wifi, origin: itemFingerprint(origin.item), shape: '', total: source.bytes, files: task.folder ? 0 : 1
      }
      // Existing single-session transfers without verified account identities
      // remain process-local. They must never become resumable by a new login.
      if (!verifiedOwners(entry)) continue
      if (!visible(entry)) throw new Error('account')
      additions.set(task, new CopyCheckpoint(this.db, entry))
    }
    if (!additions.size) return
    this.transaction(() => {
      for (const checkpoint of additions.values()) checkpoint.store()
    })
    additions.forEach((checkpoint: CopyCheckpoint, task: UploadTask) => {
      this.attach(task, checkpoint)
    })
  }

  private attach(task: UploadTask, checkpoint: CopyCheckpoint): void {
    task.lockOwner = checkpoint.entry.id
    task.restoreProgress(checkpoint, checkpoint.entry.total, checkpoint.entry.files)
    this.owners.set(task, checkpoint.entry)
    this.live.set(task, checkpoint)
  }

  detailId(task: UploadTask): string {
    return this.owners.get(task)?.id ?? ''
  }

  shows(task: UploadTask): boolean {
    const entry = this.owners.get(task)
    return !entry || visible(entry)
  }

  hasTarget(target: string): boolean {
    for (const checkpoint of this.dormant.values()) {
      if (checkpoint.entry.target === target && visible(checkpoint.entry)) return true
    }
    return false
  }

  rows(): UploadRow[] {
    const rows: UploadRow[] = []
    for (const item of this.checked.values()) {
      if (!visible(item)) continue
      rows.push({ id: item.id, name: item.name, folder: false, platform: item.platform,
        parent: item.parent, ownerId: item.ownerId, copying: true, done: item.total,
        total: item.total, files: 1, completed: 1, skipped: 0, phase: '已核对原件', error: '',
        active: false, finished: true, retryable: false, uncertain: false })
    }
    for (const checkpoint of this.dormant.values()) {
      const entry = checkpoint.entry
      if (!visible(entry)) continue
      const active = this.checking.has(entry.id)
      const uncertain = checkpoint.uncertain()
      const checkable = !active && uncertain && canCheckReceipt(checkpoint) && verifiedOwners(entry)
      const fallback = uncertain && !checkable ? uploadError('pending', true) : ''
      rows.push({ id: entry.id, name: entry.name, folder: entry.folder, platform: entry.platform,
        parent: entry.parent, ownerId: entry.ownerId, copying: true, done: checkpoint.done,
        total: entry.total, files: entry.files, completed: checkpoint.completed, skipped: 0,
        phase: active ? '核对网盘和目录' : uncertain ? '结果未确认' : '复制已中断',
        error: active ? '' : this.errors.get(entry.id) || fallback,
        active, finished: false, retryable: !active && !uncertain, uncertain, checkable, acknowledge: uncertain && !active })
    }
    return rows.reverse()
  }

  busy(): boolean { return this.checking.size > 0 }

  pause(id?: string): void {
    if (id) this.checking.get(id)?.cancel()
    else for (const probe of this.checking.values()) probe.cancel()
  }

  async reopen(id: string, context: common.UIAbilityContext, group: number,
    accept?: (task: UploadTask) => void): Promise<void> {
    const blocked = this.blocked
    const checkpoint = this.dormant.get(id)
    if (!checkpoint || this.checking.has(id) || !visible(checkpoint.entry)) return
    // No accept callback means a read-only comparison. A normal resume
    // never enters this path, even when called with an old list snapshot.
    if (accept ? checkpoint.uncertain() : !canCheckReceipt(checkpoint)) return
    const entry = checkpoint.entry
    const attempt = new Recheck()
    this.checking.set(id, attempt)
    this.errors.delete(id)
    let pinned = false
    try {
      const locked = blocked.has(entry.target)
      if (accept ? locked : !locked) throw new Error('pending')
      if (!verifiedOwners(entry)) throw new Error('account')
      const binding = AccountStore.bindCopy(entry.platform, entry.ownerId, entry.from)
      const current = AccountStore.watchCopy(binding, entry.platform)
      const wifi = entry.wifi || Queue.options().wifi
      const guard = (): void => {
        if (attempt.cancelled || this.dormant.get(id) !== checkpoint) throw new Error('stopped')
        if (!current() || !visible(entry)) throw new Error('account')
        if (wifi && (!pinned || !WifiAccess.valid())) throw new Error('copy-wifi')
      }
      if (wifi) {
        try { pinned = await WifiAccess.acquire() } catch { throw new Error('copy-wifi') }
      }
      const rows = await attempt.list(entry, binding, true, guard)
      guard()
      const found = rows.filter((row: DriveFile) => row.name === entry.name && row.folder === entry.folder)
      if (found.length !== 1 || !copySelection(found[0], entry.from)) throw new Error('copy-changed')
      const source: CopySource = entry.folder ?
        new CopyTree(context, entry.from, entry.sourceParent, found[0], wifi, current, binding) :
        new DriveCopy(context, entry.from, entry.sourceParent, found[0], wifi, current, binding)
      const origin = source.origin?.()
      if (!origin || itemFingerprint(origin.item) !== entry.origin) throw new Error('copy-changed')
      const scope = uploadKey(entry.platform + '\n' + entry.ownerId)
      if (!accept) {
        if (source.bytes !== entry.total || found[0].exactBytes === false ||
          uploadTarget(scope, entry.platform, entry.workspace, entry.parent, entry.name) !== entry.target) {
          throw new Error('copy-changed')
        }
        await attempt.list(entry, binding, false, guard, true)
        guard()
        if (!checkpoint.matchesContent(origin.item.md5 ?? '', attempt.targetDigest)) throw new Error('no-match')
        this.erase(checkpoint)
        this.checked.set(entry.id, entry)
        blocked.release(id)
        return
      }
      if (source.bytes > copyByteLimit(entry.platform, deviceInfo.sdkApiVersion)) throw new Error('large')
      await attempt.list(entry, binding, false, guard)
      guard()
      const secret = await uploadAccess(entry.platform, undefined, binding)
      guard()
      if (!secret || await uploadParent(entry.platform, entry.parent, secret, binding) !== entry.parent) {
        throw new Error('replaced')
      }
      guard()
      const task = new UploadTask(id, entry.platform, entry.parent, source, uploadKey(entry.platform + '\n' + secret),
        current, blocked, scope, entry.workspace, binding, group)
      if (task.target !== entry.target) throw new Error('replaced')
      if (blocked.has(entry.target)) throw new Error('pending')
      accept(task)
      this.attach(task, checkpoint)
      this.dormant.delete(id)
    } catch (err) {
      if (!attempt.cancelled && this.dormant.get(id) === checkpoint) {
        const reason = (err as Error).message
        if (reason === 'no-match') this.errors.set(id, '未找到可核实的相同文件，请检查目标目录')
        else if (reason === 'copy-history') this.errors.set(id, '无法保存核对结果，请检查设备存储空间')
        else this.errors.set(id, ['account', 'pending', 'copy-wifi', 'space', 'copy-changed', 'replaced', 'repeat', 'large'].includes(reason) ?
          uploadError(reason, false) : '无法核对原网盘和目录，请检查登录状态和网络')
      }
    } finally {
      if (pinned) await WifiAccess.release().catch(() => {})
      this.checking.delete(id)
    }
  }

  private erase(checkpoint: CopyCheckpoint): void {
    const id = checkpoint.entry.id
    this.transaction(() => {
      this.db.executeSync('DELETE FROM receipts WHERE job = ?', [id])
      this.db.executeSync('DELETE FROM copies WHERE id = ?', [id])
    })
    checkpoint.close()
    this.errors.delete(id)
    this.dormant.delete(id)
  }

  remove(id: string, acknowledge: boolean = false): boolean {
    const checked = this.checked.get(id)
    if (checked) return !acknowledge && visible(checked) && this.checked.delete(id)
    const checkpoint = this.dormant.get(id)
    if (!checkpoint || !visible(checkpoint.entry) || checkpoint.uncertain() !== acknowledge ||
      (acknowledge && this.checking.has(id))) return false
    this.pause(id)
    this.erase(checkpoint)
    if (acknowledge) this.blocked.release(id)
    return true
  }

  // Demote an expired binding to a dormant copy. No page callback, stale
  // credential or process-local source reader is reused after sign-in.
  retire(task: UploadTask): boolean {
    const checkpoint = this.live.get(task)
    if (!checkpoint || task.running || task.pending()) return false
    // Cleanup may fail after a single file was already acknowledged. Report
    // that failure, but never offer the user a second transfer of the file.
    const terminal = task.finished || !checkpoint.entry.folder && checkpoint.completed === 1
    if (terminal || task.removed && !checkpoint.uncertain()) this.erase(checkpoint)
    else {
      const id = checkpoint.entry.id
      this.dormant.set(id, checkpoint)
      if (!checkpoint.uncertain()) this.errors.set(id, task.snapshot().error)
    }
    this.live.delete(task)
    task.journal = undefined
    return !terminal
  }

  forget(): void {
    this.pause()
    for (const checkpoint of this.live.values()) checkpoint.close()
    this.transaction(() => {
      this.db.executeSync('DELETE FROM receipts')
      this.db.executeSync('DELETE FROM copies')
    })
    this.dormant.clear()
    this.live.clear()
    this.errors.clear()
    this.checked.clear()
    this.local?.forget()
  }
}
