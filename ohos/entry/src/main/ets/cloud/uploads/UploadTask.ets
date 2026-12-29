// AGPL-3.0-only. Process-local matching of user selections to upload accounts.
// Only UploadRow snapshots reach ArkUI. Never expose a grant or a session.
import { fileIo as fs, hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { CopySource } from '../copy/CopySource'
import { UploadFile, UploadProgress } from './UploadFile'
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
  private reused: boolean = false
  private session?: UploadSession

  constructor(id: string, platform: string, parent: string, selection: UploadSelection | CopySource,
    binding: string, owner: () => boolean, blocked: Set<string>, scope: string, workspace: string = '') {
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
      this.folder = false
      this.total = source.bytes
      this.files = 1
      this.owner = (): boolean => owner() && copyCurrent(source) &&
        source.name === this.name && source.bytes === this.total
    }
    this.target = this.targetKey(parent, this.name)
  }

  private targetKey(parent: string, name: string): string {
    const dir = this.platform === 'baidu' && parent === '/' ? '0' : parent
    return uploadKey(this.scope + '\n' + this.workspace + '\n' + dir + '\n' + name.normalize('NFC').toLowerCase())
  }

  snapshot(): UploadRow {
    return { id: this.id, platform: this.platform, parent: this.parent, name: this.name, folder: this.folder,
      copying: this.copying,
      phase: this.phase, error: this.error, done: this.done, total: this.total, files: this.files,
      completed: this.completed, skipped: this.skipped, active: this.running || this.queued, finished: this.finished,
      retryable: this.pending() && !this.queued && !this.running && !this.uncertain, uncertain: this.uncertain }
  }

  pending(): boolean { return !!this.selection || !!this.source }

  revoked(): boolean { return this.pending() && !this.owner() && this.stopped !== 'account' }

  networkInterrupted(): boolean {
    if (!this.source || !this.running || !!this.stopped || this.completed > 0) return false
    try {
      this.source.checkNetwork?.()
      return false
    } catch { return true }
  }

  private cancelSource(): void {
    if (!this.source || this.sourceCancelled) return
    this.sourceCancelled = true
    try { this.source.cancel() } catch {}
  }

  private forget(): void {
    this.reservationTarget = ''
    this.reservation = ''
    this.binding = ''
    this.workspace = ''
    this.selection = undefined
    this.source = undefined
    this.owner = () => false
  }

  stop(reason: string): void {
    if (reason === 'remove') this.removed = true
    if (!this.pending() || (this.stopped && reason === 'background') || (this.copying && this.completed > 0)) return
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
  }

  private async credentials(): Promise<string> {
    this.check()
    let value = ''
    try { value = await uploadAccess(this.platform) } catch {}
    this.check()
    if (!value || uploadKey(this.platform + '\n' + value) !== this.binding) throw new Error('account')
    return value
  }

  private openSession(node: UploadNode, cookie: string): UploadSession {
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
      this.source ? (): boolean => !this.networkInterrupted() : undefined)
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
    }, this.copying ? this.name : undefined)
    return sendFile(session, file, cookie)
  }

  private async download(source: CopySource, session: UploadSession, publish: () => void): Promise<fs.File | undefined> {
    this.phase = '正在下载'
    this.reused = false
    this.done = 0
    publish()
    this.check()
    let last = 0
    let targetError = ''
    let attempted = false
    const reuse = async (md5: string): Promise<boolean> => {
      this.check()
      if (attempted || this.session !== session || this.done > 0) throw new Error('copy-reply')
      attempted = true
      this.phase = '正在秒传'
      publish()
      try {
        this.reused = await reuseOriginal(session, { name: this.name, size: this.total, md5 })
        this.check()
        if (!this.reused) {
          this.phase = '正在下载'
          publish()
        }
        return this.reused
      } catch (err) {
        targetError = (err as Error)?.message || 'reply'
        throw new Error(targetError)
      }
    }
    try {
      return await source.prepare(() => this.check(), (received: number) => {
        if (this.session !== session || this.stopped || this.phase !== '正在下载' || !this.owner() ||
          !Number.isSafeInteger(received) || received <= this.done || received > this.total) return
        const now = Date.now()
        if (received !== this.total && now - last < 150) return
        last = now
        this.done = received
        publish()
      }, supportsRapid(this.platform) ? reuse : undefined)
    } catch (err) {
      this.check()
      if (targetError) throw new Error(targetError)
      // Do not surface a source URL or let a read error masquerade as an
      // uncertain write at the destination.
      const reason = (err as Error)?.message ?? ''
      if (['copy-space', 'copy-changed', 'copy-reply', 'copy-network', 'copy-wifi', 'account', 'stopped']
        .includes(reason)) throw new Error(reason)
      throw new Error('copy-network')
    }
  }

  private async relay(source: CopySource, publish: () => void, saved: (parent: string) => void): Promise<void> {
    let handle: fs.File | undefined
    try {
      this.phase = '检查目标目录'
      publish()
      const session = this.openTarget(this.parent, this.name, await this.credentials())
      await session.vacantName(this.name)
      await session.checkAccount()
      handle = await this.download(source, session, publish)
      session.check()
      if (handle && !this.reused) {
        const stat = await fs.stat(handle.fd)
        this.check()
        if (!stat.isFile() || stat.isSymbolicLink() || stat.size !== this.total) throw new Error('copy-changed')
        session.check()
        // A miss returns to the verified relay. Recheck both accounts and
        // the original target name before sending any local bytes.
        const cookie = await this.credentials()
        await this.send(session, handle, stat, cookie, publish)
      } else if (!this.reused || handle || !session.submitted) throw new Error('copy-reply')
      session.submitted = false
      this.completed = 1
      this.verified = this.total
      this.done = this.total
      saved(session.parent)
    } finally {
      if (!this.owner() || this.networkInterrupted()) this.cancelSource()
      let failed = false
      if (handle) {
        try { await fs.close(handle) } catch { failed = true }
      }
      try { await source.dispose() } catch { failed = true }
      if (failed) throw new Error('copy-cleanup')
    }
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
    for (const dir of plan.directories) {
      await dir.checkPath(guard)
      const session = this.openSession(dir, cookie)
      const result = await session.directory(dir.name, dir.identity)
      const created = session.submitted
      dir.remote = result.id
      dir.identity = this.platform === 'baidu' ? result.grant ?? '' : result.id
      session.submitted = false
      if (created) saved(session.parent)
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
      else if (source) await this.relay(source, publish, saved)
      this.finished = true
      this.phase = this.reused ? '已秒传' : '已完成'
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
