// AGPL-3.0-only. Process-local matching of user selections to upload accounts.
// Only UploadRow snapshots reach ArkUI. Never expose a grant or a session.
import { fileIo as fs, hash } from '@kit.CoreFileKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import { CopyBinding } from '../AccountStore'
import { CopyJournal, CopySource, CopyNode, CopyPlan } from '../copy/CopySource'
import { copyByteLimit, UploadFile, UploadProgress, validName } from './UploadFile'
import { UploadNode, UploadSelection } from './UploadSelection'
import { sendFile, uploadError, reuseOriginal, supportsRapid } from './PersonalUpload'
import { UploadMeter, UploadSession, uploadAccess } from './UploadSession'

export interface UploadSlots {
  acquire: () => Promise<boolean>
  release: () => void
  cancel: () => void
  stopGroup: (reason: string) => void
}

export interface LocalJournal {
  begin(): void
  checked(digest: string): void
  submitting(): void
  declined(): void
  confirmed(): void
  uncertain(): boolean
}

// A single name can be held by a file and by a child of a separate folder
// upload. Only release the job that was checked, never the name itself.
export class UploadLocks {
  private owners: Map<string, Set<string>> = new Map()

  has(target: string): boolean { return this.owners.has(target) }

  hold(job: string, target: string): void {
    let jobs = this.owners.get(target)
    if (!jobs) {
      jobs = new Set<string>()
      this.owners.set(target, jobs)
    }
    jobs.add(job)
  }

  release(job: string): void {
    this.owners.forEach((jobs: Set<string>, target: string) => {
      if (jobs.delete(job) && !jobs.size) this.owners.delete(target)
    })
  }
}

// These failures affect only one file and have no outstanding write.
// A retry is always explicit. Authorization, quota, throttling, identity
// and uncertain receipts instead stop dispatching the whole directory.
const FILE_FAILURES: string[] = ['network', 'list', 'checksum', 'refused', 'reply', 'conflict', 'reserved', 'copy-network']
const GROUP_FAILURES: string[] = ['login', 'copy-login', 'account', 'rate-limit', 'flow', 'quota', 'verification']

function uploadFailure(message: string): string {
  if (/登录已过期|请重新登录网盘/.test(message)) return 'login'
  if (/请求过于频繁|服务限流|HTTP 429/.test(message)) return 'rate-limit'
  return message
}

export interface UploadRow {
  id: string
  platform: string
  parent: string
  name: string
  phase: string
  error: string
  done: number
  total: number
  files: number
  completed: number
  skipped: number
  folder: boolean
  copying: boolean
  ownerId: string
  active: boolean
  finished: boolean
  retryable: boolean
  uncertain: boolean
  checkable?: boolean
  acknowledge?: boolean
  reselect?: boolean
  detailCount?: number
  uploadRate?: number
  downloadRate?: number
}

export interface UploadDetail {
  index: number
  path: string
  status: string
  phase: string
  done: number
  total: number
  error: string
}

export interface UploadDetails {
  total: number
  items: UploadDetail[]
  rapid: number
  uploaded: number
  skipped: number
  failed: number
  uncertain: number
}

interface FileOutcome {
  directory: string
  name: string
  status: string
  phase: string
  method: string
  done: number
  total: number
  error: string
}

// Retain only relative names and scalar results. Never keep a CopyNode
// alive through this report: a node owns reader closures and share grants.
export class FolderReport {
  private rows: FileOutcome[] = []
  private nodes: WeakMap<CopyNode, FileOutcome> = new WeakMap()
  private current: () => boolean

  constructor(plan: CopyPlan, current: () => boolean, prior?: FolderReport) {
    this.current = current
    const parents = new Map<CopyNode, string>()
    for (const dir of plan.directories) {
      parents.set(dir, dir.parent ? (parents.get(dir.parent) ?? '') + dir.name + '/' : '')
    }
    for (const file of plan.files) {
      const total = file.source?.bytes ?? 0
      const previous = prior?.nodes.get(file)
      const completed = !!file.identity
      // A cold receipt says nothing about whether a remote reuse hit.
      const method = completed ? previous?.method ?? '' : ''
      const item: FileOutcome = { directory: file.parent ? parents.get(file.parent) ?? '' : '', name: file.name,
        status: completed ? 'success' : file.skipped ? 'skipped' : 'waiting',
        phase: completed ? method ? previous?.phase ?? '已完成' : '已完成' : file.skipped ? '同名跳过' : '等待传输',
        method, done: completed ? total : 0, total, error: '' }
      this.rows.push(item)
      this.nodes.set(file, item)
    }
  }

  valid(): boolean {
    try { return this.current() } catch { return false }
  }

  get count(): number { return this.rows.length }

  item(file: CopyNode): FileOutcome | undefined { return this.nodes.get(file) }

  page(offset: number, limit: number, status: string): UploadDetails | undefined {
    if (!this.valid() || !Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(limit) || limit < 1 ||
      !['', 'waiting', 'running', 'success', 'skipped', 'failed', 'uncertain'].includes(status)) return undefined
    const result: UploadDetails = { total: 0, items: [], rapid: 0, uploaded: 0, skipped: 0, failed: 0, uncertain: 0 }
    const max = Math.min(limit, 100)
    for (let i = 0; i < this.rows.length; i++) {
      const row = this.rows[i]
      if (row.method === 'rapid') result.rapid++
      else if (row.method === 'relay') result.uploaded++
      else if (row.status === 'skipped') result.skipped++
      else if (row.status === 'failed') result.failed++
      else if (row.status === 'uncertain') result.uncertain++
      if (status && status !== row.status) continue
      result.total++
      if (result.total <= offset || result.items.length >= max) continue
      result.items.push({ index: i, path: row.directory + row.name, status: row.status, phase: row.phase,
        done: row.done, total: row.total, error: row.error })
    }
    return result
  }
}

// A counter belongs to one RCP request or one verified source read.
// Never seed it from file progress: that includes rapid and resumed bytes.
class StreamRate {
  private total: number = 0
  private last: number = -1
  private changed: number = 0
  private start: number = 0
  private base: number = 0
  private rate: number = 0
  private closed: boolean = false

  sample(total: number, bytes: number): void {
    if (this.closed || (!this.total && total === 0 && bytes === 0)) return
    const now = Date.now()
    if (!Number.isSafeInteger(total) || total <= 0 || !Number.isSafeInteger(bytes) || bytes < 0 ||
      bytes >= total || bytes < this.last || (this.total !== 0 && total !== this.total) || now < this.changed) {
      this.closed = true
      return
    }
    if (bytes === this.last) return
    if (this.last < 0 || now - this.start >= 500) {
      this.rate = this.last < 0 ? 0 : Math.floor((bytes - this.base) * 1000 / (now - this.start))
      this.base = bytes
      this.start = now
    }
    this.total = total
    this.changed = now
    this.last = bytes
  }

  read(now: number): number {
    if (now < this.changed) this.closed = true
    if (this.closed || now - this.changed >= 2000 || !Number.isSafeInteger(this.rate)) return 0
    return this.rate
  }
}

export function copyCurrent(source: CopySource): boolean {
  try { return source.valid() } catch { return false }
}

export function uploadKey(value: string): string {
  const hashValue = hash.createHash('sha256')
  hashValue.update(new util.TextEncoder().encodeInto(value).buffer as ArrayBuffer)
  return hashValue.digest()
}

export function uploadTarget(scope: string, platform: string, workspace: string, parent: string, name: string): string {
  // Baidu parents are absolute paths. A child reached through a folder
  // selection must share its reservation with a direct pick at that path.
  const dir = platform === 'baidu' && parent === '/' ? '0' : parent
  const space = platform === 'baidu' ? '' : workspace
  return uploadKey(scope + '\n' + space + '\n' + dir + '\n' + name.normalize('NFC').toLowerCase())
}

export class UploadTask {
  readonly id: string
  lockOwner: string
  readonly platform: string
  readonly parent: string
  readonly name: string
  readonly folder: boolean
  readonly copying: boolean
  readonly target: string
  readonly ownerId: string
  journal?: CopyJournal
  local?: LocalJournal
  private account?: CopyBinding
  running: boolean = false
  queued: boolean = true
  removed: boolean = false
  finished: boolean = false
  uncertain: boolean = false
  private stopped: string = ''
  private resumeAfterDrain: boolean = false
  private phase: string = '排队中'
  private error: string = ''
  private done: number = 0
  private total: number
  private files: number
  private completed: number = 0
  private skipped: number = 0
  private verified: number = 0
  private binding: string
  readonly scope: string
  readonly group: number
  private workspace: string
  private blocked: UploadLocks
  private activeTarget: string = ''
  private reservations: Map<string, string> = new Map()
  private workers: Set<UploadTask> = new Set()
  private report?: FolderReport
  private retainReport: boolean = false
  private uploads: Set<StreamRate> = new Set()
  private incoming?: StreamRate
  private cancelWaiting?: () => void
  private interruptBatch?: (reason: string) => void
  private owner: () => boolean
  private selection?: UploadSelection
  private source?: CopySource
  private sourceCancelled: boolean = false
  private reuseId: string = ''
  private submittingMd5?: () => string
  private leaf?: CopySource
  private session?: UploadSession

  constructor(id: string, platform: string, parent: string, selection: UploadSelection | CopySource,
    binding: string, owner: () => boolean, blocked: UploadLocks, scope: string, workspace: string = '',
    account?: CopyBinding, group: number = 0, ownerId: string = '') {
    this.group = group
    this.account = account
    this.ownerId = account?.ownerId ?? ownerId
    this.scope = scope
    this.workspace = workspace
    this.id = id
    this.lockOwner = id
    this.platform = platform
    this.parent = parent
    this.binding = binding
    this.blocked = blocked
    if (selection instanceof UploadSelection) {
      this.copying = false
      this.selection = selection
      this.name = selection.root.name
      this.folder = selection.root.stat.isDirectory()
      this.total = selection.total
      this.files = selection.files.length
      this.owner = owner
    } else {
      const source: CopySource = selection
      this.copying = true
      this.source = source
      this.name = source.name
      this.folder = source.folder === true
      this.total = source.bytes
      this.files = this.folder ? 0 : 1
      this.owner = (): boolean => owner() && copyCurrent(source) &&
        source.name === this.name && (source.folder === true) === this.folder &&
        source.bytes === (this.folder ? 0 : this.total)
    }
    this.target = this.targetKey(parent, this.name)
  }

  private targetKey(parent: string, name: string): string {
    return uploadTarget(this.scope, this.platform, this.workspace, parent, name)
  }

  conflictsWith(other: UploadTask): boolean {
    if (this.scope !== other.scope) return false
    // A folder's concrete child targets aren't known until the remote tree
    // is bound. A direct file may refer to any one of those children.
    if (this.folder || other.folder || this.target === other.target) return true
    // The Lanzou web form has a fixed client-side WU_FILE_0 identifier.
    return this.platform === 'lanzou'
  }

  private addRates(row: UploadRow, now: number): void {
    if (!this.running || this.stopped || this.removed || (!this.incoming && !this.uploads.size) || !this.owner()) return
    const down = this.incoming?.read(now) ?? 0
    if (down) row.downloadRate = (row.downloadRate ?? 0) + down
    for (const meter of this.uploads) {
      const up = meter.read(now)
      if (up) row.uploadRate = (row.uploadRate ?? 0) + up
    }
  }

  snapshot(): UploadRow {
    let progress = this.done
    for (const worker of this.workers) progress += worker.done
    const row: UploadRow = { id: this.id, platform: this.platform, parent: this.parent, name: this.name, folder: this.folder,
      copying: this.copying, ownerId: this.ownerId,
      phase: this.phase, error: this.error, done: progress, total: this.total, files: this.files,
      completed: this.completed, skipped: this.skipped, active: this.running || this.queued, finished: this.finished,
      retryable: this.pending() && !this.queued && !this.running && !this.uncertain, uncertain: this.uncertain }
    const report = this.folderReport()
    if (report) row.detailCount = report.count
    if (this.running && !this.stopped && !this.removed) {
      const now = Date.now()
      this.addRates(row, now)
      for (const worker of this.workers) worker.addRates(row, now)
    }
    return row
  }

  folderReport(): FolderReport | undefined {
    if (this.report && (this.removed || !this.report.valid() || this.source && !this.owner())) this.report = undefined
    return this.report
  }

  pending(): boolean { return !!this.selection || !!this.source }

  restoreProgress(journal: CopyJournal, total: number, files: number): void {
    this.journal = journal
    if (!this.folder) return
    this.total = total
    this.files = files
    this.verified = journal.done
    this.done = journal.done
    this.completed = journal.completed
  }

  revoked(): boolean { return this.pending() && !this.owner() && this.stopped !== 'account' }

  networkInterrupted(): boolean {
    if (!this.source || !this.running || !!this.stopped || (!this.folder && this.completed > 0)) return false
    try {
      this.source.checkNetwork?.()
      for (const worker of this.workers) {
        if (worker.networkInterrupted()) return true
      }
      return false
    } catch { return true }
  }

  private cancelSource(): void {
    if (!this.source || this.sourceCancelled) return
    this.sourceCancelled = true
    if (this.leaf && this.leaf !== this.source) {
      try { this.leaf.cancel() } catch {}
    }
    try { this.source.cancel() } catch {}
  }

  dropCached(): void {
    // A queued retry may be waiting for its slot when the app backgrounds.
    // Discard its idle bytes without marking the next running source cancelled.
    if (this.source?.cached) this.source.cancel()
  }

  private forget(): void {
    this.dropCached()
    if (!this.retainReport || this.removed || ['login', 'copy-login', 'account', 'copy-changed'].includes(this.stopped)) {
      this.report = undefined
    }
    this.reservations.clear()
    this.binding = ''
    this.workspace = ''
    this.selection = undefined
    this.source = undefined
    this.account = undefined
    this.owner = () => false
  }

  stop(reason: string): void {
    if (reason === 'remove') this.removed = true
    if (reason !== 'background') this.resumeAfterDrain = false
    if (!this.pending() || (this.stopped && (reason === 'background' || reason === 'pause' && this.stopped !== 'background')) ||
      (this.copying && !this.folder && this.completed > 0)) return
    this.queued = false
    this.stopped = reason
    this.cancelWaiting?.()
    // Only the reporting child owns a pending receipt. Other children are
    // locked separately if their own sessions had already submitted.
    for (const worker of this.workers) worker.stop(reason === 'pending' ? 'stopped' : reason)
    this.session?.close(reason === 'account')
    this.cancelSource()
    if (this.running) {
      this.phase = '正在暂停'
      return
    }
    if (reason === 'account' || this.removed) {
      this.phase = '已停止'
      this.error = uploadError('account', false)
      this.forget()
    } else {
      this.phase = '已暂停'
      this.error = ''
    }
  }

  start(foregroundOnly: boolean = false): void {
    if (foregroundOnly && this.source?.manualResume) return
    // A quick pause / resume must not touch caches still in the old run.
    if (!foregroundOnly && this.running && this.stopped === 'pause') this.resumeAfterDrain = true
    if (!this.pending() || this.running || this.queued || this.uncertain || this.removed ||
      (foregroundOnly && this.stopped !== 'background' && !(this.resumeAfterDrain && this.stopped === 'pause'))) return
    if (!this.owner()) { this.stop('account'); return }
    this.resumeAfterDrain = false
    this.stopped = ''
    this.sourceCancelled = false
    this.phase = '排队中'
    this.done = this.verified
    this.error = ''
    this.queued = true
  }

  private check(): void {
    if (!this.owner()) throw new Error('account')
    if (this.stopped) throw new Error(this.stopped)
    if (this.networkInterrupted()) throw new Error('copy-wifi')
  }

  private async credentials(): Promise<string> {
    this.check()
    let value = ''
    try { value = await uploadAccess(this.platform, undefined, this.account) } catch {}
    this.check()
    if (!value || uploadKey(this.platform + '\n' + value) !== this.binding) throw new Error('account')
    return value
  }

  private openSession(node: UploadNode | CopyNode, cookie: string): UploadSession {
    return this.openTarget(node.parent?.remote ?? this.parent, node.name, cookie,
      this.platform === 'baidu' && node.parent ? node.parent.identity : this.workspace,
      this.journal ? node as CopyNode : undefined)
  }

  private openTarget(parent: string, name: string, cookie: string, workspace: string = this.workspace,
    node?: CopyNode): UploadSession {
    this.check()
    if (!parent) throw new Error('replaced')
    this.activeTarget = this.targetKey(parent, name)
    // A folder may hit a name reserved by another job. We have not
    // submitted this child, so it must not acquire a pending receipt.
    if (this.blocked.has(this.activeTarget)) throw new Error('reserved')
    this.session?.close()
    const local = this.local
    local?.begin()
    const session = new UploadSession(this.platform, parent, cookie, this.owner, workspace,
      this.source ? (): boolean => !this.networkInterrupted() : undefined, this.account)
    const journal = this.journal
    const address = this.activeTarget
    if (journal) {
      session.beforeSubmit = (): void => journal.submitting(node, address, node ? undefined : this.submittingMd5?.())
      session.afterDecline = (): void => journal.declined(node, address)
    }
    if (local) {
      session.beforeSubmit = (): void => local.submitting()
      session.afterDecline = (): void => local.declined()
    }
    session.reservation = this.reservations.get(this.activeTarget) ?? ''
    this.session = session
    return session
  }

  private async transfer(node: UploadNode, cookie: string, publish: () => void): Promise<string> {
    const session = this.openSession(node, cookie)
    await session.checkAccount()
    const handle = await node.open(() => this.check())
    try {
      return await this.send(session, handle, node.stat, cookie, publish)
    } catch (err) {
      this.beforeCleanup(err as Error)
      throw err as Error
    } finally {
      try { await fs.close(handle) } catch {}
    }
  }

  // Freezing dispatch must precede asynchronous file/cache cleanup. The
  // slot itself remains held until that cleanup has actually settled.
  private beforeCleanup(error: Error): void {
    const reason = uploadFailure(error?.message || '')
    if (GROUP_FAILURES.includes(reason)) this.interruptBatch?.(reason)
    else if (this.session?.submitted || reason === 'pending') this.interruptBatch?.('pending')
  }

  private async send(session: UploadSession, handle: fs.File, stat: fs.Stat,
    cookie: string, publish: () => void): Promise<string> {
    this.check()
    let sending = true
    const file = new UploadFile(handle, stat, () => this.check(), (p: UploadProgress) => {
      if (!sending || this.session !== session || this.stopped || !this.owner()) return
      if (p.phase !== '正在上传') this.uploads.clear()
      this.phase = p.phase
      const hashing = p.phase === '检查文件'
      if (hashing && p.total > 0) this.phase += ' ' + Math.floor(100 * p.done / p.total) + '%'
      this.done = this.verified + (hashing ? 0 : p.done)
      publish()
    }, this.leaf?.name)
    session.openMeter = (): UploadMeter => {
      const meter = new StreamRate()
      if (sending && this.session === session && !this.stopped) this.uploads.add(meter)
      return {
        sample: (total: number, sent: number): void => meter.sample(total, sent),
        close: (): void => { this.uploads.delete(meter) }
      }
    }
    this.submittingMd5 = (): string => file.originalMd5
    try {
      const local = this.local
      if (local) await file.verifyLocal(this.platform, (digest: string): void => local.checked(digest))
      this.check()
      return await sendFile(session, file, cookie)
    }
    finally {
      sending = false
      this.submittingMd5 = undefined
      session.openMeter = undefined
      this.uploads.clear()
    }
  }

  private async download(source: CopySource, session: UploadSession, publish: () => void,
    retry?: CopyBinding, cached: boolean = false): Promise<fs.File | undefined> {
    this.phase = source.pendingLength ? '核对文件大小' : source.cached ? '检查文件' : '正在下载'
    this.reuseId = ''
    this.done = this.verified
    publish()
    this.check()
    let last = 0
    let targetError = ''
    let attempted = false
    const reuse = async (md5: string): Promise<boolean> => {
      this.check()
      if (attempted || this.session !== session || this.done > this.verified || source.bytes <= 0) throw new Error('copy-reply')
      attempted = true
      this.phase = '正在秒传'
      publish()
      try {
        this.submittingMd5 = (): string => md5
        this.reuseId = await reuseOriginal(session, { name: source.name, size: source.bytes, md5 })
        this.check()
        if (!this.reuseId) {
          this.phase = '正在下载'
          publish()
        }
        return !!this.reuseId
      } catch (err) {
        targetError = (err as Error)?.message || 'reply'
        throw new Error(targetError)
      } finally { this.submittingMd5 = undefined }
    }
    const meter = new StreamRate()
    this.incoming = meter
    try {
      return await source.prepare(() => this.check(), (received: number) => {
        if (this.incoming !== meter || this.session !== session || this.stopped || this.phase !== '正在下载' || !this.owner()) return
        meter.sample(source.bytes, received)
        if (!Number.isSafeInteger(received) || received <= this.done - this.verified || received > source.bytes) return
        const now = Date.now()
        if (received !== source.bytes && now - last < 150) return
        last = now
        this.done = this.verified + received
        publish()
      }, !cached && supportsRapid(this.platform) ? reuse : undefined, (size: number): void => {
        this.check()
        if (this.folder || this.total || this.session !== session || !source.pendingLength ||
          !Number.isSafeInteger(size) || size <= 0) throw new Error('copy-reply')
        if (size > copyByteLimit(this.platform, deviceInfo.sdkApiVersion)) {
          targetError = 'large'
          throw new Error(targetError)
        }
        this.total = size
        this.phase = '正在下载'
      }, retry)
    } catch (err) {
      this.check()
      if (targetError) throw new Error(targetError)
      // Do not surface a source URL or let a read error masquerade as an
      // uncertain write at the destination.
      const reason = (err as Error)?.message ?? ''
      if (['copy-space', 'copy-changed', 'copy-reply', 'copy-save-first', 'copy-network', 'copy-wifi', 'copy-login', 'copy-denied',
        'account', 'rate-limit', 'stopped']
        .includes(reason)) throw new Error(reason)
      throw new Error('copy-network')
    } finally {
      if (this.incoming === meter) this.incoming = undefined
    }
  }

  private async relay(source: CopySource, publish: () => void, saved: (parent: string) => void,
    node?: CopyNode): Promise<void> {
    this.leaf = source
    let handle: fs.File | undefined
    // The journal only exists for personal copies with two verified owners.
    const retry = !node && !this.folder && source === this.source && this.journal ? this.account : undefined
    const cached = source.cached === true
    let sending = false
    let retain = false
    try {
      this.phase = '检查目标目录'
      publish()
      const cookie = await this.credentials()
      const session = node ? this.openSession(node, cookie) : this.openTarget(this.parent, source.name, cookie)
      if (!await session.copyVacancy(source.name, !!node) && node) {
        this.check()
        node.skipped = true
        this.skipped++
        this.total -= source.bytes
        return
      }
      await session.checkAccount()
      if (cached) {
        if (!retry) throw new Error('account')
        await session.assertBoundAccount()
      }
      handle = await this.download(source, session, publish, retry, cached)
      session.check()
      if (source.pendingLength || source.bytes <= 0) throw new Error('copy-reply')
      let identity = this.reuseId
      if (handle && !identity) {
        const stat = await fs.stat(handle.fd)
        this.check()
        if (!stat.isFile() || stat.isSymbolicLink() || stat.size !== source.bytes) throw new Error('copy-changed')
        if (cached && !source.matchesCache?.(stat)) throw new Error('copy-changed')
        session.check()
        // A miss returns to the verified relay. Recheck both accounts and
        // the original target name before sending any local bytes.
        const access = await this.credentials()
        sending = true
        identity = await this.send(session, handle, stat, access, publish)
        sending = false
      } else if (!identity || handle || !session.submitted) throw new Error('copy-reply')
      if (!identity) throw new Error('receipt')
      this.journal?.confirmed(node, this.activeTarget, identity, source.bytes)
      if (node) node.identity = identity
      session.submitted = false
      this.completed++
      this.verified += source.bytes
      this.done = this.verified
      saved(session.parent)
    } catch (err) {
      retain = sending && (err as Error)?.message === 'network'
      this.beforeCleanup(err as Error)
      throw err as Error
    } finally {
      if (!this.owner() || this.networkInterrupted()) this.cancelSource()
      let failed = false
      if (handle) {
        try { await fs.close(handle) } catch { failed = true }
      }
      const session = this.session
      const safe = retain && !failed && !this.stopped && !this.removed && !this.uncertain &&
        !this.sourceCancelled && !!session && !session.submitted && !session.reservation && this.owner()
      try { await source.dispose(safe ? retry : undefined) } catch { failed = true }
      this.leaf = undefined
      if (failed) throw new Error('copy-cleanup')
    }
  }

  private async bindDirectory(dir: CopyNode | UploadNode, cookie: string, saved: (parent: string) => void,
    destinations: Set<string>): Promise<void> {
    const session = this.openSession(dir, cookie)
    const result = await session.directory(dir.name, dir.identity)
    const identity = this.platform === 'baidu' ? result.grant ?? '' : result.id
    if (!identity || destinations.has(identity) || (dir.remote && dir.remote !== result.id)) throw new Error('replaced')
    destinations.add(identity)
    const created = session.submitted
    this.journal?.confirmed(dir as CopyNode, this.activeTarget, identity, 0)
    dir.remote = result.id
    dir.identity = identity
    session.submitted = false
    if (created) saved(session.parent)
  }

  private preflight(plan: CopyPlan): void {
    // A large or unavailable last child must not leave half a new directory
    // on the destination. No target I/O starts until the whole plan is safe.
    const limit = copyByteLimit(this.platform, deviceInfo.sdkApiVersion)
    const folders = new Map<CopyNode, Set<string>>()
    for (const dir of plan.directories) {
      if (!validName(dir.name) || folders.has(dir) || (dir.parent ? !folders.has(dir.parent) :
        folders.size !== 0 || dir.name !== this.name)) throw new Error('copy-changed')
      if (dir.parent) this.reserveName(folders.get(dir.parent), dir.name)
      folders.set(dir, new Set<string>())
    }
    if (!folders.size) throw new Error('copy-changed')
    let bytes = 0
    let skipped = 0
    let count = 0
    let verified = 0
    let completed = 0
    for (const node of plan.files) {
      const file = node.source
      if (!node.parent || !folders.has(node.parent) || !file || file.folder || !validName(file.name) ||
        file.name !== node.name || !Number.isSafeInteger(file.bytes) || file.bytes <= 0) throw new Error('copy-reply')
      this.reserveName(folders.get(node.parent), node.name)
      if (file.bytes > limit) throw new Error('large')
      if (!copyCurrent(file)) throw new Error('account')
      bytes += file.bytes
      if (node.skipped) {
        skipped += file.bytes
        count++
      } else if (node.identity) {
        verified += file.bytes
        completed++
      }
    }
    if (!Number.isSafeInteger(bytes) || bytes !== plan.total || verified !== this.verified ||
      completed !== this.completed || count !== this.skipped) throw new Error('copy-changed')
    this.total = bytes - skipped
    this.files = plan.files.length
  }

  private reserveName(names: Set<string> | undefined, name: string): void {
    const folded = name.normalize('NFC').toLowerCase()
    if (!names || names.has(folded)) throw new Error('duplicate')
    names.add(folded)
  }

  private rememberWrite(worker: UploadTask, reason: string): void {
    // A pending Drive v1 reservation belongs to one exact child. Multiple
    // interrupted siblings may each have a different server-issued ID.
    if (worker.session?.reservation && worker.activeTarget) {
      this.reservations.set(worker.activeTarget, worker.session.reservation)
    }
    if (!worker.session?.submitted && !worker.local?.uncertain() && reason !== 'pending') return
    this.uncertain = true
    this.blocked.hold(this.lockOwner, this.target)
    if (worker.activeTarget) this.blocked.hold(this.lockOwner, worker.activeTarget)
  }

  private async localFile(node: UploadNode, cookie: string, publish: () => void,
    saved: (parent: string) => void): Promise<void> {
    node.identity = await this.transfer(node, cookie, publish)
    if (!node.identity) throw new Error('receipt')
    this.local?.confirmed()
    if (this.session) this.session.submitted = false
    this.completed++
    this.verified += node.stat.size
    this.done = this.verified
    saved(node.parent?.remote ?? this.parent)
  }

  private async folderFiles(files: (UploadNode | CopyNode)[], cookie: string, slots: UploadSlots,
    publish: () => void, saved: (parent: string) => void, selection?: UploadSelection): Promise<void> {
    this.session?.close()
    this.session = undefined
    this.activeTarget = ''
    let firstFailure = ''
    let next = 0
    // CopyTree has a single reader for path revalidation. Only this short
    // step is serialized. Each leaf owns its session, cache and progress.
    let checking: Promise<void> = Promise.resolve()
    const run = async (): Promise<void> => {
      while (!this.stopped && next < files.length) {
        const node = files[next++]
        if (!await slots.acquire()) return
        let worker: UploadTask | undefined
        let confirmed = ''
        const detail = selection ? undefined : this.report?.item(node as CopyNode)
        let failure = ''
        try {
          this.check()
          const item = selection ?? (node as CopyNode).source
          if (!item) throw new Error('copy-changed')
          const child = new UploadTask(this.id, this.platform, this.parent, item, this.binding,
            this.owner, this.blocked, this.scope, this.workspace, this.account, this.group, this.ownerId)
          worker = child
          child.queued = false
          child.running = true
          child.journal = this.journal
          child.reservations = this.reservations
          child.interruptBatch = this.interruptBatch
          this.workers.add(child)
          if (detail) {
            detail.status = 'running'
            detail.phase = '核对源文件'
          }
          const changed = (): void => {
            if (this.stopped) return
            this.phase = child.phase
            if (detail) {
              detail.phase = child.phase
              detail.done = child.done
            }
            publish()
          }
          const received = (parent: string): void => { confirmed = parent }
          if (selection) {
            await child.localFile(node as UploadNode, cookie, changed, received)
          } else {
            const entry = node as CopyNode
            const verify = checking.then(async (): Promise<void> => {
              this.check()
              await entry.verify(() => this.check())
            })
            checking = verify.catch(() => {})
            await verify
            this.check()
            if (!entry.source || entry.source !== child.source || entry.source.name !== entry.name ||
              !copyCurrent(entry.source)) throw new Error('copy-changed')
            await child.relay(entry.source, changed, received, entry)
          }
        } catch (err) {
          const reason = uploadFailure((err as Error)?.message || 'stopped')
          failure = reason
          if (worker) this.rememberWrite(worker, reason)
          if (reason === 'copy-cleanup' || !this.stopped || this.stopped === 'background' && GROUP_FAILURES.includes(reason)) {
            if (!this.uncertain && (FILE_FAILURES.includes(reason) || reason === 'copy-denied')) {
              firstFailure = firstFailure || reason
            } else {
              this.stop(reason)
              if (GROUP_FAILURES.includes(reason)) slots.stopGroup(reason)
            }
          }
        } finally {
          if (detail) this.recordOutcome(detail, worker, failure)
          if (worker) {
            worker.session?.close()
            this.workers.delete(worker)
            this.completed += worker.completed
            this.verified += worker.verified
            this.done = this.verified
            this.skipped += worker.skipped
            if (worker.skipped) this.total -= worker.source?.bytes ?? 0
            if (worker.completed) this.reservations.delete(worker.activeTarget)
          }
          if (confirmed) saved(confirmed)
          publish()
          slots.release()
        }
      }
    }
    // Bound the waiters even for large trees. The global budget may grow
    // while these workers are waiting, but Lanzou has a single form ID.
    const running: Promise<void>[] = []
    const count = Math.min(files.length, this.platform === 'lanzou' ? 1 : 8)
    for (let i = 0; i < count; i++) running.push(run())
    await Promise.all(running)
    if (firstFailure && this.stopped === 'background') this.stopped = firstFailure
    this.check()
    if (firstFailure) throw new Error(firstFailure)
  }

  private recordOutcome(item: FileOutcome, worker: UploadTask | undefined, reason: string): void {
    if (worker?.completed) {
      item.status = 'success'
      item.method = worker.reuseId ? 'rapid' : 'relay'
      item.phase = worker.reuseId ? '已秒传' : '中转完成'
      item.done = item.total
    } else if (worker?.skipped) {
      item.status = 'skipped'
      item.phase = '同名跳过'
      item.done = 0
    } else if (worker?.session?.submitted || reason === 'pending') {
      item.status = 'uncertain'
      item.phase = '结果未确认'
      item.error = uploadError('pending', true)
    } else if (['pause', 'background', 'cancel', 'stopped', 'remove'].includes(reason)) {
      item.status = 'waiting'
      item.phase = '已暂停'
      item.done = 0
    } else {
      item.status = 'failed'
      item.phase = '复制失败'
      item.error = uploadError(reason, false)
    }
  }

  private async tree(source: CopySource, publish: () => void, saved: (parent: string) => void,
    slots: UploadSlots): Promise<void> {
    if (!source.scan) throw new Error('copy-reply')
    let previous = this.report
    this.report = undefined
    const guard = (): void => this.check()
    try {
      this.phase = '检查文件夹'
      publish()
      await this.credentials()
      const plan = await source.scan(guard)
      if (this.journal) {
        this.journal.apply(plan)
        this.verified = this.journal.done
        this.completed = this.journal.completed
        this.done = this.verified
      }
      this.preflight(plan)
      const cookie = await this.credentials()
      this.phase = '检查目标目录'
      publish()
      const destinations = this.destinationIds()
      // Recheck every previous receipt before creating any missing siblings.
      for (const dir of plan.directories) {
        if (!dir.identity) continue
        await dir.verify(guard)
        await this.bindDirectory(dir, cookie, saved, destinations)
      }
      let prior: CopyNode | undefined
      let verifier: UploadSession | undefined
      for (const node of plan.files) {
        if (!node.identity || !node.source) continue
        if (!verifier || prior !== node.parent) {
          verifier = this.openSession(node, cookie)
          prior = node.parent
        }
        const digest = node.source.verifiedDigest || node.source.origin?.()?.item.md5 || ''
        await verifier.verifyCompleted(node.name, node.source.bytes, node.identity, digest)
      }
      for (const dir of plan.directories) {
        if (dir.identity) continue
        await dir.verify(guard)
        await this.bindDirectory(dir, cookie, saved, destinations)
      }
      this.check()
      if (this.account && plan.files.length) {
        this.report = new FolderReport(plan, this.account.valid, previous)
        // Share and family rights belong to the live reader, not a durable
        // file list. Drop their relative names when that reader is released.
        this.retainReport = !!source.origin?.()
        previous = undefined
        publish()
      }
      const pending = plan.files.filter((node: CopyNode) => !node.identity && !node.skipped)
      await this.folderFiles(pending, cookie, slots, publish, saved)
    } finally {
      try { await source.dispose() } catch { throw new Error('copy-cleanup') }
    }
  }

  private destinationIds(): Set<string> {
    return new Set<string>([this.platform === 'baidu' ? this.workspace : this.parent])
  }

  private async process(plan: UploadSelection, publish: () => void, saved: (parent: string) => void,
    slots: UploadSlots): Promise<void> {
    const guard = (): void => this.check()
    this.phase = this.folder ? '检查文件夹' : '检查文件'
    publish()
    await this.credentials()
    await plan.scan(guard)
    this.total = plan.total
    this.files = plan.files.length
    this.skipped = plan.skipped
    publish()
    // Re-resolve the original parent chain and completed IDs on every retry.
    // A replaced directory must never redirect a previously queued file.
    const cookie = await this.credentials()
    const destinations = this.destinationIds()
    for (const dir of plan.directories) {
      await dir.checkPath(guard)
      await this.bindDirectory(dir, cookie, saved, destinations)
    }
    // The breadth-first snapshot groups children of each directory together.
    let prior: UploadNode | undefined
    let verifier: UploadSession | undefined
    for (const node of plan.files) {
      if (!node.identity) continue
      if (!verifier || prior !== node.parent) {
        verifier = this.openSession(node, cookie)
        prior = node.parent
      }
      await verifier.verifyCompleted(node.name, node.stat.size, node.identity)
    }
    const pending = plan.files.filter((node: UploadNode) => !node.identity)
    if (this.folder) await this.folderFiles(pending, cookie, slots, publish, saved, plan)
    else if (pending.length) await this.localFile(pending[0], cookie, publish, saved)
    this.check()
  }

  async run(publish: () => void, saved: (parent: string) => void, slots: UploadSlots): Promise<void> {
    const plan = this.selection
    const source = this.source
    if ((!plan && !source) || !this.queued || this.running || this.removed) return
    this.queued = false
    this.running = true
    this.cancelWaiting = slots.cancel
    this.interruptBatch = (reason: string): void => {
      if (!this.stopped || this.stopped === 'background') this.stop(reason)
      if (GROUP_FAILURES.includes(reason)) slots.stopGroup(reason)
    }
    let acquired = false
    try {
      if (!this.folder) {
        acquired = await slots.acquire()
        this.check()
        if (!acquired) throw new Error('stopped')
      }
      if (plan) await this.process(plan, publish, saved, slots)
      else if (source && this.folder) await this.tree(source, publish, saved, slots)
      else if (source) await this.relay(source, publish, saved)
      this.finished = true
      this.phase = !this.folder && this.reuseId ? '已秒传' : this.skipped && this.copying && !this.completed ?
        '全部已跳过' : '已完成'
      this.forget()
    } catch (err) {
      const failure = uploadFailure((err as Error)?.message ?? '')
      // Never resume a paused relay if the previous attempt's temporary
      // handle or cache could not be released.
      const reason = !this.owner() ? 'account' : failure === 'copy-cleanup' || GROUP_FAILURES.includes(failure) ?
        failure : this.stopped || failure
      if (GROUP_FAILURES.includes(reason)) {
        this.stopped = reason
        slots.stopGroup(reason)
      }
      this.rememberWrite(this, failure)
      if (this.uncertain) {
        this.phase = '结果未确认'
        this.error = (reason === 'login' ? '登录已过期。' : '') + uploadError('pending', true)
        this.forget()
      } else if (this.removed) {
        this.forget()
      } else if (reason === 'pause' || reason === 'background') {
        this.phase = '已暂停'
        this.done = this.verified
      } else {
        this.phase = this.copying ? '复制失败' : '上传失败'
        this.done = this.verified
        this.error = reason === 'copy-history' ? '无法保存复制进度，请检查设备存储空间' :
          reason === 'local-history' ? '无法保存上传进度，请检查设备存储空间' : uploadError(reason, false)
        if (!FILE_FAILURES.includes(reason) && !['quota', 'flow', 'rate-limit', 'copy-space', 'copy-wifi'].includes(reason)) {
          this.forget()
        }
      }
    } finally {
      this.session?.close()
      this.session = undefined
      this.cancelWaiting = undefined
      this.interruptBatch = undefined
      if (acquired) slots.release()
      this.running = false
    }
  }
}
