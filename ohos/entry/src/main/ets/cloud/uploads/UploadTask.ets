// AGPL-3.0-only. Process-local matching of user selections to upload accounts.
// Only UploadRow snapshots reach ArkUI. Never expose a grant or a session.
import { fileIo as fs, hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { accountCookie } from '../AccountStore'
import { checkFor } from '../AccountCookies'
import { UploadFile, UploadProgress } from './UploadFile'
import { UploadNode, UploadSelection } from './UploadSelection'
import { sendFile, uploadError } from './PersonalUpload'
import { UploadSession } from './UploadSession'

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
  active: boolean
  finished: boolean
  retryable: boolean
  uncertain: boolean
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
  private blocked: Set<string>
  private activeTarget: string = ''
  private owner: () => boolean
  private selection?: UploadSelection
  private session?: UploadSession

  constructor(id: string, platform: string, parent: string, selection: UploadSelection,
    binding: string, owner: () => boolean, blocked: Set<string>) {
    this.id = id
    this.platform = platform
    this.parent = parent
    this.selection = selection
    this.name = selection.root.name
    this.folder = selection.root.stat.isDirectory()
    this.total = selection.total
    this.files = selection.files.length
    this.binding = binding
    this.blocked = blocked
    this.owner = owner
    this.target = this.targetKey(parent, this.name)
  }

  private targetKey(parent: string, name: string): string {
    const dir = this.platform === 'baidu' && parent === '/' ? '0' : parent
    return uploadKey(this.binding + '\n' + dir + '\n' + name.normalize('NFC').toLowerCase())
  }

  snapshot(): UploadRow {
    return { id: this.id, platform: this.platform, parent: this.parent, name: this.name, folder: this.folder,
      phase: this.phase, error: this.error, done: this.done, total: this.total, files: this.files,
      completed: this.completed, skipped: this.skipped, active: this.running || this.queued, finished: this.finished,
      retryable: !!this.selection && !this.queued && !this.running && !this.uncertain, uncertain: this.uncertain }
  }

  pending(): boolean { return !!this.selection }

  revoked(): boolean { return !!this.selection && !this.owner() && this.stopped !== 'account' }

  private forget(): void {
    this.binding = ''
    this.selection = undefined
    this.owner = () => false
  }

  stop(reason: string): void {
    if (reason === 'remove') this.removed = true
    if (!this.selection || (this.stopped && reason === 'background')) return
    this.queued = false
    this.stopped = reason
    this.session?.close(reason === 'account')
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
    if (!this.selection || this.running || this.queued || this.uncertain || this.removed ||
      (foregroundOnly && this.stopped !== 'background')) return
    if (!this.owner()) { this.stop('account'); return }
    this.stopped = ''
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
    const origin = checkFor(this.platform)?.origin
    if (!origin) throw new Error('login')
    let value = ''
    try { value = await accountCookie(origin) } catch {}
    this.check()
    if (!value || uploadKey(this.platform + '\n' + value) !== this.binding) throw new Error('account')
    return value
  }

  private openSession(node: UploadNode, cookie: string): UploadSession {
    this.check()
    const parent = node.parent?.remote ?? this.parent
    if (!parent) throw new Error('replaced')
    this.activeTarget = this.targetKey(parent, node.name)
    if (this.blocked.has(this.activeTarget)) throw new Error('pending')
    this.session?.close()
    const session = new UploadSession(this.platform, parent, cookie, this.owner)
    this.session = session
    return session
  }

  private async transfer(node: UploadNode, cookie: string, publish: () => void): Promise<string> {
    const session = this.openSession(node, cookie)
    await session.checkAccount()
    const handle = await node.open(() => this.check())
    try {
      this.check()
      const file = new UploadFile(handle, node.stat, () => this.check(), (p: UploadProgress) => {
        if (this.stopped || !this.owner()) return
        this.phase = p.phase
        const hashing = p.phase === '检查文件'
        if (hashing && p.total > 0) this.phase += ' ' + Math.floor(100 * p.done / p.total) + '%'
        this.done = this.verified + (hashing ? 0 : p.done)
        publish()
      })
      return await sendFile(session, file, cookie)
    } finally {
      try { await fs.close(handle) } catch {}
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
    if (!plan || !this.queued || this.running || this.removed) return
    this.queued = false
    this.running = true
    try {
      await this.process(plan, publish, saved)
      this.finished = true
      this.phase = '已完成'
      this.forget()
    } catch (err) {
      const reason = !this.owner() ? 'account' : this.stopped || (err as Error).message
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
        this.phase = '上传失败'
        this.done = this.verified
        this.error = uploadError(reason, false)
        if (!['network', 'list', 'checksum', 'refused', 'quota', 'reply'].includes(reason)) this.forget()
      }
    } finally {
      this.session?.close()
      this.session = undefined
      this.running = false
    }
  }
}
