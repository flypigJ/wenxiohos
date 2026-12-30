// Foreground transfers are independent of any ArkUI page. Verified personal
// copies can be reopened manually after rechecking both drives.
// No URI, credential, upload ticket or file content enters transfer history.
import { ApplicationStateChangeCallback, common } from '@kit.AbilityKit'
import { picker } from '@kit.CoreFileKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { AccountStore, CopyBinding } from '../AccountStore'
import { uploadAccess, uploadParent } from './UploadSession'
import { CopySource } from '../copy/CopySource'
import { copyByteLimit, MAX_COPY_SELECTION, uploadSupported, validName, validParent } from './UploadFile'
import { UploadSelection } from './UploadSelection'
import { uploadError } from './PersonalUpload'
import { UploadLocks, UploadRow, UploadSlots, UploadTask, uploadKey, copyCurrent, FolderReport, UploadDetail as TaskDetail, UploadDetails as TaskDetails } from './UploadTask'
import { CopyRecovery } from './CopyRecovery'
import { DriveFile } from '../Files'
import { UploadLocation, uploadLocation } from './UploadLocation'

export { UploadRow }
export type UploadDetail = TaskDetail
export type UploadDetails = TaskDetails

type Changed = (rows: UploadRow[]) => void
type Saved = (platform: string, parent: string, ownerId: string) => void
const MAX_PICKER_SELECTION = 500

interface FileWaiter {
  task: UploadTask
  ready: (granted: boolean) => void
}

export class UploadQueue {
  private static jobs: UploadTask[] = []
  private static interrupted: Map<string, FolderReport> = new Map()
  private static locations: WeakMap<UploadTask, UploadLocation> = new WeakMap()
  private static ratesVisible: boolean = false
  private static resuming: boolean = false
  private static changes: Set<Changed> = new Set()
  private static saved: Set<Saved> = new Set()
  private static unconfirmed: UploadLocks = new UploadLocks()
  private static serial: number = 0
  private static picking: boolean = false
  private static concurrency: number = 3
  private static active: Set<UploadTask> = new Set()
  private static waiting: FileWaiter[] = []
  private static transferring: number = 0
  private static turns: number[] = []
  private static lastGroup: number = 0
  private static draining: Set<number> = new Set()
  private static pumping: boolean = false
  private static foreground: boolean = true
  private static recovery?: CopyRecovery
  private static opening?: Promise<CopyRecovery>
  private static clearPending: boolean = false
  private static context?: common.UIAbilityContext
  private static app?: common.ApplicationContext
  private static timer: number = -1
  private static lifecycle: ApplicationStateChangeCallback = {
    onApplicationBackground: () => {
      UploadQueue.foreground = false
      UploadQueue.recovery?.pause()
      UploadQueue.recovery?.local?.background()
      for (const task of UploadQueue.jobs) {
        if (task.running) task.stop('background')
        else task.dropCached()
      }
    },
    onApplicationForeground: () => {
      UploadQueue.foreground = true
      for (const task of UploadQueue.jobs) task.start(true)
      UploadQueue.collect()
      UploadQueue.publish()
      UploadQueue.pump()
    }
  }

  static async restore(context: common.UIAbilityContext): Promise<void> {
    UploadQueue.context = context
    if (!UploadQueue.recovery) {
      const opening = UploadQueue.opening ?? CopyRecovery.open(context, UploadQueue.unconfirmed)
      UploadQueue.opening = opening
      try {
        const recovery = await opening
        if (UploadQueue.clearPending) {
          recovery.forget()
          UploadQueue.clearPending = false
        }
        UploadQueue.recovery = recovery
      }
      finally { UploadQueue.opening = undefined }
    }
    UploadQueue.publish()
  }

  static refreshCopies(): void {
    UploadQueue.recovery?.local?.refresh()
    UploadQueue.interrupted.forEach((report: FolderReport, id: string) => {
      if (!report.valid()) UploadQueue.interrupted.delete(id)
    })
    for (const task of UploadQueue.jobs) {
      task.folderReport()
      if ((task.journal || task.local) && task.revoked()) {
        task.stop('account')
        UploadQueue.stopGroup(task, 'account')
      }
    }
    UploadQueue.collect()
    UploadQueue.publish()
  }

  static forgetCopies(): void {
    UploadQueue.interrupted.clear()
    // This is the all-accounts sign-out. A completed local upload can
    // still reveal a filename even after its recovery journal was removed.
    for (const task of UploadQueue.jobs) task.stop('remove')
    // A sign-out can race the asynchronous database open during startup.
    if (UploadQueue.recovery) UploadQueue.recovery.forget()
    else UploadQueue.clearPending = true
    UploadQueue.refreshCopies()
    UploadQueue.pump()
  }

  static supports(platform: string): boolean {
    return uploadSupported(platform)
  }

  static setConcurrency(value: number): void {
    UploadQueue.concurrency = Number.isInteger(value) && value >= 1 && value <= 8 ? value : 3
    UploadQueue.pump()
  }

  static supportsFolder(platform: string): boolean {
    return UploadQueue.supports(platform) && deviceInfo.sdkApiVersion >= 26 &&
      canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')
  }

  static rows(): UploadRow[] {
    const recovery = UploadQueue.recovery
    const copies = recovery?.rows() ?? []
    if (UploadQueue.interrupted.size) {
      for (const row of copies) {
        const report = UploadQueue.interrupted.get(row.id)
        if (report?.valid()) row.detailCount = report.count
      }
    }
    return UploadQueue.jobs.filter((task: UploadTask) => !task.removed && recovery?.shows(task) !== false &&
      recovery?.local?.shows(task) !== false).map((task: UploadTask) => task.snapshot()).reverse()
      .concat(copies, recovery?.local?.rows() ?? [])
  }

  static details(id: string, offset: number = 0, limit: number = 50, status: string = ''): UploadDetails | undefined {
    const task = UploadQueue.jobs.find((item: UploadTask) => item.id === id)
    if (task && (task.removed || UploadQueue.recovery?.shows(task) === false)) return undefined
    const report = task ? task.folderReport() : UploadQueue.interrupted.get(id)
    return report?.page(offset, limit, status)
  }

  static location(id: string): UploadLocation | undefined {
    const task = UploadQueue.jobs.find((item: UploadTask) => item.id === id && !item.removed)
    if (!task || UploadQueue.recovery?.shows(task) === false) return undefined
    const target = UploadQueue.locations.get(task)
    if (!target || !target.owner || AccountStore.ownerId(target.platform) !== target.owner) return undefined
    return target
  }

  private static sampleRows(): UploadRow[] {
    const rows = UploadQueue.rows()
    UploadQueue.ratesVisible = rows.some((row: UploadRow) =>
      row.active && ((row.uploadRate ?? 0) > 0 || (row.downloadRate ?? 0) > 0))
    return rows
  }

  static watch(handler: Changed): () => void {
    UploadQueue.changes.add(handler)
    handler(UploadQueue.sampleRows())
    return (): void => { UploadQueue.changes.delete(handler) }
  }

  static onSaved(handler: Saved): () => void {
    UploadQueue.saved.add(handler)
    return (): void => { UploadQueue.saved.delete(handler) }
  }

  private static publish(): void {
    if (!UploadQueue.foreground || !UploadQueue.changes.size) return
    const rows = UploadQueue.sampleRows()
    UploadQueue.changes.forEach((handler: Changed) => {
      try { handler(rows) } catch {}
    })
  }

  private static confirmed(task: UploadTask, parent: string): void {
    if (!UploadQueue.foreground || task.removed || task.revoked()) return
    UploadQueue.saved.forEach((handler: Saved) => {
      try { handler(task.platform, parent, task.ownerId) } catch {}
    })
  }

  private static collect(): void {
    UploadQueue.jobs = UploadQueue.jobs.filter((item: UploadTask) => {
      if (item.local && !item.running && !item.pending()) {
        try { if (UploadQueue.recovery?.local?.retire(item)) return false }
        catch { return true }
      }
      if (item.journal && !item.running && !item.pending()) {
        try {
          const recovery = UploadQueue.recovery
          const report = item.folderReport()
          const id = report ? recovery?.detailId(item) : ''
          if (recovery?.retire(item)) {
            if (report && id && !item.removed) UploadQueue.interrupted.set(id, report)
            return false
          }
        }
        catch { return true } // Keep the receipt until the database is available again.
      }
      return !item.removed || item.running
    })
    if (UploadQueue.picking || UploadQueue.recovery?.busy() || UploadQueue.jobs.some((item: UploadTask) => item.pending())) return
    if (UploadQueue.timer !== -1) clearInterval(UploadQueue.timer)
    UploadQueue.timer = -1
    if (!UploadQueue.foreground) return
    try { UploadQueue.app?.off('applicationStateChange', UploadQueue.lifecycle) } catch {}
    UploadQueue.app = undefined
  }

  private static observe(context: common.UIAbilityContext): void {
    if (UploadQueue.app) return
    const app = context.getApplicationContext()
    app.on('applicationStateChange', UploadQueue.lifecycle)
    UploadQueue.app = app
    UploadQueue.foreground = true
    // The account store's generation is checked without polling cookies.
    // Closing the active session here also interrupts an outstanding PUT.
    UploadQueue.timer = setInterval(() => {
      if (!UploadQueue.foreground) return
      let changed = false
      for (const job of UploadQueue.jobs) {
        if (job.revoked()) {
          job.stop('account')
          UploadQueue.stopGroup(job, 'account')
        }
        else if (job.networkInterrupted()) job.stop('copy-wifi')
        else continue
        changed = true
      }
      if (changed) {
        UploadQueue.collect()
        UploadQueue.publish()
        UploadQueue.pump()
      } else if (UploadQueue.ratesVisible) {
        // A stalled network emits no progress events. Let the last displayed
        // rate expire without keeping an idle queue rendering.
        UploadQueue.publish()
      }
    }, 400)
  }

  static async pick(context: common.UIAbilityContext, platform: string, parent: string,
    folder: boolean = false, workspace: string = '', path?: DriveFile[]): Promise<number> {
    return UploadQueue.enqueue(context, platform, parent, folder, workspace, undefined, undefined, path)
  }

  static async copy(context: common.UIAbilityContext, platform: string, parent: string,
    sources: CopySource[], workspace: string = '', target?: CopyBinding, path?: DriveFile[]): Promise<number> {
    if (!sources.length) return 0
    if (sources.length > MAX_COPY_SELECTION) throw new Error(uploadError('copy-limit', false))
    // Check the known target limits before spending bandwidth or local space.
    const limit = copyByteLimit(platform, deviceInfo.sdkApiVersion)
    for (const source of sources) {
      if (!validName(source.name)) throw new Error(uploadError('name', false))
      if (source.folder ? !source.scan || source.bytes !== 0 : source.pendingLength === true ? source.bytes !== 0 :
        !Number.isSafeInteger(source.bytes) || source.bytes <= 0) {
        throw new Error(uploadError('copy-reply', false))
      }
      if (source.bytes > limit) throw new Error(uploadError('large', false))
    }
    return UploadQueue.enqueue(context, platform, parent, false, workspace, sources.slice(), target, path)
  }

  private static async enqueue(context: common.UIAbilityContext, platform: string, parent: string,
    folder: boolean, workspace: string, sources?: CopySource[], target?: CopyBinding, path?: DriveFile[]): Promise<number> {
    if (platform === 'ctfile' && !/^[1-9]\d{0,31}$/.test(workspace)) throw new Error(uploadError('space', false))
    if (!UploadQueue.supports(platform) || !validParent(platform, parent)) throw new Error('请重新进入个人网盘')
    if (platform === 'baidu' && parent !== '0' && parent !== '/' && !/^[1-9]\d{0,31}$/.test(workspace)) {
      throw new Error(uploadError('replaced', false))
    }
    if (folder && !UploadQueue.supportsFolder(platform)) throw new Error(uploadError('capability', false))
    if (UploadQueue.picking) throw new Error('正在选择文件')
    const current = target ? AccountStore.watchCopy(target, platform) : AccountStore.watching(platform)
    const guard = (): void => {
      if (!UploadQueue.foreground) throw new Error('background')
      if (!current() || (sources && !sources.every((source: CopySource) => copyCurrent(source)))) throw new Error('account')
    }
    UploadQueue.picking = true
    try {
      UploadQueue.observe(context)
      guard()
      // Local files and public shares can collide with an earlier private
      // copy as well. Wait for its receipts before opening any picker.
      if (!UploadQueue.recovery) {
        try { await UploadQueue.restore(context) }
        catch { throw new Error('copy-read') }
        guard()
      }
      const secret = await uploadAccess(platform, undefined, target)
      guard()
      if (!secret) throw new Error('login')
      const destination = await uploadParent(platform, parent, secret, target)
      guard()
      // A refreshed login must not unlock an uncertain write by the same
      // person. The original web profile has no stable local account id.
      const ownerId = target ? target.ownerId : AccountStore.ownerId(platform)
      const location = path ? uploadLocation(platform, ownerId, destination, workspace, path) : undefined
      const scope = uploadKey(platform + '\n' + (ownerId || 'web-profile'))
      const binding = uploadKey(platform + '\n' + secret)
      const pending: UploadTask[] = []
      const targets = new Set<string>()
      const group = UploadQueue.serial + 1
      const add = (selection: UploadSelection | CopySource): void => {
        const id = 'upload-' + (++UploadQueue.serial)
        const task = new UploadTask(id, platform, destination, selection, binding, current, UploadQueue.unconfirmed,
          scope, workspace, target, group, ownerId)
        if (location) UploadQueue.locations.set(task, location)
        if (UploadQueue.unconfirmed.has(task.target)) throw new Error('pending')
        if (targets.has(task.target) || UploadQueue.recovery?.hasTarget(task.target) ||
          UploadQueue.recovery?.local?.hasTarget(task.target) || UploadQueue.jobs.some((item: UploadTask) =>
          item.target === task.target && (item.pending() || item.running))) throw new Error('repeat')
        if (!sources && !folder && location && selection instanceof UploadSelection) {
          UploadQueue.recovery?.local?.track(task, selection.root.stat, workspace, location)
        }
        targets.add(task.target)
        pending.push(task)
      }
      if (sources) {
        for (const source of sources) add(source)
      } else {
        const options = new picker.DocumentSelectOptions()
        options.maxSelectNumber = folder ? 1 : MAX_PICKER_SELECTION
        if (folder) options.selectMode = picker.DocumentSelectMode.FOLDER
        const picked = await new picker.DocumentViewPicker(context).select(options)
        if (!picked.length) return 0
        if (picked.length > options.maxSelectNumber) throw new Error('tree')
        for (let i = 0; !UploadQueue.foreground && i < 20; i++) {
          await new Promise<void>((resolve) => setTimeout(resolve, 50))
        }
        guard()
        if (await uploadAccess(platform, secret, target) !== secret) throw new Error('account')
        for (const uri of new Set<string>(picked)) {
          guard()
          add(await UploadSelection.inspect(uri, folder, guard))
        }
      }
      guard()
      if (await uploadAccess(platform, secret, target) !== secret) throw new Error('account')
      guard()
      if (sources && target) UploadQueue.recovery?.register(sources, pending, workspace)
      UploadQueue.jobs = UploadQueue.jobs.concat(pending)
      UploadQueue.publish()
      UploadQueue.pump()
      return pending.length
    } catch (err) {
      if ((err as Error).message === 'copy-read') throw new Error('无法读取复制进度，请先检查设备存储空间')
      if ((err as Error).message === 'copy-history') throw new Error('无法保存复制进度，请检查设备存储空间')
      throw new Error(uploadError(current() ? (err as Error).message : 'account', false))
    } finally {
      UploadQueue.picking = false
      UploadQueue.collect()
    }
  }

  static pause(id: string): void {
    const task = UploadQueue.jobs.find((item: UploadTask) => item.id === id)
    if (!task) {
      UploadQueue.recovery?.local?.pause(id)
      UploadQueue.recovery?.pause(id)
      return
    }
    if (!task.running && !task.queued) return
    task.stop('pause')
    UploadQueue.publish()
    UploadQueue.pump()
  }

  // Capture this user action once. A failure occurring during a retry must
  // wait for another tap. Never replay an item with an uncertain receipt.
  static async resumeAll(ids: string[], current: () => boolean): Promise<void> {
    if (UploadQueue.resuming || !UploadQueue.foreground || !current() || !ids.length) return
    UploadQueue.resuming = true
    try {
      const selected = new Set<string>(ids)
      const rows = UploadQueue.rows().filter((row: UploadRow) =>
        selected.has(row.id) && row.retryable && !row.reselect && !row.active && !row.finished && !row.uncertain)
      const live = new Map<string, UploadTask>()
      for (const task of UploadQueue.jobs) live.set(task.id, task)
      const recovery = UploadQueue.recovery
      const context = UploadQueue.context
      const dormant: string[] = []
      for (const row of rows) {
        const task = live.get(row.id)
        if (task) task.start()
        else dormant.push(row.id)
      }
      if (live.size && rows.length > dormant.length) {
        UploadQueue.collect()
        UploadQueue.publish()
        UploadQueue.pump()
      }
      if (!recovery || !context) return
      for (const id of dormant) {
        if (!UploadQueue.foreground || !current() || recovery !== UploadQueue.recovery) break
        await UploadQueue.reopen(id, context, recovery)
      }
    } finally { UploadQueue.resuming = false }
  }

  static async checkReceipt(id: string): Promise<void> {
    const context = UploadQueue.context
    const recovery = UploadQueue.recovery
    if (!UploadQueue.foreground || !recovery || !context) return
    UploadQueue.observe(context)
    try {
      const check = recovery.reopen(id, context, 0)
      UploadQueue.publish()
      await check
    } finally {
      UploadQueue.collect()
      UploadQueue.publish()
    }
  }

  static start(id: string): void {
    const task = UploadQueue.jobs.find((item: UploadTask) => item.id === id)
    if (!UploadQueue.foreground) return
    if (!task) {
      const recovery = UploadQueue.recovery
      const context = UploadQueue.context
      if (recovery && context) {
        if (recovery.local?.has(id)) UploadQueue.reselect(id, context, recovery)
        else UploadQueue.reopen(id, context, recovery)
      }
      return
    }
    task.start()
    UploadQueue.collect()
    UploadQueue.publish()
    UploadQueue.pump()
  }

  private static async reselect(id: string, context: common.UIAbilityContext, recovery: CopyRecovery): Promise<void> {
    const local = recovery.local
    if (!local || UploadQueue.picking || !UploadQueue.foreground) return
    UploadQueue.picking = true
    try {
      UploadQueue.observe(context)
      const foreground = (): boolean => UploadQueue.foreground && recovery === UploadQueue.recovery
      const choosing = local.reselect(id, context, ++UploadQueue.serial, foreground, () => UploadQueue.publish(),
        (task: UploadTask, location: UploadLocation): void => {
          if (!foreground() || recovery.hasTarget(task.target) || UploadQueue.jobs.some((item: UploadTask) =>
            item.target === task.target && (item.pending() || item.running))) throw new Error('repeat')
          UploadQueue.locations.set(task, location)
          UploadQueue.jobs.push(task)
        })
      UploadQueue.publish()
      await choosing
    } finally {
      UploadQueue.picking = false
      UploadQueue.refreshCopies()
      UploadQueue.pump()
    }
  }

  private static async reopen(id: string, context: common.UIAbilityContext, recovery: CopyRecovery): Promise<void> {
    UploadQueue.observe(context)
    try {
      const opening = recovery.reopen(id, context, ++UploadQueue.serial, (task: UploadTask) => {
        if (!UploadQueue.foreground) throw new Error('background')
        if (recovery.local?.hasTarget(task.target) || UploadQueue.jobs.some((item: UploadTask) => item.target === task.target &&
          (item.pending() || item.running))) throw new Error('repeat')
        UploadQueue.interrupted.delete(id)
        UploadQueue.jobs.push(task)
      })
      UploadQueue.publish()
      await opening
    } finally {
      UploadQueue.refreshCopies()
      UploadQueue.pump()
    }
  }

  static remove(id: string, acknowledge: boolean = false): void {
    const task = UploadQueue.jobs.find((item: UploadTask) => item.id === id)
    if (!task) {
      try {
        if (UploadQueue.recovery?.local?.has(id)) UploadQueue.recovery.local.remove(id, acknowledge)
        else if (UploadQueue.recovery?.remove(id, acknowledge)) UploadQueue.interrupted.delete(id)
      } catch {}
      UploadQueue.refreshCopies()
      return
    }
    if (acknowledge) return
    UploadQueue.interrupted.delete(id)
    task.stop('remove')
    UploadQueue.collect()
    UploadQueue.publish()
    UploadQueue.pump()
  }

  private static next(): UploadTask | undefined {
    const active = Array.from(UploadQueue.active)
    // A scan uses a transfer slot. Bound retained directory plans as well,
    // leaving room for two independent trees to alternate at concurrency 1.
    const full = active.filter((task: UploadTask) => task.folder).length >= Math.max(2, UploadQueue.concurrency)
    const queued = new Set<string>()
    const trees = new Set<string>()
    const ready = new Map<number, UploadTask>()
    for (const waiter of UploadQueue.waiting) {
      const task = waiter.task
      if (!ready.has(task.group)) ready.set(task.group, task)
    }
    for (const task of UploadQueue.jobs) {
      if (!task.queued || task.removed || task.running || !task.pending() || UploadQueue.draining.has(task.group)) continue
      // Keep the existing account barrier on both sides of a queued tree.
      // A later batch may only jump ahead when its targets are independent.
      const blocked = trees.has(task.scope) || task.folder && queued.has(task.scope)
      queued.add(task.scope)
      if (task.folder) trees.add(task.scope)
      if (blocked || (task.folder && full) || ready.has(task.group) ||
        active.some((prior: UploadTask) => task.conflictsWith(prior))) continue
      ready.set(task.group, task)
    }
    // Keep earlier turns ahead of new arrivals, then rotate the last batch
    // behind its peers. Queued single files compete with directory leaves.
    const order = new Set<number>()
    for (const group of UploadQueue.turns) if (ready.has(group)) order.add(group)
    for (const group of ready.keys()) if (group !== UploadQueue.lastGroup) order.add(group)
    if (ready.has(UploadQueue.lastGroup)) order.add(UploadQueue.lastGroup)
    UploadQueue.turns = Array.from(order)
    const group = UploadQueue.turns.shift()
    return group === undefined ? undefined : ready.get(group)
  }

  private static stopGroup(task: UploadTask, reason: string): void {
    if (UploadQueue.draining.has(task.group)) return
    if (Array.from(UploadQueue.active).some((active: UploadTask) => active.group === task.group)) {
      UploadQueue.draining.add(task.group)
    }
    for (const other of UploadQueue.jobs) {
      if (other !== task && other.group === task.group && !other.removed && (other.running || other.queued)) {
        other.stop(reason)
      }
    }
  }

  private static async execute(task: UploadTask): Promise<void> {
    // Admission pays for directory work, including size probes. Hand that
    // slot to the first file unless the limit shrank while scanning.
    let admitted = true
    const slots: UploadSlots = {
      acquire: (): Promise<boolean> => new Promise<boolean>((resolve) => {
        if (admitted) {
          admitted = false
          if (UploadQueue.transferring <= UploadQueue.concurrency) { resolve(true); return }
          UploadQueue.transferring--
        }
        UploadQueue.waiting.push({ task, ready: resolve })
        UploadQueue.pump()
      }),
      release: (): void => {
        UploadQueue.transferring--
        if (task.folder) UploadQueue.pump()
      },
      cancel: (): void => {
        UploadQueue.waiting = UploadQueue.waiting.filter((entry: FileWaiter) => {
          if (entry.task !== task) return true
          entry.ready(false)
          return false
        })
      },
      stopGroup: (reason: string): void => UploadQueue.stopGroup(task, reason)
    }
    try {
      await task.run(() => UploadQueue.publish(), (parent: string) => UploadQueue.confirmed(task, parent), slots)
    } finally {
      // A cancelled relay still owns its slot until its handle, cache and
      // network binding have all been released.
      if (admitted) UploadQueue.transferring-- // Empty, failed or cancelled scan.
      UploadQueue.active.delete(task)
      if (UploadQueue.draining.has(task.group) &&
        !Array.from(UploadQueue.active).some((active: UploadTask) => active.group === task.group)) {
        UploadQueue.draining.delete(task.group)
      }
      if (UploadQueue.foreground) task.start(true)
      UploadQueue.collect()
      UploadQueue.publish()
      UploadQueue.pump()
    }
  }

  // Ordinary uploads and cross-drive copies share one adjustable budget.
  // Reducing it drains existing work without cancelling submitted writes.
  private static pump(): void {
    if (UploadQueue.pumping || !UploadQueue.foreground) return
    UploadQueue.pumping = true
    try {
      while (UploadQueue.foreground && UploadQueue.transferring < UploadQueue.concurrency) {
        const task = UploadQueue.next()
        if (!task) break
        UploadQueue.lastGroup = task.group
        UploadQueue.transferring++
        const index = UploadQueue.waiting.findIndex((entry: FileWaiter) => entry.task === task)
        if (index >= 0) UploadQueue.waiting.splice(index, 1)[0].ready(true)
        else {
          UploadQueue.active.add(task)
          UploadQueue.execute(task)
        }
      }
    } finally {
      UploadQueue.pumping = false
    }
  }
}
