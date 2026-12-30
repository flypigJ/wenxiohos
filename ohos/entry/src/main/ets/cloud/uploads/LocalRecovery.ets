// AGPL-3.0-only. A dormant upload can be resumed only by selecting its
// original again. The encrypted journal has no local path or picker grant.
import { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { relationalStore } from '@kit.ArkData'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { AccountStore } from '../AccountStore'
import { DriveLogin } from '../DriveLogin'
import { DriveFile } from '../Files'
import { Personal } from '../Personal'
import { uploadSupported, validName, validParent } from './UploadFile'
import { UploadLocation, uploadLocation } from './UploadLocation'
import { uploadError } from './PersonalUpload'
import { UploadSelection } from './UploadSelection'
import { uploadAccess, uploadParent } from './UploadSession'
import { LocalJournal, UploadLocks, UploadRow, UploadTask, uploadKey } from './UploadTask'

interface LocalRecord {
  id: string
  platform: string
  owner: string
  principal: string
  target: string
  workspace: string
  spaceRoot: boolean
  trail: string[]
  name: string
  size: number
  original: string
  proof: string
  pending: boolean
}

const LOCAL_ID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i
const LOCAL_HASH = /^[a-f0-9]{64}$/i

function localShape(entry: LocalRecord): boolean {
  if (!entry || typeof entry.id !== 'string' || typeof entry.platform !== 'string' ||
    typeof entry.owner !== 'string' || typeof entry.name !== 'string' || typeof entry.workspace !== 'string' ||
    !Array.isArray(entry.trail)) return false
  const scoped = entry.platform === 'ctfile' || (entry.platform === 'baidu' && entry.trail.length > 0)
  return entry.id.startsWith('local-') && LOCAL_ID.test(entry.id.slice(6)) &&
    uploadSupported(entry.platform) && LOCAL_ID.test(entry.owner) && typeof entry.spaceRoot === 'boolean' &&
    (scoped ? /^[1-9]\d{0,31}$/.test(entry.workspace) : entry.workspace === '') &&
    entry.trail.length <= 65 && (!entry.spaceRoot || entry.trail.length > 0) &&
    entry.trail.every((item: string) => typeof item === 'string' && LOCAL_HASH.test(item)) &&
    validName(entry.name) && Number.isSafeInteger(entry.size) && entry.size > 0 && typeof entry.pending === 'boolean' &&
    [entry.principal, entry.target, entry.original, entry.proof].every((item: string) =>
      typeof item === 'string' && LOCAL_HASH.test(item))
}

function localOwner(entry: LocalRecord): boolean {
  return AccountStore.ownerId(entry.platform) === entry.owner
}

function localPrincipal(id: string, platform: string, owner: string, subject: string): string {
  return subject ? uploadKey(JSON.stringify([id, platform, owner, subject])) : ''
}

function localOriginal(id: string, name: string, stat: fs.Stat): string {
  if (!stat.ino || stat.mtimeNs === undefined || stat.ctimeNs === undefined) return ''
  return uploadKey(JSON.stringify([id, name, stat.size, String(stat.ino), String(stat.mtimeNs), String(stat.ctimeNs)]))
}

// A Baidu directory's grant is its immutable fs_id. Neither its path nor
// the names of any ancestors need to leave the foreground task.
function localFolder(id: string, platform: string, row: DriveFile, directoryId: string): string {
  if (platform === 'aliyun' && row.space && row.id === row.spaceId) return uploadKey(id + '\n' + row.id)
  return uploadKey(JSON.stringify([id, row.id, row.name, !!row.space, row.spaceId ?? '', directoryId]))
}

class LocalProgress implements LocalJournal {
  private db: relationalStore.RdbStore
  private entry: LocalRecord
  private current: () => boolean
  private verified: boolean = false
  private complete: boolean = false

  constructor(db: relationalStore.RdbStore, entry: LocalRecord, current: () => boolean) {
    this.db = db
    this.entry = entry
    this.current = current
  }

  private save(proof: string, pending: boolean): void {
    const entry = this.entry
    const old = entry.proof
    const prior = entry.pending
    entry.proof = proof
    entry.pending = pending
    try {
      if (!localShape(entry)) throw new Error('local-history')
      this.db.executeSync('INSERT OR REPLACE INTO local_uploads (id, state) VALUES (?, ?)',
        [entry.id, JSON.stringify(entry)])
    } catch {
      entry.proof = old
      entry.pending = prior
      throw new Error('local-history')
    }
  }

  begin(): void {
    if (!this.current() || this.complete) throw new Error('account')
    if (this.entry.pending) throw new Error('pending')
    this.verified = false
  }

  checked(digest: string): void {
    const e = this.entry
    if (!this.current() || this.complete) throw new Error('account')
    if (this.verified || !LOCAL_HASH.test(digest) || e.pending) throw new Error('changed')
    const proof = uploadKey(JSON.stringify([e.id, e.target, e.principal, e.original, e.name, e.size,
      e.workspace, e.spaceRoot, e.trail, digest]))
    if (e.proof && e.proof !== proof) throw new Error('changed')
    if (!e.proof) this.save(proof, false)
    this.verified = true
  }

  submitting(): void {
    if (!this.current() || this.complete) throw new Error('account')
    if (!this.verified) throw new Error('changed')
    if (!this.entry.pending) this.save(this.entry.proof, true)
  }

  declined(): void {
    if (!this.complete && this.current() && this.entry.pending) this.save(this.entry.proof, false)
  }

  confirmed(): void {
    if (!this.current() || !this.verified || !this.entry.pending) throw new Error('receipt')
    try { this.db.executeSync('DELETE FROM local_uploads WHERE id = ?', [this.entry.id]) }
    catch { throw new Error('local-history') }
    this.complete = true
    this.entry.pending = false
    this.entry.proof = ''
  }

  uncertain(): boolean { return this.entry.pending }
}

class LocalAttempt {
  id: string
  current: () => boolean
  picking: boolean = true
  stopped: boolean = false
  drive?: Personal
  private abort?: () => void
  constructor(id: string, current: () => boolean) {
    this.id = id
    this.current = current
  }

  cancel(): void {
    if (this.stopped) return
    this.stopped = true
    this.abort?.()
    this.drive?.close()
  }

  // A cancelled provider operation can finish long after the user has
  // left the page. Free the picker slot now and fence its late callbacks.
  async waiting<T>(operation: Promise<T>): Promise<T> {
    try {
      return await new Promise<T>((resolve, reject) => {
        this.abort = () => reject(new Error('stopped'))
        operation.then(resolve, reject)
        if (this.stopped) this.abort()
      })
    } finally { this.abort = undefined }
  }

  async resolve(entry: LocalRecord, guard: () => void): Promise<DriveFile[]> {
    const p = entry.platform
    const drive = await DriveLogin.open(p)
    if (!drive) throw new Error('account')
    this.drive = drive
    try {
      guard()
      await drive.connect(false, p === 'ctfile' ? entry.workspace : undefined)
      guard()
      if (p === 'ctfile' && drive.uploadSpace() !== entry.workspace) throw new Error('space')
      const trail: DriveFile[] = []
      let parent = entry.spaceRoot ? '@spaces' : '0'
      for (const expected of entry.trail) {
        const rows = await drive.list(parent)
        guard()
        const matches = rows.filter((row: DriveFile) => row.folder && !row.readOnly &&
          localFolder(entry.id, p, row, p === 'baidu' ? row.grant ?? '' : '') === expected)
        if (matches.length !== 1 || rows.filter((row: DriveFile) => row.folder && row.id === matches[0].id).length !== 1) {
          throw new Error('replaced')
        }
        trail.push(matches[0])
        parent = matches[0].id
      }
      if (!validParent(p, parent)) throw new Error('replaced')
      const rows = await drive.list(parent)
      guard()
      const subject = await drive.identify()
      guard()
      if (localPrincipal(entry.id, p, entry.owner, subject) !== entry.principal) throw new Error('account')
      if (p === 'baidu' && entry.workspace) {
        await drive.verifyDestination(parent, entry.workspace)
        guard()
      }
      const folded = entry.name.normalize('NFC').toLowerCase()
      if (rows.some((row: DriveFile) => row.name.normalize('NFC').toLowerCase() === folded)) throw new Error('duplicate')
      return trail
    } finally {
      drive.close()
      this.drive = undefined
    }
  }
}

export class LocalRecovery {
  private db: relationalStore.RdbStore
  private blocked: UploadLocks
  private dormant: Map<string, LocalRecord> = new Map()
  private owners: WeakMap<UploadTask, LocalRecord> = new WeakMap()
  private errors: Map<string, string> = new Map()
  private attempt?: LocalAttempt

  private constructor(db: relationalStore.RdbStore, blocked: UploadLocks) {
    this.db = db
    this.blocked = blocked
  }

  static async open(db: relationalStore.RdbStore, blocked: UploadLocks): Promise<LocalRecovery> {
    const local = new LocalRecovery(db, blocked)
    await db.executeSql('CREATE TABLE IF NOT EXISTS local_uploads (id TEXT PRIMARY KEY, state TEXT NOT NULL)')
    const rows = await db.querySql('SELECT id, state FROM local_uploads ORDER BY rowid')
    try {
      while (rows.goToNextRow()) {
        const entry = JSON.parse(rows.getString(1)) as LocalRecord
        if (!localShape(entry) || entry.id !== rows.getString(0)) throw new Error('local-history')
        if (entry.pending) blocked.hold(entry.id, entry.target)
        local.dormant.set(entry.id, entry)
      }
    } finally { rows.close() }
    return local
  }

  private attach(task: UploadTask, entry: LocalRecord): void {
    const current = AccountStore.watching(entry.platform)
    this.owners.set(task, entry)
    task.lockOwner = entry.id
    task.local = new LocalProgress(this.db, entry, (): boolean =>
      !task.removed && this.owners.get(task) === entry && current() && localOwner(entry))
  }

  // Registration performs no picker I/O. The first complete, verified digest
  // makes the job recoverable before its first possible submission.
  track(task: UploadTask, stat: fs.Stat, workspace: string, location: UploadLocation): void {
    const platform = task.platform
    const owner = task.ownerId
    if (task.folder || task.copying || !LOCAL_ID.test(owner) || owner !== location.owner ||
      !AccountStore.canRelogin(platform, owner)) return
    const id = 'local-' + util.generateRandomUUID(true)
    const principal = localPrincipal(id, platform, owner, AccountStore.active(platform)?.subject ?? '')
    const original = localOriginal(id, task.name, stat)
    if (!principal || !original) return
    const trail: string[] = []
    let spaceRoot = location.path[0]?.space === true
    if (platform === 'aliyun' && !spaceRoot) {
      spaceRoot = true
      trail.push(uploadKey(id + '\n' + location.workspace))
    }
    for (let i = 0; i < location.path.length; i++) {
      trail.push(localFolder(id, platform, location.path[i], location.directoryIds[i] ?? ''))
    }
    this.attach(task, { id, platform, owner, principal, target: task.target, workspace, spaceRoot,
      trail, name: task.name, size: stat.size, original, proof: '', pending: false })
  }

  shows(task: UploadTask): boolean {
    if (!task.copying && task.ownerId && AccountStore.ownerId(task.platform) !== task.ownerId) return false
    const entry = this.owners.get(task)
    return !entry || localOwner(entry)
  }

  has(id: string): boolean { return this.dormant.has(id) }

  hasTarget(target: string): boolean {
    for (const entry of this.dormant.values()) if (entry.target === target) return true
    return false
  }

  rows(): UploadRow[] {
    const results: UploadRow[] = []
    for (const e of this.dormant.values()) {
      if (!localOwner(e)) continue
      const active = this.attempt?.id === e.id
      results.push({ id: e.id, name: e.name, platform: e.platform, ownerId: e.owner, parent: '', folder: false,
        copying: false, total: e.size, done: 0, completed: 0, skipped: 0, files: 1, finished: false, active,
        uncertain: e.pending, acknowledge: e.pending && !active, reselect: !e.pending, retryable: !active && !e.pending,
        phase: active ? this.attempt?.picking ? '选择原文件' : '核对文件和网盘' : e.pending ? '结果未确认' : '上传已中断',
        error: active ? '' : e.pending ? uploadError('pending', true) : this.errors.get(e.id) ?? '' })
    }
    return results.reverse()
  }

  pause(id?: string): void {
    if (!id || this.attempt?.id === id) this.attempt?.cancel()
  }

  refresh(): void {
    if (this.attempt && !this.attempt.current()) this.attempt.cancel()
  }

  background(): void {
    // The native picker itself can temporarily obscure the ability.
    if (!this.attempt?.picking) this.pause()
  }

  async reselect(id: string, context: common.UIAbilityContext, group: number, foreground: () => boolean, notify: () => void,
    accept: (task: UploadTask, location: UploadLocation) => void): Promise<void> {
    const e = this.dormant.get(id)
    if (this.attempt || !e || e.pending || !localOwner(e) || !foreground()) return
    const current = AccountStore.watching(e.platform)
    const attempt = new LocalAttempt(id, current)
    this.attempt = attempt
    this.errors.delete(id)
    const guard = (): void => {
      if (!foreground() || attempt.stopped || this.dormant.get(id) !== e) throw new Error('stopped')
      if (!current() || !localOwner(e)) throw new Error('account')
      if (this.blocked.has(e.target)) throw new Error('pending')
    }
    try {
      guard()
      if (!AccountStore.canRelogin(e.platform, e.owner) ||
        localPrincipal(id, e.platform, e.owner, AccountStore.active(e.platform)?.subject ?? '') !== e.principal) {
        throw new Error('account')
      }
      const options = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      const picked = await new picker.DocumentViewPicker(context).select(options)
      attempt.picking = false
      if (!picked.length) return
      for (let i = 0; i < 20 && !foreground() && !attempt.stopped; i++) {
        await new Promise<void>((resolve) => setTimeout(resolve, 50))
      }
      guard()
      if (picked.length !== 1) throw new Error('changed')
      notify()
      const selected = await UploadSelection.inspect(picked[0], false, guard)
      guard()
      if (selected.root.name !== e.name || selected.total !== e.size ||
        localOriginal(id, selected.root.name, selected.root.stat) !== e.original) throw new Error('changed')
      const path = await attempt.waiting(attempt.resolve(e, guard))
      guard()
      const parent = path.length ? path[path.length - 1].id : '0'
      const location = uploadLocation(e.platform, e.owner, parent, e.workspace, path)
      if (!location) throw new Error('replaced')
      const secret = await attempt.waiting(uploadAccess(e.platform))
      guard()
      if (!secret) throw new Error('login')
      if (await attempt.waiting(uploadParent(e.platform, parent, secret)) !== parent) throw new Error('replaced')
      guard()
      const scope = uploadKey(e.platform + '\n' + e.owner)
      const task = new UploadTask(id, e.platform, parent, selected, uploadKey(e.platform + '\n' + secret),
        current, this.blocked, scope, e.workspace, undefined, group, e.owner)
      if (task.target !== e.target) throw new Error('replaced')
      this.attach(task, e)
      accept(task, location)
      this.dormant.delete(id)
    } catch (err) {
      if (this.dormant.get(id) !== e || attempt.stopped || !current()) return
      const reason = (err as Error).message
      if (reason === 'stopped') return
      const known = ['changed', 'account', 'duplicate', 'pending', 'replaced', 'space', 'login', 'repeat']
      this.errors.set(id, reason === 'changed' ? '请重新选择原文件' :
        known.includes(reason) ? uploadError(reason, false) : '未能核对原文件和目标目录，请重试')
    } finally { this.attempt = undefined }
  }

  private erase(entry: LocalRecord): void {
    this.db.executeSync('DELETE FROM local_uploads WHERE id = ?', [entry.id])
    this.dormant.delete(entry.id)
    this.errors.delete(entry.id)
  }

  remove(id: string, acknowledge: boolean = false): void {
    const entry = this.dormant.get(id)
    if (entry && localOwner(entry) && entry.pending === acknowledge && !(acknowledge && this.attempt?.id === id)) {
      this.pause(id)
      this.erase(entry)
      if (acknowledge) this.blocked.release(id)
    }
  }

  retire(task: UploadTask): boolean {
    const entry = this.owners.get(task)
    if (!entry || task.running || task.pending()) return false
    // Stopping a live upload never acknowledges an as-yet unseen receipt.
    if (task.removed && !entry.pending) this.erase(entry)
    else if (!task.finished && entry.proof) {
      this.dormant.set(entry.id, entry)
      if (!entry.pending) this.errors.set(entry.id, task.snapshot().error)
    }
    task.local = undefined
    return this.dormant.has(entry.id)
  }

  forget(): void {
    this.pause()
    this.owners = new WeakMap()
    this.db.executeSync('DELETE FROM local_uploads')
    this.dormant.clear()
    this.errors.clear()
  }
}
