import { AccountStore } from '../cloud/AccountStore'
import { OriginalHint, OriginalRecovery } from '../cloud/OriginalRecovery'
import { Batch, BatchResult } from './Folder'
import { configureRanges, DownloadSource, SourceRequest } from './DownloadSource'
import { DownloadDestination } from './DownloadDestination'
import { DocumentProgress, DocumentReceipt, DownloadPlayback, MediaRefresh } from '../media/MediaFormat'
import { Hls } from './Hls'
import { DriveRanges } from './DriveRanges'
import { Pan115Ticket } from './Pan115Ticket'
import { OriginalFileCheck } from './OriginalFileCheck'
import { Parallel } from './Parallel'
import { WifiAccess } from './WifiAccess'
import { common } from '@kit.AbilityKit'
import { request } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { connectionChoices, limitsFor, driveLimits, active, isMedia, canPause, canResume, checkedUrl, Download, Options, Phase, safeName, resetRate, sample, terminal, SaveFolder, assignFolder, recoverDelivery, Delivery, savingDownload } from './TransferModel'

class Index {
  options: Options = new Options()
  items: Download[] = []
  folders: SaveFolder[] = []
}

export interface QueueResult {
  applied: number
  failed: number
  retained: string[]
  login: boolean
}

interface FirstSelfTransfer {
  current: () => boolean
  lanes: number
}

interface FolderSelection {
  folder: SaveFolder
  current: () => boolean
}

interface LocalDocument {
  tid: string
  file: string
  stamp: string
  identity: string
}

interface OriginalBatch {
  items: Download[]
  current: () => boolean
}

// request.agent holds the URL, cookies and range-resume state. The app-owned index
// only contains local paths and display metadata, never Task.config or error URLs.
export class Queue {
  private static ctx: common.UIAbilityContext
  private static dir: string = ''
  private static index: Index = new Index()
  private static timer: number = -1
  private static ticking: boolean = false
  private static pending: boolean = false
  private static syncAll: boolean = false
  private static admitted: Download[] = []
  private static controls: Map<Download, Promise<void>> = new Map()
  private static batching: boolean = false
  private static hls: Map<string, Hls> = new Map<string, Hls>()
  private static fast: Map<string, Parallel | DriveRanges> = new Map<string, Parallel | DriveRanges>()
  private static sources: Map<string, DownloadSource> = new Map()
  private static systemTickets: Map<string, Pan115Ticket | undefined> = new Map()
  private static renewing: Map<string, boolean> = new Map()
  private static originals?: OriginalRecovery
  private static documents: WeakMap<Download, LocalDocument> = new WeakMap<Download, LocalDocument>()
  private static drafts: Map<string, OriginalBatch> = new Map()
  private static draftKeys: Set<string> = new Set()
  private static liveBatchKeys: Map<string, string[]> = new Map()
  private static preparing: Map<Download, SourceRequest> = new Map()
  // Bound to the clicked object, never serialized or rearmed by a retry.
  private static firstSelf: WeakMap<Download, FirstSelfTransfer> = new WeakMap()
  private static selfPreference: number = 0
  private static originalLogin?: (platform: string, owner: string) => boolean
  private static foreground: boolean = false
  private static checking: boolean = false
  private static checks: Map<Download, OriginalFileCheck> = new Map()
  private static initialized: boolean = false
  private static changingFolder: boolean = false
  private static selections: Map<string, FolderSelection> = new Map()
  private static unassigned: Set<SaveFolder> = new Set()
  private static deferredRelease: Set<string> = new Set()
  private static copying: boolean = false
  private static copyRequested: boolean = false
  private static releasing?: Promise<void>
  private static readonly releaseError: string = '未能撤销旧目录授权，请在系统设置中检查'
  static folderWarning: string = ''
  static warning: string = ''
  private static observer?: (items: Download[]) => void
  private static damaged: boolean = false
  static cleanupWarning: string = ''
  static controlWarning: string = ''

  // An observer can release temporary originals only after the corresponding
  // change has become durable. Never interpret a damaged index as a deletion.
  static observeSaved(listener: (items: Download[]) => void): void {
    Queue.observer = listener
    if (Queue.initialized && !Queue.damaged && !Queue.warning) listener(Queue.index.items)
  }

  static onExpiredOriginal(handler: (platform: string, owner: string) => boolean): () => void {
    Queue.originalLogin = handler
    return (): void => {
      if (Queue.originalLogin === handler) Queue.originalLogin = undefined
    }
  }

  private static retries(value: number): number {
    return Number.isInteger(value) && value >= 0 && value <= 64 ? value : 64
  }

  static async init(context: common.UIAbilityContext, originals?: OriginalRecovery): Promise<void> {
    Queue.ctx = context
    if (originals) Queue.originals = originals
    if (Queue.initialized) { await Queue.reconcile(); return }
    AccountStore.onRevoked((platform: string, localId: string) => { Queue.revoke(platform, localId) })
    Queue.dir = context.filesDir + '/transfers'
    if (!fs.accessSync(Queue.dir)) fs.mkdirSync(Queue.dir)
    const path = Queue.dir + '/queue.json'
    if (fs.accessSync(path)) {
      const content = fs.readTextSync(path)
      const clean = new Index()
      try {
        const restored = JSON.parse(content) as Index
        if (!Array.isArray(restored.items) || !restored.options) throw new Error('损坏的队列')
        let implicitEight = false
        if (Number.isInteger(restored.options.concurrency) &&
          restored.options.concurrency >= 1 && restored.options.concurrency <= 32) {
          clean.options = restored.options
          clean.options.parallel = restored.options.parallel === true
          clean.options.retryLimit = Queue.retries(restored.options.retryLimit)
          const cross = restored.options.crossTransferConcurrent
          clean.options.crossTransferConcurrent = Number.isInteger(cross) && cross >= 1 && cross <= 8 ? cross : 3
          clean.options.quarkFast = restored.options.quarkFast !== false
          clean.options.quarkGuest = restored.options.quarkGuest === true
          clean.options.ucGuest = restored.options.ucGuest !== false
          clean.options.temporaryShares = restored.options.temporaryShares !== false
          const previous = clean.options.connectionPolicy || 0
          const lanes = clean.options.driveConnections
          implicitEight = previous < 2 && lanes === undefined
          if (!connectionChoices.includes(lanes) ||
            (previous < 3 && lanes === 32)) clean.options.driveConnections = 0
          clean.options.connectionPolicy = 5
          clean.options.byDrive = driveLimits(restored.options.byDrive)
        }
        if (restored.folders?.length) clean.folders = DownloadDestination.restore(restored.folders)
        if (!clean.folders.some((row: SaveFolder) => row.id === clean.options.downloadFolder)) {
          clean.options.downloadFolder = undefined
        }
        let sanitized = false
        for (let item of restored.items) {
          if (typeof item.file !== 'string' || typeof item.tid !== 'string' ||
            !/^[A-Za-z0-9-]+_[^/\\]+$/.test(item.file)) continue
          item.busy = false
          resetRate(item)
          item.retries = item.retries || 0
          item.retryLimit = Queue.retries(item.retryLimit)
          item.fast = item.fast === true && item.platform === 'quark' && !!item.owner
          item.temporary = typeof item.temporary === 'string' && !!item.owner ? item.temporary : ''
          if (Queue.planned(item) ? !Queue.validPlan(item) : (item.requireOwner || item.integrity) && !item.original ||
            item.original !== undefined && item.original !== '' && !Queue.originals?.valid(item)) {
            item.original = ''
            sanitized = true
          }
          item.usedLanes = item.usedLanes || 0
          item.httpStatus = item.httpStatus || 0
          item.httpVersion = item.httpVersion || ''
          item.timedRanges = item.timedRanges || 0
          item.tlsRanges = item.tlsRanges || 0
          item.peakLanes = item.peakLanes || 0
          item.activeLanes = 0
          // Unmarked jobs are ambiguous once the connection picker existed.
          if (implicitEight && !item.rangeMode && item.rangeLanes === 8 &&
            item.phase === Phase.Paused && item.received === 0) item.rangeMode = 'auto'
          if ((item.phase as string).startsWith('等待网络')) item.phase = Phase.Waiting
          if (item.phase !== Phase.Done && item.tid.startsWith('hls-')) {
            item.phase = Phase.Lost
            item.detail = '请重新添加播放列表'
          }
          clean.items.push(item)
        }
        Queue.isolate(clean.items)
        for (const item of clean.items) {
          if (item.original === '') Queue.hold(item)
          else if (item.integrity?.file) {
            if (!/^[a-f0-9]{64}$/.test(item.integrity.file) || item.publishing || item.rangeLanes ||
              Queue.planned(item) || item.phase === Phase.Done) Queue.hold(item)
            else if (item.integrity.mismatch) item.phase = Phase.Failed
            else if (active(item.phase)) Queue.enqueueCheck(item)
          }
          else if (Queue.planned(item)) {
            // Never contact a provider at startup on behalf of an unissued
            // task, even if we were preparing it when the app stopped.
            if (item.phase !== Phase.Failed && item.phase !== Phase.Lost) item.phase = Phase.Paused
          } else if (item.requireOwner && item.phase === Phase.Ready) item.phase = Phase.Paused
          else if (item.phase === Phase.Done) Queue.checkFile(item)
          recoverDelivery(item, clean.folders)
        }
        Queue.index = clean
        if (sanitized) Queue.save()
      } catch (_) {
        Queue.damaged = true
        fs.renameSync(path, path + '.corrupt-' + Date.now())
        Queue.warning = '传输记录损坏，已保留原文件和下载内容'
      }
      for (const item of Queue.index.items) {
        if (item.original === '' || item.integrity?.file || Queue.planned(item)) continue
        const temp = Queue.path(item) + '.part'
        if (item.publishing === true) {
          await Queue.publish(item)
          continue
        }
        if (item.rangeReason === 'version-changed' && !terminal(item.phase)) {
          item.phase = Phase.Lost
          item.detail = ''
          continue
        }
        if (item.sourceExpired && !terminal(item.phase)) {
          // Reopen only after an explicit resume, after the temporary
          // journal has observed this queue. No provider request at boot.
          const recoverable = Queue.candidate(item) && Queue.renewableLocal(item)
          item.phase = recoverable ? Phase.Paused : Phase.Lost
          item.detail = recoverable ? '' : '下载地址已失效，请重新解析'
          continue
        }
        if (item.rangeLanes && !terminal(item.phase)) {
          if (!Queue.allowed(item)) {
            item.phase = Phase.Paused
            continue
          }
          if (await Queue.restoreRanges(item)) continue
        }
        item.rangeLanes = 0
        // A detached reservation may still be completing in the system.
        // Keep verified bytes until completion or explicit user removal.
        if (item.phase !== Phase.Done && fs.accessSync(temp + '.ranges')) continue
        Queue.clearMap(temp)
        if (fs.accessSync(temp)) {
          fs.unlinkSync(temp)
          if (item.phase === Phase.Paused) { item.received = 0; item.detail = '' }
        }
      }
    }
    Queue.initialized = true
    Queue.processChecks()
    await Queue.tick(true)
    Queue.checkFolder()
    Queue.scheduleDelivery()
  }

  private static allowed(item: Download): boolean {
    if (Queue.planned(item) || item.requireOwner) return Queue.selectedOwner(item.platform, item.owner)
    return !item.owner || AccountStore.ownerAvailable(item.platform, item.owner)
  }

  private static selectedOwner(platform: string, owner: string): boolean {
    return !!owner && AccountStore.ownerId(platform) === owner && AccountStore.downloadId(platform) === owner &&
      !AccountStore.expired(platform) && AccountStore.ownerAvailable(platform, owner)
  }

  private static loginWatcher(item: Download): (() => () => boolean) | undefined {
    if (!item.original || !item.owner) return undefined
    return () => AccountStore.watching(item.platform)
  }

  private static pauseForLogin(item: Download, watching?: () => boolean): boolean {
    if (!watching || !watching() || !item.original || !Queue.selectedOwner(item.platform, item.owner) ||
      !Queue.bound(item) || Queue.controls.has(item)) return false
    // A provider without a verified account identifier allocates a new
    // local owner at sign-in. It must never inherit this old reservation.
    const recoverable = AccountStore.canRelogin(item.platform, item.owner)
    item.phase = recoverable ? Phase.Paused : Phase.Lost
    item.detail = recoverable ? '登录已过期，请重新登录' : '请重新登录后从网盘再次添加'
    resetRate(item)
    Queue.save()
    let visible = false
    try { visible = Queue.foreground && Queue.originalLogin?.(item.platform, item.owner) === true } catch {}
    if (!visible && watching()) AccountStore.expire(item.platform).catch(() => {})
    return true
  }

  // Treat even a damaged plan as local. Its id must never reach request.agent.
  private static planned(item: Download): boolean {
    return item.tid.startsWith('plan-') || item.plannedLanes !== undefined ||
      typeof item.original === 'string' && item.original.includes('#planned#')
  }

  private static validPlan(item: Download): boolean {
    const lanes = item.plannedLanes
    if (lanes === undefined || lanes < 0) return false
    const limits = limitsFor(item.platform)
    // Older content proofs bind the global choice. Preserve its exact
    // value for verification; configureRanges still applies the drive cap.
    const legacy = limits.length > 0 && lanes > limits[limits.length - 1] &&
      item.integrity?.lanes === lanes && connectionChoices.includes(lanes)
    return (limits.includes(lanes) || legacy) &&
      (canPause(item.phase) || canResume(item.phase) || item.phase === Phase.Lost) && Queue.originals?.valid(item) === true
  }

  // Do not rebind an existing ticket to a newly selected account. A switch
  // alone is fine while the issuing account is still signed in.
  private static async revoke(platform: string, localId: string): Promise<void> {
    for (const item of Queue.index.items.slice()) {
      if (!item.owner || (platform && (item.platform !== platform || item.owner !== localId)) ||
        item.publishing || terminal(item.phase) || Queue.allowed(item)) continue
      try {
        await Queue.pause(item)
        if (!Queue.allowed(item)) {
          Queue.clearSource(item.tid)
          if (item.rangeLanes) Queue.fast.delete(item.tid)
        }
      } catch {
        Queue.warning = '有下载任务未能暂停，请检查传输列表'
        Queue.schedule(500)
      }
    }
  }

  static ownerTitle(item: Download): string {
    if (!item.owner) return ''
    return AccountStore.ownerTitle(item.platform, item.owner) || '已退出账号'
  }

  private static clearMap(temp: string): void {
    for (const path of [temp + '.ranges', temp + '.ranges.tmp']) {
      try { if (fs.accessSync(path)) fs.unlinkSync(path) } catch {}
    }
  }

  private static unique(item: Download): boolean {
    const items = Queue.index.items
    return items.includes(item) && !items.some((other: Download) => other !== item &&
      (other.tid === item.tid || other.file === item.file || !!item.temporary && other.temporary === item.temporary))
  }

  // Empty is a durable quarantine marker, distinct from a legacy task
  // without a fingerprint. Never downgrade a damaged binding to legacy.
  private static isolate(items: Download[]): void {
    const used = new Map<string, Download>()
    for (const item of items) {
      const keys = ['task:' + item.tid, 'file:' + item.file]
      if (item.temporary && item.original !== undefined) keys.push('copy:' + item.temporary)
      for (const key of keys) {
        const before = used.get(key)
        if (before) {
          before.original = ''
          item.original = ''
        } else used.set(key, item)
      }
    }
  }

  private static hold(item: Download): void {
    Queue.checks.delete(item)
    Queue.releaseTicket(item)
    item.phase = Phase.Paused
    item.rangeReason = 'reservation-mismatch'
    item.detail = '未能核对原下载任务'
    resetRate(item)
  }

  private static bound(item: Download): boolean {
    if (Queue.planned(item)) return Queue.validPlan(item) && Queue.unique(item)
    if ((item.requireOwner || item.integrity) && !item.original) return false
    return item.original === undefined || !!item.original && !!Queue.originals?.valid(item) && Queue.unique(item)
  }

  private static matchesStatus(item: Download, info: request.agent.TaskInfo): boolean {
    // A completed task may have retired its config. Check the ordinary
    // status fields before accepting completion or an empty refusal.
    return item.original === undefined || !!item.original && item.tid === info.tid &&
      info.action === request.agent.Action.DOWNLOAD && (!info.saveas || info.saveas === Queue.path(item))
  }

  private static matchesTask(item: Download, task: request.agent.Task): boolean {
    if (item.original === undefined) return true
    const config = task.config
    return Queue.bound(item) && task.tid === item.tid && !!config &&
      config.action === request.agent.Action.DOWNLOAD && typeof config.url === 'string' &&
      config.url.startsWith('https://') && config.saveas === Queue.path(item) &&
      (!item.wifi || config.network === request.agent.Network.WIFI && config.metered === false && config.roaming === false)
  }

  private static candidate(item: Download): boolean {
    return !!item.original && !!item.retryLimit && Queue.bound(item)
  }

  private static emptyLocal(item: Download): boolean {
    try {
      const path = Queue.path(item)
      return item.received === 0 && !fs.accessSync(path + '.part.ranges') &&
        !fs.accessSync(path + '.part.ranges.tmp') &&
        (!fs.accessSync(path + '.part') || fs.statSync(path + '.part').size === 0) &&
        (!fs.accessSync(path) || fs.statSync(path).size === 0)
    } catch { return false }
  }

  private static renewableLocal(item: Download): boolean {
    if (Queue.emptyLocal(item)) return true
    if (!item.original || !item.sourceExpired || item.rangeLanes < 2 || item.limit ||
      !connectionChoices.includes(item.rangeLanes)) return false
    try {
      const path = Queue.path(item)
      const temp = path + '.part'
      const size = fs.accessSync(temp) ? fs.statSync(temp).size : 0
      return (!fs.accessSync(path) || fs.statSync(path).size === 0) &&
        size > 0 && size <= item.expectedSize &&
        fs.accessSync(temp + '.ranges') && !fs.accessSync(temp + '.ranges.tmp')
    } catch { return false }
  }

  // The OS retains the original request. Reauthorize the exact file
  // independently on a refusal, without copying the URL into the index.
  private static recoverSource(item: Download, task: request.agent.Task): DownloadSource | undefined {
    if (!item.original || !item.retryLimit || !Queue.matchesTask(item, task)) return undefined
    const config = task.config
    const renew = Queue.originals?.refresh(item, (): boolean => Queue.unique(item))
    if (!renew) return undefined
    const source = new DownloadSource(config.url, (config.headers ?? {}) as Record<string, string>, item.expectedSize,
      renew, () => Queue.save(), item.retryLimit, Queue.configuredLanes(item.platform), () => Queue.options().quarkFast, Queue.loginWatcher(item))
    if (item.sourceExpired) source.restoreRefusal()
    Queue.sources.set(item.tid, source)
    return source
  }

  private static markSingle(item: Download): void {
    if (!item.original || !Queue.unique(item) || !Queue.emptyLocal(item)) return
    const changed = Queue.originals?.leaveFastRanges(item, true)
    if (!changed) return
    // It is still a range reader. Never reinterpret this slot as a
    // single-file OS download pointing at the refused fast address.
    item.original = changed
    item.rangeLanes = 1
  }

  private static idleSingle(item: Download, info: request.agent.TaskInfo): boolean {
    return Queue.originals?.singleOwner(item) === true && Queue.matchesStatus(item, info) &&
      info.progress.state === request.agent.State.INITIALIZED && info.progress.processed === 0 && Queue.emptyLocal(item)
  }

  private static async restoreRanges(item: Download): Promise<boolean> {
    try {
      const info = await request.agent.show(item.tid)
      if (!Queue.matchesStatus(item, info)) { Queue.hold(item); return true }
      const progress = info.progress
      const single = item.rangeLanes === 1
      if (single && !Queue.idleSingle(item, info)) { Queue.hold(item); return true }
      const renew = item.sourceExpired && !single
      if (renew && (progress.state !== request.agent.State.INITIALIZED || progress.processed !== 0)) {
        Queue.hold(item)
        return true
      }
      // Completed reservations can retire their configuration before the
      // next launch. Let normal reconciliation check the local file.
      if (progress.state === request.agent.State.COMPLETED || progress.state === request.agent.State.REMOVED ||
        progress.state === request.agent.State.STOPPED) return false
      const task = await request.agent.getTask(Queue.ctx, item.tid)
      // The OS can start a task during the handle lookup. Recheck before
      // creating a single reader for a previously refused placeholder.
      if (single && !Queue.idleSingle(item, await request.agent.show(item.tid))) { Queue.hold(item); return true }
      if (renew) {
        const latest = await request.agent.show(item.tid)
        if (!Queue.matchesStatus(item, latest) || latest.progress.state !== request.agent.State.INITIALIZED ||
          latest.progress.processed !== 0 || !Queue.renewableLocal(item)) {
          Queue.hold(item)
          return true
        }
      }
      if (!Queue.matchesTask(item, task)) { Queue.hold(item); return true }
      const config = task.config
      if (!config || config.action !== request.agent.Action.DOWNLOAD || !config.url.startsWith('https://') ||
        (item.wifi && (config.network !== request.agent.Network.WIFI || config.metered === true))) {
        // Never resume a reservation that lost the original network policy.
        item.phase = Phase.Paused
        item.rangeReason = 'reservation-mismatch'
        item.detail = '暂时无法恢复下载，请重试'
        return true
      }
      if (progress.state !== request.agent.State.INITIALIZED || item.rangeLanes < 1 ||
        !connectionChoices.includes(item.rangeLanes) || item.limit ||
        !Number.isSafeInteger(item.expectedSize) || item.expectedSize <= 0) {
        item.rangeReason = 'system-owned'
        item.transport = 'system'
        return false
      }
      const source = Queue.sources.get(item.tid) ?? Queue.recoverSource(item, task)
      if (item.sourceExpired && !source) {
        item.phase = Phase.Lost
        item.detail = '下载地址已失效，请重新解析'
        return true
      }
      const job = new DriveRanges(Queue.ctx, config, item, item.rangeLanes, source, () => Queue.markSingle(item))
      if (renew && !Queue.emptyLocal(item) && !job.reopenExpired(Queue.path(item) + '.part')) {
        Queue.clearSource(item.tid)
        item.phase = Phase.Lost
        item.detail = '无法核实分片来源，请重新添加'
        return true
      }
      if (item.phase === Phase.Paused) job.routeLimit(Queue.path(item) + '.part')
      Queue.fast.set(item.tid, job)
      if (active(item.phase)) item.phase = Phase.Paused
      return true
    } catch (err) {
      // Keep verified pieces when the service is unavailable. Never restart the
      // single connection in parallel with an unclaimed partial file.
      item.rangeReason = 'reservation-unavailable'
      item.phase = (err as BusinessError).code === 21900006 ? Phase.Lost : Phase.Paused
      item.detail = item.phase === Phase.Paused ? '暂时无法恢复下载，请重试' : ''
      return true
    }
  }

  // A background request can complete, be paused or resume from a system
  // notification while this process is suspended. Reconcile on panel entry too.
  static async reconcile(): Promise<void> {
    await WifiAccess.recover()
    if (Queue.initialized) {
      await Queue.tick(true)
      Queue.checkFolder()
      Queue.scheduleDelivery()
    }
  }

  static all(): Download[] {
    return Queue.index.items.slice().reverse()
  }

  static options(): Options {
    return Queue.index.options
  }

  private static currentFolder(): SaveFolder | undefined {
    const id = Queue.options().downloadFolder
    return id ? Queue.index.folders.find((folder: SaveFolder) => folder.id === id) : undefined
  }

  private static checkFolder(): void {
    const folder = Queue.currentFolder()
    if (Queue.changingFolder) return
    if (folder) DownloadDestination.check(Queue.ctx, folder)
    // Ask the foreground UIAbility for the silent grant before suspending.
    // A missing or revoked custom grant must never fall back to this folder.
    if (Queue.foreground && (!Queue.options().downloadFolder ||
      Queue.index.items.some((row: Download) => row.systemFolder && row.delivery === Delivery.Pending))) {
      DownloadDestination.prepareSystem(Queue.ctx).then(() => Queue.scheduleDelivery()).catch(() => {})
    }
  }

  static folderLabel(): string {
    const folder = Queue.currentFolder()
    return folder ? DownloadDestination.label(folder) : ''
  }

  static unfinished(): Download[] {
    return Queue.index.items.filter((row: Download) => !terminal(row.phase))
  }

  // A scan owns an opaque, process-local handle. Its first item can finish
  // before the next page arrives. A new selection must not revive an old one,
  // even if both selected the default folder or the same directory.
  static async pickFolder(current: () => boolean = () => true): Promise<string | undefined> {
    if (!current()) return undefined
    if (!Queue.initialized) throw new Error('下载服务尚未就绪')
    if (Queue.changingFolder) throw new Error('正在选择下载目录')
    Queue.changingFolder = true
    let choice: SaveFolder | undefined
    try {
      if (Queue.releasing) await Queue.releasing
      if (!current()) return undefined
      try { choice = await DownloadDestination.choose(Queue.ctx, current) }
      catch { throw new Error('无法写入所选目录，请重新选择') }
      if (!choice || !current()) return undefined
      const picked = choice
      Queue.deferredRelease.delete(picked.uri)
      const id = util.generateRandomUUID(true)
      if (!id || !picked.id || id === picked.id || Queue.selections.has(id) ||
        Queue.index.folders.some((row: SaveFolder) => row.id === picked.id || row.id === id)) {
        throw new Error('目录选择已失效，请重试')
      }
      const existing = Queue.index.folders.find((row: SaveFolder) => DownloadDestination.same(row, picked))
      if (existing) {
        await Queue.releaseFolder(picked)
        choice = undefined
        if (!current()) return undefined
      } else {
        // Journal the grant before returning. If the process dies during
        // scanning, startup drops it unless a queued item still needs it.
        Queue.index.folders.push(picked)
        if (!Queue.save()) {
          Queue.index.folders.pop()
          throw new Error('未能保存下载目录，请检查剩余空间')
        }
        Queue.unassigned.add(picked)
      }
      Queue.selections.set(id, { folder: existing ?? picked, current })
      return id
    } finally {
      if (choice && !Queue.index.folders.includes(choice)) await Queue.releaseFolder(choice)
      Queue.changingFolder = false
      Queue.scheduleDelivery()
    }
  }

  static async saveEmptyFolders(paths: string[][], current: () => boolean,
    destination?: string, defaultId?: string): Promise<void> {
    const selection = destination === undefined ? undefined : Queue.selections.get(destination)
    const folder = selection ? selection.folder : Queue.currentFolder()
    const valid = (): boolean => {
      if (!Queue.initialized || Queue.changingFolder || !current() ||
        folder && !Queue.index.folders.includes(folder)) return false
      if (destination !== undefined) {
        return !!selection && selection.current() && Queue.selections.get(destination) === selection
      }
      return defaultId === Queue.options().downloadFolder && folder?.id === defaultId &&
        (!!folder || Queue.foreground || DownloadDestination.systemReady)
    }
    if (!valid()) throw new Error('目录选择已失效，请重新选择')
    await DownloadDestination.saveEmptyFolders(Queue.ctx, folder, paths, valid)
  }

  static async closeFolder(id?: string): Promise<void> {
    if (!id || !Queue.selections.delete(id)) return
    // Never wait for an unrelated export, or revoke its permission while
    // the writer is still staging. Its serial delivery loop drains the holds.
    if (Queue.copying || Queue.changingFolder) { Queue.scheduleDelivery(); return }
    Queue.copying = true
    try {
      Queue.releasing = Queue.retireFolders()
      await Queue.releasing
    } finally { Queue.finishDelivery() }
  }

  // The caller captured this exact set when showing the scope prompt. New
  // jobs and jobs that finished during the picker cannot be silently retargeted.
  static async changeFolder(reset: boolean, include: Download[], current: () => boolean): Promise<boolean> {
    if (!Queue.initialized || Queue.changingFolder || !current()) return false
    Queue.changingFolder = true
    let choice: SaveFolder | undefined
    try {
      if (Queue.releasing) await Queue.releasing
      if (!current()) return false
      if (!reset) {
        choice = await DownloadDestination.choose(Queue.ctx, current)
        if (!choice || !current()) return false
        Queue.deferredRelease.delete(choice.uri)
      }
      const selected = new Set<Download>(include)
      const items = Queue.unfinished().filter((item: Download) => selected.has(item))
      const previous = Queue.options().downloadFolder
      const oldIds = items.map((item: Download) => item.folderId)
      const oldSystem = items.map((item: Download) => item.systemFolder)
      const oldDelivery = items.map((item: Download) => item.delivery)
      if (choice) Queue.index.folders.push(choice)
      Queue.options().downloadFolder = choice?.id
      for (const item of items) assignFolder(item, choice?.id)
      if (!Queue.save()) {
        Queue.options().downloadFolder = previous
        if (choice) Queue.index.folders.pop()
        for (let i = 0; i < items.length; i++) {
          items[i].folderId = oldIds[i]
          items[i].systemFolder = oldSystem[i]
          items[i].delivery = oldDelivery[i]
        }
        throw new Error('index')
      }
      return true
    } finally {
      if (choice && !Queue.index.folders.includes(choice)) await Queue.releaseFolder(choice)
      Queue.changingFolder = false
      Queue.scheduleDelivery()
    }
  }

  private static async releaseFolder(folder: SaveFolder): Promise<void> {
    const folders = Queue.index.folders
    // A cancelled picker may have persisted a URI another batch is
    // using under a temporary grant. Deactivate only after that batch.
    if (folder.uri && !folders.some((row: SaveFolder) => row.uri === folder.uri) &&
      DownloadDestination.sharedSession(folder.uri, folders)) {
      folders.push(folder)
      Queue.unassigned.add(folder)
      Queue.save()
      return
    }
    try {
      await DownloadDestination.release(folder, folders.filter((other: SaveFolder) => other !== folder))
      const index = folders.indexOf(folder)
      if (index >= 0) folders.splice(index, 1)
      if (!Queue.deferredRelease.size && Queue.folderWarning === Queue.releaseError) Queue.folderWarning = ''
    } catch {
      Queue.folderWarning = Queue.releaseError
      if (!folder.uri) return
      // Retry on process restart, never on every progress update. This
      // record has no consumer, so it cannot trigger a fresh export.
      Queue.deferredRelease.add(folder.uri)
      if (!folders.some((other: SaveFolder) => other.id === folder.id || other.uri === folder.uri)) {
        folders.push(folder)
        Queue.save()
      }
    }
  }

  private static async retireFolders(): Promise<void> {
    const previous = Queue.index.folders
    const used = new Set<string>()
    Queue.selections.forEach((selection: FolderSelection) => used.add(selection.folder.id))
    Queue.drafts.forEach((batch: OriginalBatch) => {
      for (const row of batch.items) if (row.folderId) used.add(row.folderId)
    })
    const id = Queue.options().downloadFolder
    if (id) used.add(id)
    for (const row of Queue.index.items) {
      if (row.folderId && (row.delivery === Delivery.Pending || row.delivery === Delivery.Saving) &&
        row.phase !== Phase.Lost && row.phase !== Phase.Invalid) used.add(row.folderId)
    }
    let retired = previous.filter((row: SaveFolder) => !used.has(row.id) && !Queue.deferredRelease.has(row.uri) &&
      (!row.uri || !DownloadDestination.sharedSession(row.uri, previous)))
    if (!retired.length) return
    // Journal the absence of live consumers BEFORE asking the system to
    // revoke. A crash during that call must leave a grant to check on startup.
    if (!Queue.save()) {
      // Even under storage pressure an uncommitted selection cannot have
      // a durable consumer. Keep every other potentially live grant.
      retired = retired.filter((row: SaveFolder) => Queue.unassigned.has(row))
    }
    for (const row of retired) {
      Queue.unassigned.delete(row)
      await Queue.releaseFolder(row)
    }
    if (retired.length) Queue.save()
  }

  private static finishDelivery(): void {
    Queue.releasing = undefined
    Queue.copying = false
    // A completion or a settings change can land during permission release.
    if (Queue.copyRequested) Queue.scheduleDelivery()
  }

  private static scheduleDelivery(): void {
    if (!Queue.initialized || !Queue.index.folders?.length && !Queue.index.items.some((row: Download) =>
      row.phase === Phase.Done && row.delivery === Delivery.Pending && !row.busy)) return
    if (Queue.copying) { Queue.copyRequested = true; return }
    Queue.copyRequested = false
    Queue.copying = true
    // Defer until the caller has finished updating the sandbox reservation.
    Promise.resolve().then(async (): Promise<void> => {
      for (;;) {
        const item = Queue.index.items.find((row: Download) => row.phase === Phase.Done &&
          row.delivery === Delivery.Pending && !row.busy &&
          (!row.systemFolder || Queue.foreground || DownloadDestination.systemReady))
        if (!item) break
        const system = item.systemFolder === true && item.folderId === undefined
        const folder = system ? undefined : Queue.index.folders.find((row: SaveFolder) => row.id === item.folderId)
        const current = (): boolean => item.phase === Phase.Done && !item.busy && Queue.allowed(item) &&
          (item.systemFolder === true) === system &&
          (!item.verifiedFile || OriginalFileCheck.same(item, Queue.path(item), item.verifiedFile)) &&
          Queue.index.items.includes(item) && item.folderId === folder?.id
        try {
          if ((!system && !folder) || !current()) throw new Error('folder')
          await DownloadDestination.save(Queue.ctx, folder, item, current, (name: string): void => {
            // Persist intent BEFORE the non-overwriting move. After a crash
            // a possibly committed copy is never exported a second time.
            item.savedName = name
            item.delivery = Delivery.Saving
            if (!Queue.save()) { item.delivery = Delivery.Pending; throw new Error('index') }
          })
          item.delivery = Delivery.Saved
        } catch {
          item.delivery = item.delivery === Delivery.Saving ? Delivery.Review : Delivery.Failed
        }
        item.folderId = undefined
        if (!Queue.save()) return
      }
      if (!Queue.changingFolder) {
        Queue.releasing = Queue.retireFolders()
        await Queue.releasing
      }
    }).catch(() => {
      Queue.folderWarning = '未能保存到所选目录，下载仍保留在应用内'
    }).finally(() => Queue.finishDelivery())
  }

  static configure(max: number, wifi: boolean, limit: number, parallel: boolean, lanes: number = 0,
    retryLimit: number = Queue.options().retryLimit): void {
    if (!Queue.initialized) return
    const config = Queue.options()
    config.concurrency = Number.isFinite(max) ? Math.max(1, Math.min(32, Math.floor(max))) : 3
    config.retryLimit = Queue.retries(retryLimit)
    config.wifi = wifi
    config.parallel = parallel
    config.driveConnections = connectionChoices.includes(lanes) ? lanes : 0
    config.limit = limit > 0 ? Math.min(10000000, Math.max(16, Math.floor(limit))) : 0
    Queue.save()
    if (Queue.ticking) Queue.pending = true
    else Queue.schedule(0)
  }

  static configureCrossTransfer(value: number): void {
    if (!Queue.initialized || !Number.isInteger(value) || value < 1 || value > 8) return
    Queue.options().crossTransferConcurrent = value
    Queue.save()
  }

  static configureSources(quarkFast: boolean, quarkGuest: boolean, ucGuest: boolean, temporaryShares: boolean): void {
    if (!Queue.initialized) return
    const config = Queue.options()
    if (config.quarkFast && !quarkFast) Queue.selfPreference++
    config.quarkFast = quarkFast
    config.quarkGuest = quarkGuest
    config.ucGuest = ucGuest
    config.temporaryShares = temporaryShares
    Queue.save()
  }

  static connectionSetting(platform: string): number {
    const config = Queue.options()
    if (!platform) return config.driveConnections
    const value = config.byDrive[platform]
    return typeof value === 'number' ? value : -1
  }

  static configuredLanes(profile: string): number {
    const setting = Queue.connectionSetting(profile)
    if (setting >= 0) return setting
    const globalLimit = Queue.options().driveConnections
    const limits = limitsFor(profile)
    return limits.length ? Math.min(globalLimit, limits[limits.length - 1]) : globalLimit
  }

  static setConnections(platform: string, count: number): void {
    if (!Queue.initialized || !limitsFor(platform).includes(count)) return
    const config = Queue.options()
    if (platform) {
      config.byDrive = driveLimits(config.byDrive, platform)
      if (count >= 0) config.byDrive[platform] = count
    } else config.driveConnections = count
    Queue.save()
  }

  private static save(): boolean {
    const temp = Queue.dir + '/queue.tmp'
    try {
      const file = fs.openSync(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
      try {
        // Exclude live values and the legacy sampleBytes field on upgrades.
        const json = JSON.stringify(Queue.index, (key: string, value: Object): Object | undefined =>
          key === 'rate' || key === 'sampleTime' || key === 'sampleBytes' ? undefined : value)
        const bytes = new util.TextEncoder().encodeInto(json)
        if (fs.writeSync(file.fd, bytes.buffer as ArrayBuffer) !== bytes.byteLength) throw new Error('index')
        fs.fsyncSync(file.fd)
      } finally {
        fs.closeSync(file.fd)
      }
      fs.renameSync(temp, Queue.dir + '/queue.json')
      Queue.warning = ''
      if (!Queue.damaged) {
        try { Queue.observer?.(Queue.index.items) } catch {}
      }
      Queue.scheduleDelivery()
      return true
    } catch (_) {
      Queue.warning = '无法保存传输记录，请检查剩余空间'
      return false
    }
  }

  // The in-memory reservation follows only this queue object. A renewed
  // URL can change the private filename, but only after a committed swap.
  private static rebindDocument(item: Download, tid: string, file: string): void {
    const record = Queue.documents.get(item)
    if (!record || record.identity || record.tid !== tid || record.file !== file) return
    record.tid = item.tid
    record.file = item.file
  }

  private static localVersion(stat: fs.Stat): string {
    if (!stat.isFile() || !stat.ino || stat.mtimeNs === undefined || stat.ctimeNs === undefined || !stat.size) return ''
    return [String(stat.ino), String(stat.mtimeNs), String(stat.ctimeNs), String(stat.size)].join(':')
  }

  private static rememberDocument(item: Download, stat?: fs.Stat): void {
    if (item.phase === Phase.Done) return
    try {
      let record = Queue.documents.get(item)
      // Only a verified personal original can be found again by a fresh
      // directory listing. Shares remain scoped to the exact selected row.
      const stamp = item.original && !item.temporary && item.owner && !isMedia(item.name) &&
        Queue.originals?.valid(item) ? item.original.split('#')[0] : ''
      if (!record && !stamp) return
      if (!record) {
        record = { file: item.file, tid: item.tid, stamp, identity: '' }
        Queue.documents.set(item, record)
      }
      if (record.identity || record.tid !== item.tid || record.file !== item.file) return
      record.stamp = stamp
      record.identity = Queue.localVersion(stat ?? fs.statSync(Queue.path(item)))
    } catch {}
  }

  private static attachDocument(item: Download, receipt?: DocumentReceipt): void {
    if (!receipt || !item.platform) return
    const platform = item.platform
    const owner = item.owner
    const expected = item.expectedSize
    const selected = AccountStore.watching(platform)
    const record: LocalDocument = Queue.documents.get(item) ??
      { file: item.file, tid: item.tid, stamp: '', identity: '' }
    Queue.documents.set(item, record)
    receipt.read = (): DocumentProgress | undefined => {
      if (!selected() || item.platform !== platform || item.owner !== owner || item.expectedSize !== expected ||
        item.tid !== record.tid || item.file !== record.file || Queue.documents.get(item) !== record ||
        !Queue.unique(item) || owner && AccountStore.downloadId(platform) !== owner) return undefined
      const total = item.expectedSize || item.total
      if (item.phase === Phase.Done) {
        if (!record.identity || !Queue.verify(item)) return undefined
        const path = Queue.path(item)
        try {
          if (Queue.localVersion(fs.statSync(path)) !== record.identity) return undefined
        } catch { return undefined }
        return { state: 'ready', path, received: item.received, total: item.total }
      }
      if (item.phase === Phase.Invalid || item.phase === Phase.Lost) return undefined
      return { state: item.phase === Phase.Failed ? 'failed' : item.phase === Phase.Paused ? 'paused' : 'running',
        received: item.received, total }
    }
  }

  static document(platform: string, owner: string, hint: OriginalHint): DocumentReceipt | undefined {
    if (!Queue.initialized || !owner || !Queue.originals || !Queue.selectedOwner(platform, owner)) return undefined
    const stamp = Queue.originals.documentStamp(platform, owner, hint)
    if (!stamp) return undefined
    for (let index = Queue.index.items.length - 1; index >= 0; index--) {
      const task = Queue.index.items[index]
      if (task.platform !== platform || task.owner !== owner || task.temporary || task.expectedSize !== hint.file.bytes) continue
      if (task.phase === Phase.Done) {
        if (Queue.documents.get(task)?.stamp !== stamp) continue
      } else if (!task.original?.startsWith(stamp + '#') || !Queue.originals.valid(task)) continue
      const result: DocumentReceipt = {}
      Queue.attachDocument(task, result)
      if (result.read?.()) return result
    }
    return undefined
  }

  // Single originals commit immediately. A folder commits its staged items
  // together in finishBatch. Neither retains the listing or its access data.
  static async planOriginal(platform: string, owner: string, hint: OriginalHint, batch: Batch | undefined,
    valid: () => boolean, destination?: string, document?: DocumentReceipt): Promise<boolean> {
    if (!Queue.initialized) throw new Error('下载服务尚未就绪')
    const recovery = Queue.originals
    const row = hint.file
    if (!valid()) throw new Error('已停止')
    if (row.folder || row.downloadBlocked) throw new Error('网盘不允许下载此项目')
    if (!recovery || !owner || batch && (!batch.id || !batch.safePath?.length) || row.exactBytes === false ||
      !Number.isSafeInteger(row.bytes) || row.bytes <= 0) return false
    const draft = batch ? Queue.drafts.get(batch.id) : undefined
    if (draft && draft.items.length % 64 === 0) await new Promise<void>((done) => setTimeout(done, 0))
    if (!valid() || AccountStore.downloadId(platform) !== owner || draft && (!draft.current() ||
      draft.items[0].platform !== platform || draft.items[0].owner !== owner || !batch || Queue.drafts.get(batch.id) !== draft)) {
      throw new Error('账号已变更或下载已停止')
    }
    // A legacy account has no independently verified original binding.
    if (!AccountStore.ownerId(platform)) return false
    if (!Queue.selectedOwner(platform, owner)) throw new Error('账号已变更或下载已停止')
    const self = platform === 'quark' && Queue.options().quarkFast
    const selection = destination === undefined ? undefined : Queue.selections.get(destination)
    if (destination !== undefined && (!selection || !selection.current() ||
      !Queue.index.folders.includes(selection.folder))) throw new Error('目录选择已失效，请重新选择')

    const item = new Download()
    item.platform = platform
    item.owner = owner
    item.name = safeName(row.name, '')
    item.file = util.generateRandomUUID(true) + '_' + item.name
    item.tid = 'plan-' + util.generateRandomUUID(true)
    if (batch) {
      item.batchId = batch.id
      item.batchTitle = batch.title
      item.relativePath = batch.path
      item.safePath = batch.safePath?.slice()
    }
    item.expectedSize = row.bytes
    item.total = row.bytes
    item.limit = Queue.options().limit
    item.wifi = Queue.options().wifi
    item.retryLimit = Queue.retries(Queue.options().retryLimit)
    item.plannedLanes = Queue.configuredLanes(platform)
    item.original = recovery.capture(item, hint)
    if (!item.original || !Queue.validPlan(item)) return false
    const key = item.original.split('#')[0] + '#'
    if (Queue.draftKeys.has(key) || Queue.index.items.some((other: Download) =>
      !terminal(other.phase) && !!other.original?.startsWith(key))) throw new Error('文件已在下载列表')
    if (batch && self) {
      // Keep Quark's live path, but reserve the verified original before
      // the caller can send to self. finishBatch also runs on cancellation.
      const keys = Queue.liveBatchKeys.get(batch.id)
      if (keys) keys.push(key)
      else Queue.liveBatchKeys.set(batch.id, [key])
      Queue.draftKeys.add(key)
      return false
    }
    assignFolder(item, selection ? selection.folder.id : Queue.options().downloadFolder)
    if (batch) {
      if (draft) draft.items.push(item)
      else Queue.drafts.set(batch.id, { items: [item], current: AccountStore.watching(platform) })
      Queue.draftKeys.add(key)
      return true
    }
    Queue.index.items.push(item)
    if (!Queue.save()) {
      Queue.index.items.pop()
      throw new Error('任务未保存，请检查剩余空间')
    }
    if (selection) Queue.unassigned.delete(selection.folder)
    if (self) {
      const signed = AccountStore.watching(platform)
      const enabled = Queue.selfPreference
      Queue.firstSelf.set(item, { current: () => enabled === Queue.selfPreference && signed(),
        lanes: Queue.configuredLanes('quark_fast') })
    }
    Queue.attachDocument(item, document)
    Queue.schedule(0)
    return true
  }

  static async add(url: string, name: string, headers: Record<string, string> = {}, batch?: Batch,
    expectedSize: number = 0, platform: string = '', owner: string = '',
    valid: () => boolean = () => true, refresh?: MediaRefresh, fast: boolean = false,
    temporary: string = '', fastReason: string = '', original?: OriginalHint, destination?: string,
    document?: DocumentReceipt): Promise<void> {
    if (!Queue.initialized) throw new Error('下载服务尚未就绪')
    const selection = destination === undefined ? undefined : Queue.selections.get(destination)
    if (destination !== undefined && !selection) throw new Error('目录选择已失效，请重新选择')
    const current = (): boolean => {
      try {
        return valid() && (!owner || AccountStore.downloadId(platform) === owner) &&
          (!selection || Queue.selections.get(destination ?? '') === selection && selection.current() &&
            Queue.index.folders.includes(selection.folder))
      } catch { return false }
    }
    if (!current()) throw new Error('账号已变更或下载已停止')
    const source = checkedUrl(url)
    const item = new Download()
    item.platform = platform
    item.owner = owner
    item.fast = !!owner && platform === 'quark' && fast
    if (owner && platform === 'quark' && !item.fast &&
      ['conversation', 'history', 'message', 'send', 'token', 'ticket', 'origin', 'size'].includes(fastReason)) {
      item.fastReason = fastReason
    }
    if (temporary && (!owner || !platform || !/^[0-9a-f-]{32,36}$/i.test(temporary))) {
      throw new Error('临时文件标识无效')
    }
    item.temporary = temporary
    item.retryLimit = Queue.retries(Queue.options().retryLimit)
    item.name = safeName(name, source)
    if (Number.isSafeInteger(expectedSize) && expectedSize > 0) item.expectedSize = expectedSize
    if (batch) {
      item.batchId = batch.id
      item.batchTitle = batch.title
      item.relativePath = batch.path
      item.safePath = batch.safePath?.slice()
      // Keep an incomplete group distinguishable across a crash. Only the
      // first remaining member carries its summary, including empty paths.
      if (batch.safePath && !Queue.index.items.some((row: Download) => row.batchId === batch.id)) {
        item.batchStopped = true
      }
    }
    item.file = util.generateRandomUUID(true) + '_' + item.name
    item.limit = Queue.options().limit
    item.wifi = Queue.options().wifi
    const ordinary = Queue.configuredLanes(platform)
    const configured = item.fast ? Queue.configuredLanes('quark_fast') : ordinary
    // Authenticated files must be saved as-is. Never relay their credentials to child URLs.
    if (!platform && Object.keys(headers).length === 0 &&
      (/\.m3u8$/i.test(source.split('?')[0]) || /\.m3u8$/i.test(item.name))) {
      item.tid = 'hls-' + util.generateRandomUUID(true)
      const job = new Hls(source, item)
      assignFolder(item, selection ? selection.folder.id : Queue.options().downloadFolder)
      Queue.index.items.push(item)
      if (!Queue.save()) {
        Queue.index.items.pop()
        throw new Error(Queue.warning)
      }
      if (selection) Queue.unassigned.delete(selection.folder)
      Queue.hls.set(item.tid, job)
      await Queue.tick()
      return
    }
    const config = Queue.config(item, source, headers, Queue.path(item))
    try {
      const task = await request.agent.create(Queue.ctx, config)
      item.tid = task.tid
    } catch (err) {
      throw new Error('系统无法创建下载任务，错误码 ' + (err as BusinessError).code)
    }
    if (!item.tid || Queue.index.items.some((row: Download) => row.tid === item.tid)) {
      throw new Error('未能核对系统下载任务')
    }
    if (!current()) {
      try { await request.agent.remove(item.tid) } catch {}
      throw new Error('账号已变更或下载已停止')
    }
    if (platform) configureRanges(item, source, configured)
    if (refresh && owner && original && item.expectedSize > 0 && source.startsWith('https://')) {
      item.original = Queue.originals?.capture(item, original, ordinary) || undefined
    }
    assignFolder(item, selection ? selection.folder.id : Queue.options().downloadFolder)
    Queue.index.items.push(item)
    if (!Queue.save()) {
      Queue.index.items.pop()
      await request.agent.remove(item.tid)
      throw new Error(Queue.warning)
    }
    if (selection) Queue.unassigned.delete(selection.folder)
    const resolver = refresh && platform && item.expectedSize > 0 && source.startsWith('https://') ?
      new DownloadSource(source, headers, item.expectedSize, refresh, () => Queue.save(), item.retryLimit,
        ordinary, () => Queue.options().quarkFast, Queue.loginWatcher(item)) : undefined
    if (resolver) Queue.sources.set(item.tid, resolver)
    if (item.rangeLanes) {
      Queue.fast.set(item.tid, new DriveRanges(Queue.ctx, config, item, item.rangeLanes, resolver, () => Queue.markSingle(item)))
    } else if (!platform && !owner && Queue.options().parallel && !item.wifi && item.limit === 0 && Object.keys(headers).length === 0) {
      Queue.fast.set(item.tid, new Parallel(source, item))
    }
    if (!batch) Queue.attachDocument(item, document)
    // Submit available slots before returning to the UI. A deferred timer can
    // be frozen immediately if the user switches to another app after tapping.
    await Queue.tick()
  }

  static finishBatch(id: string, result: BatchResult): boolean {
    const keys = Queue.liveBatchKeys.get(id)
    if (keys) {
      for (const key of keys) Queue.draftKeys.delete(key)
      Queue.liveBatchKeys.delete(id)
    }
    const batch = Queue.drafts.get(id)
    const count = Queue.index.items.length
    if (batch) {
      Queue.drafts.delete(id)
      const paused = result.stopped || !batch.current() || !Queue.allowed(batch.items[0])
      for (const item of batch.items) {
        Queue.draftKeys.delete(item.original!.split('#')[0] + '#')
        if (paused) item.phase = Phase.Paused
        Queue.index.items.push(item)
      }
    }
    const first = Queue.index.items.find((row: Download) => row.batchId === id)
    if (!first) return true
    first.batchAdded = result.added
    first.batchFailed = result.failed
    first.batchStopped = result.stopped
    first.batchEmptyPaths = result.emptyPaths
    if (!Queue.save()) {
      if (batch) {
        Queue.index.items.splice(count)
        result.added = Math.max(0, result.added - batch.items.length)
        result.failed += batch.items.length
        first.batchAdded = result.added
        first.batchFailed = result.failed
        Queue.scheduleDelivery()
      }
      return false
    }
    if (batch) {
      for (const folder of Queue.index.folders) {
        if (batch.items.some((row: Download) => row.folderId === folder.id)) Queue.unassigned.delete(folder)
      }
      Queue.schedule(0)
    }
    return true
  }

  private static moveSummary(item: Download): void {
    if (!item.batchId || item.batchStopped === undefined) return
    const next = Queue.index.items.find((row: Download) => row.batchId === item.batchId && row.tid !== item.tid)
    if (!next) return
    next.batchAdded = item.batchAdded
    next.batchFailed = item.batchFailed
    next.batchStopped = item.batchStopped
    next.batchEmptyPaths = item.batchEmptyPaths
  }

  static path(item: Download): string {
    return Queue.dir + '/' + item.file
  }

  static playback(item: Download): DownloadPlayback | undefined {
    // Resolve the live record rather than trusting a stale or proxied row.
    const row = Queue.index.items.find((task: Download) => task.tid === item.tid && task.file === item.file)
    if (!row || row.phase !== Phase.Running || row.transport !== 'stream' || !isMedia(row.name)) return undefined
    const job = Queue.fast.get(row.tid)
    if (!(job instanceof DriveRanges)) return undefined
    const account = row.owner ? AccountStore.watching(row.platform) : (): boolean => true
    const tid = row.tid
    const file = row.file
    const available = (): boolean => row.tid === tid && row.file === file && (!row.busy || row.publishing) &&
      (!row.owner || (account() && AccountStore.downloadId(row.platform) === row.owner && Queue.allowed(row))) &&
      (row.phase === Phase.Done ? Queue.index.items.includes(row) :
        row.phase === Phase.Running && Queue.fast.get(tid) === job)
    return job.playback(Queue.path(row), available)
  }

  static verify(item: Download): boolean {
    if (item.phase !== Phase.Done) return false
    Queue.checkFile(item)
    if (item.phase === Phase.Done) return true
    Queue.save()
    return false
  }

  // A whole-file OS request owns one slot until a terminal state or a
  // confirmed pause. Never wait for it inside tick(), which also polls for
  // completion and releases other slots on the same signed URL.
  private static claimTicket(item: Download, task: request.agent.Task, running: boolean): boolean {
    if (item.platform !== 'pan115' || Queue.systemTickets.has(item.tid)) return true
    const ticket = Pan115Ticket.from(task.config.url)
    if (ticket && !ticket.claim(running)) return false
    Queue.systemTickets.set(item.tid, ticket)
    Pan115Ticket.resolved(item.tid)
    return true
  }

  private static releaseTicket(item: Download): void {
    if (item.platform !== 'pan115') return
    Queue.systemTickets.get(item.tid)?.release()
    Queue.systemTickets.delete(item.tid)
    Pan115Ticket.resolved(item.tid)
  }

  private static expectTicket(item: Download): boolean {
    if (item.platform !== 'pan115' || Queue.systemTickets.has(item.tid)) return false
    Pan115Ticket.expect(item.tid)
    return true
  }

  static setForeground(active: boolean): void {
    Queue.foreground = active
    if (active) {
      Queue.processChecks()
      Queue.scheduleDelivery()
    }
  }

  private static enqueueCheck(item: Download): void {
    item.phase = Phase.Waiting
    item.detail = '正在校验文件'
    Queue.checks.set(item, new OriginalFileCheck())
    Queue.processChecks()
  }

  // Local verification is independent of network admission. Serialize the
  // reads and close the fd when hidden. Retain only a live stream and offset
  // so that a foreground return does not reread a large, unchanged prefix.
  private static processChecks(): void {
    if (!Queue.initialized || !Queue.foreground || Queue.checking || !Queue.checks.size) return
    Queue.checking = true
    Promise.resolve().then(async (): Promise<void> => {
      while (Queue.foreground && Queue.checks.size) {
        const item = Queue.index.items.find((row: Download) => Queue.checks.has(row))
        if (!item) { Queue.checks.clear(); break }
        const check = Queue.checks.get(item)
        const identity = item.integrity?.file
        if (!check || !identity) { Queue.hold(item); continue }
        const path = Queue.path(item)
        const current = (): boolean => Queue.checks.get(item) === check && item.integrity?.file === identity
        const activeRead = (): boolean => Queue.foreground && current() && Queue.allowed(item)
        try {
          if (!Queue.bound(item)) { Queue.hold(item); continue }
          const md5 = await check.read(item, path, identity, activeRead)
          if (!current()) continue
          if (!Queue.allowed(item)) {
            item.phase = Phase.Paused
            item.detail = '请先登录下载时使用的账号'
          } else if (!md5) continue
          else if (!Queue.bound(item) || !OriginalFileCheck.same(item, path, identity)) {
            throw new Error('changed')
          } else if (Queue.originals?.matchesContent(item, md5)) {
            Queue.rememberDocument(item)
            item.integrity = undefined
            item.original = undefined
            item.verifiedFile = identity
            item.phase = Phase.Done
            item.detail = ''
          } else {
            item.integrity!.mismatch = true
            item.phase = Phase.Failed
            item.detail = '文件校验失败，点开始重新下载'
          }
        } catch (error) {
          if (!current()) continue
          const changed = (error as Error).message === 'changed'
          item.phase = changed ? Phase.Invalid : Phase.Failed
          item.detail = changed ? '本地文件已变化，请重新下载' : '无法读取文件，点开始重新校验'
        }
        Queue.checks.delete(item)
        Queue.save()
        Queue.schedule(0)
      }
    }).finally(() => {
      Queue.checking = false
      Queue.processChecks()
    })
  }

  private static checkFile(item: Download): void {
    Queue.releaseTicket(item)
    Queue.clearSource(item.tid)
    item.sourceExpired = false
    item.requireOwner = undefined
    try {
      const stat = fs.statSync(Queue.path(item))
      const size = stat.size
      if ((item.total > 0 && size !== item.total) || (item.expectedSize > 0 && size !== item.expectedSize) ||
        item.verifiedFile && OriginalFileCheck.identity(item, stat) !== item.verifiedFile) {
        item.phase = Phase.Invalid
        return
      }
      item.received = size
      item.total = size
      resetRate(item)
      if (item.integrity) {
        if (!Queue.bound(item) || item.integrity.file || item.phase === Phase.Done) throw new Error('changed')
        item.integrity.file = OriginalFileCheck.identity(item, stat)
        Queue.enqueueCheck(item)
        return
      }
      Queue.rememberDocument(item, stat)
      item.original = undefined
      item.phase = Phase.Done
    } catch (_) {
      item.phase = Phase.Invalid
    }
  }

  private static async refresh(item: Download): Promise<void> {
    // Local writers report progress only when bytes arrive. Expire the display
    // on a stall without moving the baseline for the next real sample.
    if (item.sampleTime > 0) {
      const age = Date.now() - item.sampleTime
      if (item.phase !== Phase.Running || age < 0) resetRate(item)
      else if (age >= 2000) item.rate = 0
    }
    if (item.original === '' || item.integrity?.file || Queue.planned(item) || item.busy || item.publishing || terminal(item.phase) ||
      item.rangeLanes || Queue.hls.has(item.tid) || Queue.fast.has(item.tid)) return
    // Polling must never lock out a pause/delete gesture. If the user changed
    // state before show() returned, its snapshot no longer applies.
    let before = item.phase
    const tid = item.tid
    try {
      const info = await request.agent.show(tid)
      if (item.busy || item.phase !== before || item.tid !== tid) return
      if (!Queue.matchesStatus(item, info)) { Queue.hold(item); return }
      const p = info.progress
      // The system may already be running the transfer on cold start.
      // Reattach only to a live, matching reservation. Do not start it,
      // reissue its URL, or let a late getTask revive a removed row.
      const running = p.state === request.agent.State.RUNNING || p.state === request.agent.State.WAITING ||
        p.state === request.agent.State.RETRYING
      if (!running) Queue.releaseTicket(item)
      const recover = !!item.original && !item.sourceExpired && !!item.retryLimit && !Queue.sources.has(tid)
      const count = running && Queue.expectTicket(item)
      if (count) {
        // A system notification can resume a formerly paused task. Keep
        // polling and allow pause/remove even if getTask is unavailable.
        item.phase = p.state === request.agent.State.RUNNING ? Phase.Running : Phase.Waiting
        before = item.phase
      }
      if (running && (recover || count)) {
        const task = await request.agent.getTask(Queue.ctx, tid)
        if (item.busy || item.phase !== before || item.tid !== tid || Queue.controls.has(item) ||
          !Queue.index.items.includes(item) || (recover && Queue.sources.has(tid))) return
        if (!Queue.matchesTask(item, task)) { Queue.hold(item); return }
        if (count) Queue.claimTicket(item, task, true)
        if (recover) Queue.recoverSource(item, task)?.watch(task)
      }
      item.detail = ''
      if (p.sizes.length > 0 && p.sizes[0] >= 0) item.total = p.sizes[0]
      else if (p.state === request.agent.State.COMPLETED) item.total = p.processed
      switch (p.state) {
        case request.agent.State.COMPLETED:
          Queue.checkFile(item)
          return
        case request.agent.State.FAILED:
          if (item.phase !== Phase.Ready && item.phase !== Phase.Paused) {
            const source = Queue.sources.get(item.tid)
            const denied = source?.denied() === true
            if (denied) item.sourceExpired = true
            if (denied && source?.canRenew() && p.processed === 0 && !item.received) {
              item.phase = Phase.Ready
            } else {
              item.phase = Phase.Failed
              item.detail = denied ? '下载地址已失效，请重新解析' : '错误码 ' + info.faults
            }
          }
          break
        case request.agent.State.PAUSED:
          if (item.phase !== Phase.Ready) item.phase = Phase.Paused
          break
        case request.agent.State.WAITING:
        case request.agent.State.RETRYING:
          item.phase = Phase.Waiting
          break
        case request.agent.State.RUNNING:
          item.phase = Phase.Running
          break
        case request.agent.State.REMOVED:
        case request.agent.State.STOPPED:
          Queue.clearSource(item.tid)
          item.phase = Phase.Lost
          break
        default:
          if (active(item.phase)) item.phase = Phase.Ready
      }
      sample(item, p.processed, Date.now())
    } catch (err) {
      if (item.busy || item.phase !== before || item.tid !== tid) return
      if ((err as BusinessError).code === 21900006) {
        Queue.releaseTicket(item)
        item.phase = Phase.Lost
        item.detail = ''
      } else item.detail = active(item.phase) && Queue.expectTicket(item) ?
        '暂时无法核对 115 下载任务，正在重试' : '暂时无法读取传输状态'
    }
  }

  private static async runHls(item: Download, job: Hls): Promise<void> {
    const temp = Queue.path(item) + '.part'
    try {
      const complete = await job.start(temp)
      if (job.paused()) return
      if (!complete) {
        item.phase = Phase.Failed
        return
      }
      const name = safeName(item.name.replace(/\.m3u8$/i, '') + job.extension(), '')
      const file = util.generateRandomUUID(true) + '_' + name
      fs.renameSync(temp, Queue.dir + '/' + file)
      item.name = name
      item.file = file
      item.detail = ''
      Queue.checkFile(item)
      Queue.hls.delete(item.tid)
    } catch (_) {
      item.phase = Phase.Failed
      item.detail = '合并文件失败，请检查剩余空间'
    } finally {
      Queue.save()
      Queue.schedule(0)
    }
  }

  private static async retireTask(item: Download): Promise<boolean> {
    try {
      if (item.original !== undefined) {
        const task = await request.agent.getTask(Queue.ctx, item.tid)
        if (!Queue.matchesTask(item, task)) { Queue.hold(item); return false }
      }
      await request.agent.remove(item.tid)
    } catch (err) {
      if ((err as BusinessError).code !== 21900006) throw new Error('未能停止系统下载任务')
    }
    Queue.releaseTicket(item)
    return true
  }

  // Mark a fully verified local file *before* removing the never-started
  // system reservation. If either step fails, retry only the local publish.
  private static async publish(item: Download): Promise<void> {
    const path = Queue.path(item)
    const temp = path + '.part'
    const expected = item.expectedSize || item.total
    item.busy = true
    item.publishing = true
    resetRate(item)
    try {
      if (!Queue.save() || !(expected > 0)) throw new Error('index')
      if (fs.accessSync(temp)) {
        if (fs.statSync(temp).size !== expected) throw new Error('size')
        if (!await Queue.retireTask(item)) return
        fs.renameSync(temp, path)
      }
      // A restart between the rename and the final index update lands here.
      if (!fs.accessSync(path) || fs.statSync(path).size !== expected) throw new Error('size')
      Queue.checkFile(item)
      if (item.phase !== Phase.Done && !item.integrity?.file) throw new Error('size')
      if (!item.integrity?.file) item.detail = ''
      item.publishing = false
      item.rangeLanes = 0
      Queue.fast.delete(item.tid)
      Queue.clearMap(temp)
    } catch {
      item.phase = Phase.Failed
      item.detail = '分片文件保存失败，请重试'
    } finally {
      item.busy = false
      Queue.save()
      if (Queue.initialized) Queue.schedule(0)
    }
  }

  private static async runParallel(item: Download, job: Parallel | DriveRanges): Promise<void> {
    const path = Queue.path(item)
    const temp = path + '.part'
    const complete = await job.start(temp)
    if (job.paused()) return
    if (complete) { await Queue.publish(item); return }
    item.busy = true
    if (job.preserve()) {
      if (item.original && Queue.pauseForLogin(item, Queue.sources.get(item.tid)?.takeExpiredLogin())) {
        item.busy = false
        Queue.schedule(0)
        return
      }
      if (item.rangeReason === 'version-changed') {
        item.phase = Phase.Lost
        item.detail = ''
        Queue.clearSource(item.tid)
      } else item.phase = job.disconnected() ? Phase.Paused : Phase.Failed
      resetRate(item)
      item.busy = false
      Queue.save()
      Queue.schedule(0)
      return
    }
    try {
      if (fs.accessSync(temp)) fs.unlinkSync(temp)
      Queue.fast.delete(item.tid)
      item.rangeLanes = 0
      Queue.clearMap(temp)
      item.received = 0
      item.detail = ''
      item.total = 0
      resetRate(item)
      item.transport = 'system'
      item.phase = Phase.Ready
    } catch (_) {
      item.phase = Phase.Failed
      item.detail = '分片文件保存失败'
    } finally {
      item.busy = false
      Queue.save()
      Queue.schedule(0)
    }
  }

  private static clearSource(tid: string): void {
    Queue.sources.get(tid)?.close()
    Queue.sources.delete(tid)
  }

  private static async emptyFailure(item: Download): Promise<boolean> {
    const info = await request.agent.show(item.tid)
    if (!Queue.matchesStatus(item, info)) return false
    const progress = info.progress
    if (progress.state !== request.agent.State.FAILED || progress.processed !== 0 || item.received > 0) return false
    const path = Queue.path(item)
    return !fs.accessSync(path + '.part') && !fs.accessSync(path + '.part.ranges') &&
      (!fs.accessSync(path) || fs.statSync(path).size === 0)
  }

  // The OS owns its partial file and resume validator. Never replace either.
  // Only an empty failed reservation with a known HTTP refusal is replaceable.
  private static async renewSystem(item: Download, source: DownloadSource): Promise<void> {
    const tid = item.tid
    const file = item.file
    item.busy = true
    item.phase = Phase.Waiting
    resetRate(item)
    let reservation = ''
    Queue.renewing.set(tid, true)
    const current = (): boolean => item.tid === tid && Queue.sources.get(tid) === source &&
      Queue.renewing.get(tid) === true && Queue.allowed(item)
    try {
      if (!source.denied() || !current() || !await Queue.emptyFailure(item)) throw new Error('partial')
      const ticket = await source.next(item, current)
      if (!current()) throw new Error('cancelled')
      const next = util.generateRandomUUID(true) + '_' + item.name
      const config = Queue.config(item, ticket.url, ticket.headers, Queue.dir + '/' + next)
      const created = await request.agent.create(Queue.ctx, config)
      reservation = created.tid
      if (!reservation || Queue.index.items.some((other: Download) => other.tid === reservation)) {
        reservation = ''
        throw new Error('reservation')
      }
      if (!await Queue.emptyFailure(item) || !current()) throw new Error('partial')
      // Publish the fresh reservation before retiring the failed one. A
      // failed index write leaves the old task and file completely intact.
      const previousMode = item.rangeMode
      const previousReason = item.rangeReason
      const previousTransport = item.transport
      const previousOrigin = item.original
      const renamed = previousOrigin ? Queue.originals?.renamed(item, reservation, next) : undefined
      if (previousOrigin && !renamed) throw new Error('reservation')
      const changed = source.reprofile(item, ticket)
      item.tid = reservation
      item.original = renamed || undefined
      item.sourceExpired = false
      item.file = next
      item.phase = Phase.Ready
      item.detail = ''
      item.retries++
      if (!Queue.save()) {
        if (changed) {
          item.fast = true
          item.rangeLanes = 0
          item.rangeMode = previousMode
          item.rangeReason = previousReason
          item.transport = previousTransport
        }
        item.tid = tid
        item.sourceExpired = true
        item.file = file
        item.original = previousOrigin
        item.retries--
        throw new Error('storage')
      }
      Queue.rebindDocument(item, tid, file)
      reservation = ''
      source.accept(ticket, changed ? item : undefined, true)
      Queue.sources.delete(tid)
      Queue.sources.set(item.tid, source)
      if (changed && item.rangeLanes > 1) {
        Queue.fast.set(item.tid, new DriveRanges(Queue.ctx, config, item, item.rangeLanes, source))
      }
      try { await request.agent.remove(tid) } catch {}
    } catch (error) {
      if (item.original && current() && Queue.pauseForLogin(item, source.takeExpiredLogin())) return
      const paused = !Queue.renewing.get(tid) || !Queue.allowed(item) || (error as Error).message === 'offline'
      item.phase = paused ? Phase.Paused : Phase.Failed
      item.detail = paused ? '' : '无法更新下载地址，请重新解析'
    } finally {
      if (reservation) {
        try { await request.agent.remove(reservation) } catch {}
      }
      Queue.renewing.delete(tid)
      item.busy = false
      Queue.save()
      Queue.schedule(0)
    }
  }

  // A local plan owns one scheduling slot but no system task or file. It
  // becomes an ordinary download only after persisting the real binding.
  private static async prepareOriginal(item: Download): Promise<void> {
    const tid = item.tid
    const file = item.file
    const original = item.original
    const configured = item.plannedLanes
    const watching = AccountStore.watching(item.platform)
    const pending = new SourceRequest()
    const self = Queue.firstSelf.get(item)
    Queue.firstSelf.delete(item)
    const userAction = (): boolean => !!self && self.current() && Queue.options().quarkFast &&
      !item.batchId && !item.temporary && item.platform === 'quark'
    const owns = (): boolean => Queue.preparing.get(item) === pending
    const current = (): boolean => owns() && watching() && item.tid === tid && item.file === file &&
      item.original === original && !Queue.controls.has(item) && Queue.allowed(item)
    let reservation = ''
    item.phase = Phase.Waiting
    item.busy = true
    Queue.preparing.set(item, pending)
    try {
      const recovery = Queue.originals
      const refresh = recovery?.refresh(item, () => Queue.unique(item))
      if (!recovery || !refresh || configured === undefined || !current()) throw new Error('original')
      // Only the initial, still-current selection may submit a self transfer.
      // The long-lived resolver below is read-only even when fast is enabled.
      const initial = userAction() ? recovery.refresh(item, () => Queue.unique(item), userAction) : refresh
      if (!initial) throw new Error('original')
      const source = await pending.resolve(item, current, initial, userAction)
      if (!current() || !Queue.bound(item)) throw new Error('original')
      const next = util.generateRandomUUID(true) + '_' + item.name
      if (Queue.index.items.some((row: Download) => row.file === next)) throw new Error('reservation')
      const config = Queue.config(item, source.url, source.headers, Queue.dir + '/' + next)
      const task = await request.agent.create(Queue.ctx, config)
      if (!task.tid || task.tid.startsWith('plan-') || task.tid.startsWith('hls-') ||
        Queue.index.items.some((row: Download) => row.tid === task.tid)) throw new Error('reservation')
      reservation = task.tid
      if (!current() || !Queue.bound(item)) throw new Error('original')
      const renamed = recovery.renamed(item, reservation, next)
      if (!renamed) throw new Error('reservation')
      const resolver = new DownloadSource(source.url, source.headers, item.expectedSize, refresh,
        () => Queue.save(), item.retryLimit, configured, () => Queue.options().quarkFast, Queue.loginWatcher(item))
      item.tid = reservation
      item.file = next
      item.original = renamed
      item.plannedLanes = undefined
      item.requireOwner = true
      item.phase = Phase.Ready
      item.detail = ''
      item.fast = source.fast === true
      item.fastReason = source.fastReason ?? ''
      configureRanges(item, source.url, item.fast && self ? self.lanes : configured)
      if (item.fast && item.rangeLanes > 1) {
        const rangesMark = recovery.firstFastRanges(item)
        if (!rangesMark) throw new Error('original')
        item.original = rangesMark
      }
      const ranges = item.rangeLanes ? new DriveRanges(Queue.ctx, config, item, item.rangeLanes, resolver,
        () => Queue.markSingle(item)) : undefined
      if (!Queue.save()) throw new Error('storage')
      Queue.rebindDocument(item, tid, file)
      reservation = ''
      Queue.sources.set(item.tid, resolver)
      if (ranges) Queue.fast.set(item.tid, ranges)
    } catch (error) {
      if (!owns()) return
      item.tid = tid
      item.file = file
      item.original = original
      item.plannedLanes = configured
      item.fast = false
      item.fastReason = ''
      item.requireOwner = undefined
      item.rangeLanes = 0
      item.rangeMode = ''
      item.rangeReason = ''
      item.transport = ''
      const reason = (error as Error).message
      const changed = !watching() || !Queue.allowed(item)
      if (!changed && reason === '登录已过期' && Queue.pauseForLogin(item, watching)) return
      item.phase = changed || reason === 'offline' ? Phase.Paused : Phase.Failed
      item.detail = changed ? '请切换到下载时使用的账号' : reason === 'offline' ? '请连接非计费 Wi-Fi 后继续' :
        reason === 'storage' ? '任务未保存，请检查剩余空间' : '未能获取原文件，请重试'
      Queue.save()
    } finally {
      if (reservation) {
        try { await request.agent.remove(reservation) } catch {}
      }
      if (owns()) {
        Queue.preparing.delete(item)
        item.busy = false
        Queue.schedule(0)
      }
    }
  }

  private static interrupt(item: Download): void {
    Queue.firstSelf.delete(item)
    const pending = Queue.preparing.get(item)
    if (pending) {
      // A late create() may return after a user has already retried. Its
      // own continuation retires only its new, never-started reservation.
      Queue.preparing.delete(item)
      pending.cancel()
      item.busy = false
      item.phase = Phase.Paused
      item.detail = ''
      Queue.save()
      Queue.schedule(0)
      return
    }
    const source = Queue.sources.get(item.tid)
    if (!source || !Queue.renewing.has(item.tid)) return
    Queue.renewing.set(item.tid, false)
    source.cancel()
  }

  private static config(item: Download, url: string, headers: Record<string, string>, path: string): request.agent.Config {
    return {
      action: request.agent.Action.DOWNLOAD,
      mode: request.agent.Mode.BACKGROUND,
      title: item.name,
      url,
      headers,
      saveas: path,
      overwrite: false,
      network: item.wifi ? request.agent.Network.WIFI : request.agent.Network.ANY,
      metered: !item.wifi,
      roaming: false,
      retry: item.retryLimit !== 0,
      redirect: Object.keys(headers).length === 0
    }
  }

  private static usingSlots(): Download[] {
    return Queue.index.items.filter((item: Download) => active(item.phase) && !item.publishing && !item.integrity?.file)
  }

  // Preserve admission order, including when a previously paused older task
  // re-enters after a newer one. System notifications may also resume tasks.
  private static async enforceLimit(): Promise<number> {
    const live = new Set<Download>(Queue.usingSlots())
    const retained = Queue.admitted.filter((item: Download) => live.delete(item))
    Queue.admitted = retained.concat(Array.from(live))
    let count = Queue.admitted.length
    let rejected = false
    for (let i = count - 1; i >= Queue.options().concurrency && count > Queue.options().concurrency; i--) {
      if (Queue.batching) break
      const item = Queue.admitted[i]
      if (item.publishing || !active(item.phase) || Queue.controls.has(item)) continue
      try { await Queue.pause(item) } catch { rejected = true }
      count = Queue.usingSlots().length
    }
    Queue.controlWarning = rejected && count > Queue.options().concurrency ? '部分任务未能暂停，请核对下载列表' : ''
    return count
  }

  private static async start(item: Download): Promise<void> {
    if (!Queue.bound(item)) { Queue.hold(item); return }
    if (Queue.planned(item)) {
      if (!Queue.preparing.has(item) && Queue.allowed(item)) Queue.prepareOriginal(item)
      return
    }
    if (item.rangeLanes === 1 && !Queue.fast.has(item.tid)) {
      // A queued resume may have waited behind other files. Check this
      // particular placeholder only at admission, before asking for a URL.
      item.busy = true
      try {
        if (!await Queue.restoreRanges(item) || !Queue.fast.has(item.tid)) { Queue.hold(item); return }
        if (Queue.syncAll || Queue.batching || Queue.controls.has(item) || !Queue.allowed(item) ||
          Queue.usingSlots().length >= Queue.options().concurrency) {
          Queue.fast.delete(item.tid)
          Queue.clearSource(item.tid)
          return
        }
      } finally { item.busy = false }
    }
    const hls = Queue.hls.get(item.tid)
    if (hls) {
      Queue.runHls(item, hls)
      return
    }
    const fast = Queue.fast.get(item.tid)
    if (fast) {
      if (item.platform === 'pan115' && fast instanceof DriveRanges && !fast.canStart()) return
      item.requireOwner = undefined
      Queue.runParallel(item, fast)
      return
    }
    const source = Queue.sources.get(item.tid)
    if (source?.denied()) {
      Queue.renewSystem(item, source)
      return
    }
    item.busy = true
    let observed = false
    try {
      const info = await request.agent.show(item.tid)
      if (!Queue.matchesStatus(item, info)) { Queue.hold(item); return }
      const progress = info.progress
      const state = progress.state
      if (state === request.agent.State.COMPLETED) {
        item.total = progress.sizes.length && progress.sizes[0] >= 0 ? progress.sizes[0] : progress.processed
        Queue.checkFile(item)
        return
      }
      if (state === request.agent.State.STOPPED || state === request.agent.State.REMOVED) {
        Queue.releaseTicket(item)
        Queue.clearSource(item.tid)
        item.phase = Phase.Lost
        return
      }
      if (state === request.agent.State.RUNNING || state === request.agent.State.WAITING ||
        state === request.agent.State.RETRYING) {
        observed = Queue.expectTicket(item)
        if (observed) item.phase = state === request.agent.State.RUNNING ? Phase.Running : Phase.Waiting
      }
      const task = await request.agent.getTask(Queue.ctx, item.tid)
      if (!Queue.matchesTask(item, task)) { Queue.hold(item); return }
      if (observed) Queue.claimTicket(item, task, true)
      // Relinquish the range-only proof durably before handing this task
      // to the OS. An ambiguous handoff cannot mint a new placeholder.
      const recovery = Queue.originals
      if (recovery?.rangeOwner(item)) {
        const previous = item.original
        const plain = recovery.leaveFastRanges(item, false)
        if (!plain) { Queue.hold(item); return }
        item.original = plain
        if (!Queue.save()) { item.original = previous; Queue.hold(item); return }
      }
      const resolver = source ?? Queue.recoverSource(item, task)
      if (item.sourceExpired && !resolver) throw new Error('expired')
      resolver?.watch(task)
      if (item.limit > 0) await task.setMaxSpeed(item.limit * 1024)
      // Opening the OS handle and applying a speed cap can both suspend.
      // A lower cap, bulk pause or sign-out may have arrived meanwhile.
      if (state === request.agent.State.PAUSED || state === request.agent.State.INITIALIZED ||
        state === request.agent.State.FAILED) {
        if (Queue.syncAll || Queue.batching || Queue.controls.has(item) || !Queue.allowed(item) ||
          Queue.usingSlots().length >= Queue.options().concurrency) return
        if (!Queue.claimTicket(item, task, false)) return
      } else Queue.claimTicket(item, task, true)
      if (state === request.agent.State.PAUSED) await task.resume()
      else if (state === request.agent.State.INITIALIZED || state === request.agent.State.FAILED) await task.start()
      item.requireOwner = undefined
      item.phase = Phase.Waiting
      item.detail = ''
      resetRate(item)
    } catch (err) {
      const code = (err as BusinessError).code
      if (observed && code !== 21900006) {
        item.detail = '暂时无法核对 115 下载任务，正在重试'
        return
      }
      Queue.releaseTicket(item)
      item.phase = code === 21900006 ? Phase.Lost : Phase.Failed
      item.detail = '系统错误 ' + code
    } finally {
      item.busy = false
    }
  }

  private static schedule(ms: number): void {
    if (Queue.timer >= 0) clearTimeout(Queue.timer)
    Queue.timer = setTimeout(() => {
      Queue.timer = -1
      Queue.tick()
    }, ms)
  }

  private static async tick(restore: boolean = false): Promise<void> {
    if (Queue.ticking) {
      Queue.pending = true
      Queue.syncAll = Queue.syncAll || restore
      return
    }
    Queue.ticking = true
    Queue.pending = false
    // A foreground sync must take priority even when a direct resume or a
    // newly added task reaches tick() ahead of its scheduled timer.
    restore = restore || Queue.syncAll
    Queue.syncAll = false
    try {
      let changed = false
      const items = Queue.index.items.slice()
      // Count all surviving whole-file requests before the first async
      // status check can wake a reader waiting on the same signed URL.
      if (restore) {
        for (const item of items) {
          if (active(item.phase) && !item.busy && item.original !== '' && !item.publishing && !item.integrity?.file && !Queue.planned(item) &&
            !item.rangeLanes && !Queue.fast.has(item.tid) && !Queue.hls.has(item.tid)) Queue.expectTicket(item)
        }
      }
      for (const item of items) {
        if (restore || active(item.phase)) {
          const before = item.phase
          const checkingFile = item.integrity?.file
          if (restore && before === Phase.Done) Queue.checkFile(item)
          else await Queue.refresh(item)
          if (canPause(item.phase) && !Queue.allowed(item)) {
            try { await Queue.pause(item) } catch { Queue.warning = '未能暂停已退出账号的下载' }
          }
          // A system task can move straight from Waiting to verification,
          // also Waiting. Persist its exact file identity even in that case.
          if (before !== item.phase || checkingFile !== item.integrity?.file) changed = true
        }
      }
      let count = await Queue.enforceLimit()
      for (const item of Queue.index.items.slice()) {
        if (Queue.syncAll || Queue.batching || count >= Queue.options().concurrency) break
        if (item.busy || item.phase !== Phase.Ready || Queue.controls.has(item)) continue
        if (!Queue.allowed(item)) {
          item.phase = Phase.Paused
          changed = true
          continue
        }
        await Queue.start(item)
        if (item.phase !== Phase.Ready || item.platform !== 'pan115') changed = true
        // A system start already dispatched before a reduction must settle
        // and be paused before any successor can be admitted.
        count = await Queue.enforceLimit()
      }
      if (changed) Queue.save()
    } finally {
      Queue.ticking = false
      if (Queue.pending || Queue.syncAll) Queue.schedule(0)
      else if (Queue.index.items.some((item: Download) => !item.integrity?.file && (active(item.phase) || item.phase === Phase.Ready))) {
        Queue.schedule(950)
      }
    }
  }

  private static async waitUntilIdle(item: Download): Promise<void> {
    for (let i = 0; item.busy && i < 40; i++) {
      await new Promise<void>((resolve: () => void) => { setTimeout(() => resolve(), 50) })
    }
    if (item.busy) throw new Error('任务正在更新，请稍后重试')
  }

  // UI actions, account revocation and a lowered cap can all target the same
  // task. Serialize by its live record, not the reservation ID (renewable).
  private static async control(row: Download, action: string): Promise<void> {
    const item = Queue.index.items.find((entry: Download) => entry.tid === row.tid && entry.file === row.file)
    if (!item) return
    const previous = Queue.controls.get(item)
    let release: () => void = () => {}
    const done = new Promise<void>((resolve) => { release = resolve })
    Queue.controls.set(item, done)
    try {
      if (previous) await previous
      if (!Queue.index.items.includes(item)) return
      if (!Queue.bound(item) && !(action === 'remove' && Queue.planned(item))) {
        Queue.hold(item)
        Queue.save()
        throw new Error('未能核对原下载任务')
      }
      if (action !== 'resume') Queue.interrupt(item)
      else if (Queue.preparing.has(item)) return
      if (item.busy) await Queue.waitUntilIdle(item)
      if (action === 'pause') await Queue.pauseOne(item)
      else if (action === 'resume') await Queue.resumeOne(item)
      else if (action === 'remove') await Queue.removeOne(item)
    } finally {
      if (Queue.controls.get(item) === done) Queue.controls.delete(item)
      release()
    }
  }

  static async pause(item: Download): Promise<void> {
    await Queue.control(item, 'pause')
  }

  static async resume(item: Download): Promise<void> {
    await Queue.control(item, 'resume')
    if (!Queue.batching) await Queue.tick()
  }

  static async remove(item: Download): Promise<void> {
    await Queue.control(item, 'remove')
  }

  static async batch(items: Download[], action: string): Promise<QueueResult> {
    if (Queue.batching || !['pause', 'resume', 'remove'].includes(action)) throw new Error('操作正在进行')
    const result: QueueResult = { applied: 0, failed: 0, retained: [], login: false }
    const selected = new Map<string, string>()
    for (const row of items) selected.set(row.tid, row.file)
    const targets = Queue.index.items.filter((item: Download) => selected.get(item.tid) === item.file)
    const attempted: Download[] = []
    Queue.batching = true
    try {
      for (const item of targets) {
        if ((action === 'pause' && !canPause(item.phase)) || (action === 'resume' && !canResume(item.phase))) {
          result.retained.push(item.tid)
          continue
        }
        try {
          await Queue.control(item, action)
          attempted.push(item)
        } catch (err) {
          result.failed++
          result.retained.push(item.tid)
          if ((err as Error).message === '请先登录下载时使用的账号') result.login = true
        }
      }
    } finally {
      Queue.batching = false
      await Queue.tick()
    }
    for (const item of attempted) {
      if (action === 'pause' && item.phase === Phase.Done) continue
      if (action === 'resume' && item.phase !== Phase.Done && item.phase !== Phase.Ready && !active(item.phase)) {
        result.failed++
        result.retained.push(item.tid)
      } else result.applied++
    }
    return result
  }

  private static async pauseOne(item: Download): Promise<void> {
    if (!canPause(item.phase)) return
    item.busy = true
    try {
      const fast = Queue.fast.get(item.tid)
      const hls = Queue.hls.get(item.tid)
      if (item.integrity?.file) Queue.checks.delete(item)
      else if (hls) await hls.pause()
      else if (fast) await fast.pause()
      else if (active(item.phase) && !Queue.planned(item)) {
        const task = await request.agent.getTask(Queue.ctx, item.tid)
        if (!Queue.matchesTask(item, task)) { Queue.hold(item); Queue.save(); return }
        try {
          await task.pause()
        } catch (err) {
          const info = await request.agent.show(item.tid)
          if (!Queue.matchesStatus(item, info)) { Queue.hold(item); Queue.save(); return }
          const now = info.progress
          if (now.state === request.agent.State.COMPLETED) {
            item.total = now.sizes.length && now.sizes[0] >= 0 ? now.sizes[0] : now.processed
            Queue.checkFile(item)
            Queue.save()
            return
          }
          if (now.state !== request.agent.State.PAUSED) throw new Error('任务未暂停')
        }
        Queue.releaseTicket(item)
      }
      item.phase = Phase.Paused
      item.detail = ''
      resetRate(item)
      Queue.save()
    } finally {
      item.busy = false
      if (!Queue.ticking && !Queue.batching) Queue.schedule(0)
    }
  }

  // Only a user retry may discard a conclusively mismatched sandbox file.
  // Never apply an old checkpoint to it, or remove a replacement at its path.
  private static async retryContent(item: Download): Promise<void> {
    const proof = item.integrity
    if (!proof?.file || !proof.mismatch || !Queue.selectedOwner(item.platform, item.owner)) {
      throw new Error('请先切换到下载时使用的账号')
    }
    const next = 'plan-' + util.generateRandomUUID(true)
    const original = Queue.originals?.redownload(item, next)
    if (!original || Queue.index.items.some((row: Download) => row.tid === next)) throw new Error('无法核对原下载任务')
    const rebind = (row: Download): void => {
      row.tid = next
      row.original = original
      row.integrity = { expected: proof.expected, lanes: proof.lanes }
      row.plannedLanes = proof.lanes
      row.phase = Phase.Ready
      row.received = 0
    }
    // Check the exact replacement before retiring the old reservation
    // or removing any bytes. Never publish the trial state to observers.
    const planned = JSON.parse(JSON.stringify(item)) as Download
    rebind(planned)
    if (!Queue.validPlan(planned)) throw new Error('无法核对原下载任务')
    const path = Queue.path(item)
    const same = (): boolean => !fs.accessSync(path) || OriginalFileCheck.same(item, path, proof.file!)
    if (!same()) throw new Error('本地文件已变化，请重新下载')
    item.busy = true
    try {
      if (item.transport === 'system' && !await Queue.retireTask(item)) return
      if (!Queue.bound(item) || !Queue.selectedOwner(item.platform, item.owner) ||
        Queue.index.items.some((row: Download) => row.tid === next) ||
        original !== Queue.originals?.redownload(item, next) || !same()) throw new Error('无法核对原下载任务')
      if (fs.accessSync(path)) fs.unlinkSync(path)
      const previousTid = item.tid
      rebind(item)
      Queue.rebindDocument(item, previousTid, item.file)
      item.retries = 0
      item.detail = ''
      item.transport = ''
      item.rangeMode = ''
      item.rangeReason = ''
      item.httpStatus = 0
      item.httpVersion = ''
      item.peakLanes = 0
      item.usedLanes = 0
      item.activeLanes = 0
      item.timedRanges = 0
      item.tlsRanges = 0
      resetRate(item)
      if (!Queue.save()) {
        item.phase = Phase.Paused
        throw new Error('未能保存下载任务')
      }
    } finally { item.busy = false }
  }

  private static async resumeOne(item: Download): Promise<void> {
    if (!canResume(item.phase)) return
    if (item.integrity?.file) {
      if (!Queue.allowed(item)) throw new Error('请先登录下载时使用的账号')
      if (item.integrity.mismatch) await Queue.retryContent(item)
      else { Queue.enqueueCheck(item); Queue.save() }
      return
    }
    if (item.publishing) { await Queue.publish(item); return }
    if (item.rangeReason === 'version-changed') {
      item.phase = Phase.Lost
      item.detail = ''
      Queue.save()
      return
    }
    if (!Queue.allowed(item)) throw new Error('请先登录下载时使用的账号')
    if (item.sourceExpired && !Queue.sources.has(item.tid)) {
      if (!Queue.candidate(item) || !Queue.renewableLocal(item)) {
        item.phase = Phase.Lost
        item.detail = '下载地址已失效，请重新解析'
        Queue.save()
        return
      }
      if (AccountStore.ownerId(item.platform) !== item.owner || AccountStore.downloadId(item.platform) !== item.owner) {
        throw new Error('请先切换到下载时使用的账号')
      }
      if (!item.rangeLanes) {
        item.busy = true
        try {
          if (!await Queue.emptyFailure(item)) {
            Queue.hold(item)
            item.detail = '无法核对原下载状态，任务已保留'
            Queue.save()
            throw new Error(item.detail)
          }
          const task = await request.agent.getTask(Queue.ctx, item.tid)
          if (!Queue.allowed(item) || !Queue.recoverSource(item, task)) throw new Error('未能核对原下载任务')
        } finally { item.busy = false }
      }
    }
    if (item.rangeLanes > 1 && !Queue.fast.has(item.tid)) {
      item.busy = true
      try {
        if (!await Queue.restoreRanges(item)) {
          if (item.sourceExpired) throw new Error('未能核对原下载任务')
          item.rangeLanes = 0
        } else if (!Queue.fast.has(item.tid)) return
      } finally {
        item.busy = false
        Queue.save()
      }
    }
    Queue.sources.get(item.tid)?.resetBudget()
    item.phase = Phase.Ready
    item.detail = ''
    Queue.save()
  }

  private static async removeOne(item: Download): Promise<void> {
    if (savingDownload(item)) throw new Error('文件正在保存，请稍后再试')
    item.busy = true
    try {
      Queue.checks.delete(item)
      const identity = item.integrity?.file || item.verifiedFile
      if (Queue.planned(item) || identity && !OriginalFileCheck.same(item, Queue.path(item), identity)) {
        Queue.moveSummary(item)
        Queue.index.items = Queue.index.items.filter((row: Download) => row !== item)
        item.phase = Phase.Lost
        Queue.save()
        return
      }
      const fast = Queue.fast.get(item.tid)
      if (fast) {
        await fast.pause()
        item.phase = Phase.Paused
        Queue.fast.delete(item.tid)
      }
      if (item.tid.startsWith('hls-')) {
        const hls = Queue.hls.get(item.tid)
        if (hls) await hls.pause()
        Queue.hls.delete(item.tid)
      } else if (!await Queue.retireTask(item)) {
        Queue.save()
        throw new Error('未能核对原下载任务')
      }
      const path = Queue.path(item)
      if (fs.accessSync(path) && (!identity || OriginalFileCheck.same(item, path, identity))) await fs.unlink(path)
      if (fs.accessSync(path + '.part')) await fs.unlink(path + '.part')
      Queue.clearMap(path + '.part')
      Queue.clearSource(item.tid)
      Queue.moveSummary(item)
      Queue.index.items = Queue.index.items.filter((row: Download) => row.tid !== item.tid)
      item.phase = Phase.Lost
      Queue.save()
    } finally {
      item.busy = false
      // A failed removal may have cancelled the only local reader. Keep
      // the original pinned and wait for an explicit retry, even on restart.
      if (item.integrity?.file && active(item.phase) && Queue.index.items.includes(item)) {
        item.phase = Phase.Paused
        item.detail = '移除失败，可重试或点开始重新校验'
        Queue.save()
      }
      Queue.schedule(0)
    }
  }

  static async exportFile(item: Download): Promise<boolean> {
    if (item.delivery === Delivery.Pending || item.delivery === Delivery.Saving) throw new Error('正在保存到下载目录')
    if (item.busy) throw new Error('文件正在使用')
    if (!Queue.verify(item)) throw new Error('文件缺失或大小不正确')
    item.busy = true
    try {
      const options = new picker.DocumentSaveOptions()
      options.newFileNames = [item.name]
      const uris = await new picker.DocumentViewPicker(Queue.ctx).save(options)
      if (uris.length === 0) return false
      // Recheck after the picker returns. Open the source before truncating a
      // destination so a disappeared download cannot destroy an existing file.
      if (!Queue.verify(item)) throw new Error('文件已失效')
      const source = await fs.open(Queue.path(item), fs.OpenMode.READ_ONLY)
      try {
        const file = await fs.open(uris[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
        try {
          await fs.copyFile(source.fd, file.fd)
          if ((await fs.stat(file.fd)).size !== item.received) throw new Error('导出的文件大小不一致')
        } finally {
          await fs.close(file.fd)
        }
      } finally {
        await fs.close(source.fd)
      }
      return true
    } finally {
      item.busy = false
    }
  }
}
