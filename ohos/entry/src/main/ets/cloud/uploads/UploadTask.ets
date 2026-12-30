// AGPL-3.0-only. Process-local matching of user selections to upload accounts.
// Only UploadRow snapshots reach ArkUI. Never expose a grant or a session.
import { fileIo as fs, hash } from '@kit.CoreFileKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import { CopyBinding } from '../AccountStore'
import { CopySource, CopyNode, CopyPlan } from '../copy/CopySource'
import { copyByteLimit, UploadFile, UploadProgress, validName } from './UploadFile'
import { UploadNode, UploadSelection } from './UploadSelection'
import { sendFile, uploadError, reuseOriginal, supportsRapid } from './PersonalUpload'
import { UploadSession, uploadAccess } from './UploadSession'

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
}

export function copyCurrent(source: CopySource): boolean {
  try { return source.valid() } catch { return false }
}

export function uploadKey(value: string): string {
  const hashValue = hash.createHash('sha256')
  hashValue.update(new util.TextEncoder().encodeInto(value).buffer as ArrayBuffer)
  return hashValue.digest()
}

export class UploadTask {
  readonly id: string
  readonly platform: string
  readonly parent: string
  readonly name: string
  readonly folder: boolean
  readonly copying: boolean
  readonly target: string
  readonly ownerId: string
  private account?: CopyBinding
  running: boolean = false
  queued: boolean = true
  removed: boolean = false
  finished: boolean = false
  uncertain: boolean = false
  private stopped: string = ''
  private phase: string = '排队中'
  private error: string = ''
  private done: number = 0
  private total: number
  private files: number
  private completed: number = 0
  private skipped: number = 0
  private verified: number = 0
  private binding: string
  private readonly scope: string
  private workspace: string
  private blocked: Set<string>
  private activeTarget: string = ''
  private reservationTarget: string = ''
  private reservation: string = ''
  private owner: () => boolean
  private selection?: UploadSelection
  private source?: CopySource
  private sourceCancelled: boolean = false
  private reuseId: string = ''
  private leaf?: CopySource
  private session?: UploadSession

  constructor(id: string, platform: string, parent: string, selection: UploadSelection | CopySource,
    binding: string, owner: () => boolean, blocked: Set<string>, scope: string, workspace: string = '',
    account?: CopyBinding) {
    this.account = account
    this.ownerId = account?.ownerId ?? ''
    this.scope = scope
    this.workspace = workspace
    this.id = id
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
    const dir = this.platform === 'baidu' && parent === '/' ? '0' : parent
    // Baidu parents are absolute paths. A child reached through a folder
    // selection must share its reservation with a direct pick at that path.
    const space = this.platform === 'baidu' ? '' : this.workspace
    return uploadKey(this.scope + '\n' + space + '\n' + dir + '\n' + name.normalize('NFC').toLowerCase())
  }

  conflictsWith(other: UploadTask): boolean {
    if (this.scope !== other.scope) return false
    // A folder's concrete child targets aren't known until the remote tree
    // is bound. A direct file may refer to any one of those children.
    if (this.folder || other.folder || this.target === other.target) return true
    // The Lanzou web form has a fixed client-side WU_FILE_0 identifier.
    return this.platform === 'lanzou'
  }

  snapshot(): UploadRow {
    return { id: this.id, platform: this.platform, parent: this.parent, name: this.name, folder: this.folder,
      copying: this.copying, ownerId: this.ownerId,
      phase: this.phase, error: this.error, done: this.done, total: this.total, files: this.files,
      completed: this.completed, skipped: this.skipped, active: this.running || this.queued, finished: this.finished,
      retryable: this.pending() && !this.queued && !this.running && !this.uncertain, uncertain: this.uncertain }
  }

  pending(): boolean { return !!this.selection || !!this.source }

  revoked(): boolean { return this.pending() && !this.owner() && this.stopped !== 'account' }

  networkInterrupted(): boolean {
    if (!this.source || !this.running || !!this.stopped || (!this.folder && this.completed > 0)) return false
    try {
      this.source.checkNetwork?.()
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

  private forget(): void {
    this.reservationTarget = ''
    this.reservation = ''
    this.binding = ''
    this.workspace = ''
    this.selection = undefined
    this.source = undefined
    this.account = undefined
    this.owner = () => false
  }

  stop(reason: string): void {
    if (reason === 'remove') this.removed = true
    if (!this.pending() || (this.stopped && reason === 'background') || (this.copying && !this.folder && this.completed > 0)) return
    this.queued = false
    this.stopped = reason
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
    if (!this.pending() || this.running || this.queued || this.uncertain || this.removed ||
      (foregroundOnly && this.stopped !== 'background')) return
    if (!this.owner()) { this.stop('account'); return }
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
      this.platform === 'baidu' && node.parent ? node.parent.identity : this.workspace)
  }

  private openTarget(parent: string, name: string, cookie: string, workspace: string = this.workspace): UploadSession {
    this.check()
    if (!parent) throw new Error('replaced')
    this.activeTarget = this.targetKey(parent, name)
    if (this.blocked.has(this.activeTarget)) throw new Error('pending')
    this.session?.close()
    const session = new UploadSession(this.platform, parent, cookie, this.owner, workspace,
      this.source ? (): boolean => !this.networkInterrupted() : undefined, this.account)
    if (this.reservationTarget === this.activeTarget) session.reservation = this.reservation
    this.session = session
    return session
  }

  private async transfer(node: UploadNode, cookie: string, publish: () => void): Promise<string> {
    const session = this.openSession(node, cookie)
    await session.checkAccount()
    const handle = await node.open(() => this.check())
    try {
      return await this.send(session, handle, node.stat, cookie, publish)
    } finally {
      try { await fs.close(handle) } catch {}
    }
  }

  private async send(session: UploadSession, handle: fs.File, stat: fs.Stat,
    cookie: string, publish: () => void): Promise<string> {
    this.check()
    const file = new UploadFile(handle, stat, () => this.check(), (p: UploadProgress) => {
      if (this.stopped || !this.owner()) return
      this.phase = p.phase
      const hashing = p.phase === '检查文件'
      if (hashing && p.total > 0) this.phase += ' ' + Math.floor(100 * p.done / p.total) + '%'
      this.done = this.verified + (hashing ? 0 : p.done)
      publish()
    }, this.leaf?.name)
    return sendFile(session, file, cookie)
  }

  private async download(source: CopySource, session: UploadSession, publish: () => void): Promise<fs.File | undefined> {
    this.phase = source.pendingLength ? '核对文件大小' : '正在下载'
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
      }
    }
    try {
      return await source.prepare(() => this.check(), (received: number) => {
        if (this.session !== session || this.stopped || this.phase !== '正在下载' || !this.owner() ||
          !Number.isSafeInteger(received) || received <= this.done - this.verified || received > source.bytes) return
        const now = Date.now()
        if (received !== source.bytes && now - last < 150) return
        last = now
        this.done = this.verified + received
        publish()
      }, supportsRapid(this.platform) ? reuse : undefined, (size: number): void => {
        this.check()
        if (this.folder || this.total || this.session !== session || !source.pendingLength ||
          !Number.isSafeInteger(size) || size <= 0) throw new Error('copy-reply')
        if (size > copyByteLimit(this.platform, deviceInfo.sdkApiVersion)) {
          targetError = 'large'
          throw new Error(targetError)
        }
        this.total = size
        this.phase = '正在下载'
      })
    } catch (err) {
      this.check()
      if (targetError) throw new Error(targetError)
      // Do not surface a source URL or let a read error masquerade as an
      // uncertain write at the destination.
      const reason = (err as Error)?.message ?? ''
      if (['copy-space', 'copy-changed', 'copy-reply', 'copy-network', 'copy-wifi', 'copy-login', 'copy-denied',
        'account', 'stopped']
        .includes(reason)) throw new Error(reason)
      throw new Error('copy-network')
    }
  }

  private async relay(source: CopySource, publish: () => void, saved: (parent: string) => void,
    node?: CopyNode): Promise<void> {
    this.leaf = source
    let handle: fs.File | undefined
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
      handle = await this.download(source, session, publish)
      session.check()
      if (source.pendingLength || source.bytes <= 0) throw new Error('copy-reply')
      let identity = this.reuseId
      if (handle && !identity) {
        const stat = await fs.stat(handle.fd)
        this.check()
        if (!stat.isFile() || stat.isSymbolicLink() || stat.size !== source.bytes) throw new Error('copy-changed')
        session.check()
        // A miss returns to the verified relay. Recheck both accounts and
        // the original target name before sending any local bytes.
        identity = await this.send(session, handle, stat, await this.credentials(), publish)
      } else if (!identity || handle || !session.submitted) throw new Error('copy-reply')
      if (!identity) throw new Error('receipt')
      if (node) node.identity = identity
      session.submitted = false
      this.completed++
      this.verified += source.bytes
      this.done = this.verified
      saved(session.parent)
    } finally {
      if (!this.owner() || this.networkInterrupted()) this.cancelSource()
      let failed = false
      if (handle) {
        try { await fs.close(handle) } catch { failed = true }
      }
      try { await source.dispose() } catch { failed = true }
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
    dir.remote = result.id
    dir.identity = identity
    session.submitted = false
    if (created) saved(session.parent)
  }

  private preflight(plan: CopyPlan): void {
    // A large or unavailable last child must not leave half a new directory
    // on the destination. No target I/O starts until the whole plan is safe.
    const limit = copyByteLimit(this.platform, deviceInfo.sdkApiVersion)
    const folders = new Set<CopyNode>()
    for (const dir of plan.directories) {
      if (!validName(dir.name) || folders.has(dir) || (dir.parent ? !folders.has(dir.parent) :
        folders.size !== 0 || dir.name !== this.name)) throw new Error('copy-changed')
      folders.add(dir)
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

  private async tree(source: CopySource, publish: () => void, saved: (parent: string) => void): Promise<void> {
    if (!source.scan) throw new Error('copy-reply')
    const guard = (): void => this.check()
    try {
      this.phase = '检查文件夹'
      publish()
      await this.credentials()
      const plan = await source.scan(guard)
      this.preflight(plan)
      const cookie = await this.credentials()
      this.phase = '检查目标目录'
      publish()
      const destinations = this.destinationIds()
      for (const dir of plan.directories) {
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
        await verifier.verifyCompleted(node.name, node.source.bytes, node.identity)
      }
      for (const node of plan.files) {
        if (node.identity || node.skipped) continue
        await node.verify(guard)
        if (!node.source || node.source.name !== node.name || !copyCurrent(node.source)) throw new Error('copy-changed')
        await this.relay(node.source, publish, saved, node)
        publish()
      }
      this.check()
    } finally {
      try { await source.dispose() } catch { throw new Error('copy-cleanup') }
    }
  }

  private destinationIds(): Set<string> {
    return new Set<string>([this.platform === 'baidu' ? this.workspace : this.parent])
  }

  private async process(plan: UploadSelection, publish: () => void, saved: (parent: string) => void): Promise<void> {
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
    for (const node of plan.files) {
      if (node.identity) continue
      node.identity = await this.transfer(node, cookie, publish)
      if (this.session) this.session.submitted = false
      this.completed++
      this.verified += node.stat.size
      this.done = this.verified
      saved(node.parent?.remote ?? this.parent)
      publish()
    }
    this.check()
  }

  async run(publish: () => void, saved: (parent: string) => void): Promise<void> {
    const plan = this.selection
    const source = this.source
    if ((!plan && !source) || !this.queued || this.running || this.removed) return
    this.queued = false
    this.running = true
    try {
      if (plan) await this.process(plan, publish, saved)
      else if (source && this.folder) await this.tree(source, publish, saved)
      else if (source) await this.relay(source, publish, saved)
      this.finished = true
      this.phase = !this.folder && this.reuseId ? '已秒传' : this.skipped && this.copying && !this.completed ?
        '全部已跳过' : '已完成'
      this.forget()
    } catch (err) {
      const failure = (err as Error)?.message ?? ''
      // Never resume a paused relay if the previous attempt's temporary
      // handle or cache could not be released.
      const reason = !this.owner() ? 'account' : failure === 'copy-cleanup' ? failure : this.stopped || failure
      // Drive v1 can expose a pending node before the first part is sent.
      // Do not store its upload grant or assume it is safe to overwrite.
      if (this.session?.reservation) {
        this.reservationTarget = this.activeTarget
        this.reservation = this.session.reservation
      }
      this.uncertain = this.session?.submitted === true || reason === 'pending'
      if (this.uncertain) {
        // Keep the specific child target blocked even after removing the row.
        // A folder retry and a new direct pick must not replay the same create.
        this.blocked.add(this.target)
        if (this.activeTarget) this.blocked.add(this.activeTarget)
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
        this.error = uploadError(reason, false)
        if (!['network', 'list', 'checksum', 'refused', 'quota', 'flow', 'reply', 'conflict', 'reserved',
          'copy-network', 'copy-space', 'copy-wifi'].includes(reason)) this.forget()
      }
    } finally {
      this.session?.close()
      this.session = undefined
      this.running = false
    }
  }
}
