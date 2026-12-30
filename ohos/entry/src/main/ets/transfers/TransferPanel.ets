import { cardEffect } from '../core/BackdropLayer'
import { SymbolGlyphModifier } from '@kit.ArkUI'
import { pressLight } from '../core/TouchLight'
import { touchFeedback } from '../core/Feedback'
import { kind } from '../core/Links'
import { TemporaryCopies, TemporaryReview } from '../cloud/TemporaryCopies'
import { FileGlyph } from '../cloud/FileIcons'
import { UploadQueue } from '../cloud/uploads/UploadQueue'
import { IconAction, EmptyList, Sections } from '../core/Controls'
import { common } from '@kit.AbilityKit'
import { extension, mimeOf } from '../media/MediaFormat'
import { openOutside } from '../media/Preview'
import { FolderExport } from './FolderExport'
import { canSelectFolder } from './FolderWriter'
import { sections, TransferSection } from './Folder'
import { Queue } from './Queue'
import { WifiAccess } from './WifiAccess'
import { UploadList } from './UploadList'
import { Provider, providers } from '../core/Providers'
import { SYSTEM_DOWNLOAD_LABEL, limitsFor, active, canPause, canResume, displaySize, Download, DownloadFilter, downloadFilters, matchesDownload, isMedia, Phase, Delivery, deliveryNote, savingDownload, terminal } from './TransferModel'

interface TaskView { item: Download }
interface GroupView { group: TransferSection }
interface ConnectionProfile { id: string; label: string }
interface TransferFact { title: string; value: string }

function connectionProfiles(): ConnectionProfile[] {
  const profiles: ConnectionProfile[] = [{ id: '', label: '全局默认' }]
  for (const p of providers) {
    if (!limitsFor(p.id).length) continue
    profiles.push({ id: p.id, label: p.id === 'quark' ? '夸克直链' : p.label })
    if (p.id === 'quark') profiles.push({ id: 'quark_fast', label: '夸克快传' })
  }
  return profiles
}

function settingNumber(text: string, min: number, max: number, allowZero: boolean): number {
  if (!/^\d{1,8}$/.test(text)) return -1
  const n = Number(text)
  if (n === 0 && allowZero) return 0
  return n >= min && n <= max ? n : -1
}

function rangeNote(reason: string): string {
  switch (reason) {
    case 'manual-single': return '已选择单路'
    case 'rate-cap': return '已设置限速'
    case 'small-file': return '文件小于 16 MB'
    case 'unknown-size': return '文件大小未知'
    case 'unsupported': return '此来源不支持分片'
    case 'insecure-url': return '直链未使用 HTTPS'
    case 'pool-unavailable': return '流式连接不可用'
    case 'pool-session': return '流式会话创建失败'
    case 'wifi-default': return '默认网络已切换'
    case 'wifi-capabilities': return '未能读取网络能力'
    case 'wifi-type': return '未确认 Wi-Fi 连接'
    case 'wifi-metered': return '系统标记为计费网络'
    case 'wifi-cost': return '未能核对 Wi-Fi 计费状态'
    case 'wifi-app': return '未能读取应用网络'
    case 'wifi-occupied': return '应用已指定其他网络'
    case 'wifi-check': return '未能核对网络列表'
    case 'wifi-vpn': return '由 VPN 管理连接'
    case 'wifi-bind': return 'Wi-Fi 绑定失败'
    case 'wifi-confirm': return 'Wi-Fi 绑定未生效'
    case 'wifi-release': return '尚未解除上次绑定'
    case 'wifi-ready': return '非计费 Wi-Fi'
    case 'conversation': return '未确认本人会话'
    case 'history': return '未能读取快传记录'
    case 'message': return '原快传记录不可用'
    case 'send': return '本人快传未确认'
    case 'token': return '未取得快传授权'
    case 'ticket': return '未取得快传地址'
    case 'origin': return '快传来源未确认'
    case 'size': return '快传大小未确认'
    case 'range-ignored': return '服务器返回了完整文件'
    case 'no-validator': return '缺少可靠的文件版本标识'
    case 'version-changed': return '远端文件版本已变化'
    case 'range-mismatch': return '响应范围不匹配'
    case 'content-encoding': return '服务器压缩了分片'
    case 'limited': return '服务器限制请求'
    case 'denied': return '下载地址已失效'
    case 'transient': return '传输中断'
    case 'offline': return '网络连接中断'
    case 'storage': return '文件写入失败'
    case 'system-owned': return '已由系统接管'
    case 'reservation-mismatch':
    case 'reservation-unavailable': return '原任务无法恢复'
    case 'request-failed': return '分片请求失败'
    case 'invalid': return '分片校验失败'
    default: return ''
  }
}

function remainingTime(item: Download): string {
  if (item.phase !== Phase.Running || item.publishing || !Number.isSafeInteger(item.total) ||
    !Number.isSafeInteger(item.received) || item.received < 0 || item.received >= item.total ||
    !Number.isFinite(item.rate) || item.rate <= 0) return ''
  const seconds = Math.ceil((item.total - item.received) / item.rate)
  if (!Number.isSafeInteger(seconds) || seconds < 1) return ''
  if (seconds < 60) return seconds + ' 秒'
  const minutes = Math.ceil(seconds / 60)
  if (minutes < 60) return minutes + ' 分钟'
  const hours = Math.floor(minutes / 60)
  if (hours < 24) return hours + ' 小时' + (minutes % 60 ? ' ' + minutes % 60 + ' 分钟' : '')
  return Math.floor(hours / 24) + ' 天 ' + hours % 24 + ' 小时'
}

// Display only measured numbers and known labels. Task titles, URLs, account
// identifiers, temporary object keys and raw provider errors stay outside.
function transferFacts(item: Download, route: string = ''): TransferFact[] {
  const facts: TransferFact[] = []
  if (item.delivery && item.phase === Phase.Done) {
    const saved = item.delivery === Delivery.Saved ? (item.systemFolder ? SYSTEM_DOWNLOAD_LABEL : '已另存到所选目录') :
      item.delivery === Delivery.Failed ? '仅保存在应用内' :
        item.delivery === Delivery.Review ? '请核对下载目录' : '正在保存'
    facts.push({ title: '下载目录', value: saved })
  }
  if (item.platform === 'quark') facts.push({ title: '下载方式', value: item.fast ? '夸克快传' : '夸克直链' })
  if (item.platform === 'quark' && !item.fast && item.fastReason && rangeNote(item.fastReason)) {
    facts.push({ title: '快传回退', value: rangeNote(item.fastReason) })
  }
  if (item.platform) facts.push({ title: '临时转存', value: item.temporary ? '是' : '否' })
  const mode = item.transport === 'stream' ? '流式分片' : item.transport === 'agent-ranges' ? '系统分片' :
    item.transport === 'public' ? '公开直链分片' : item.transport === 'system' ? '系统下载' : ''
  if (mode) facts.push({ title: '传输方式', value: mode })
  const note = rangeNote(item.rangeReason)
  if (note) facts.push({ title: '分片状态', value: note })
  if (route && rangeNote(route)) facts.push({ title: '当前网络', value: rangeNote(route) })
  if (item.phase === Phase.Running) facts.push({ title: '当前速度', value: displaySize(item.rate) + '/s' })
  const remaining = remainingTime(item)
  if (remaining) facts.push({ title: '预计剩余', value: remaining })
  facts.push({ title: '限速', value: item.limit > 0 ? displaySize(item.limit * 1024) + '/s' : '不限速' })
  if (Number.isInteger(item.peakLanes) && item.peakLanes > 0) {
    facts.push({ title: '本次请求并发峰值', value: item.peakLanes + ' 路' })
    facts.push({ title: '本次接收并发峰值', value: Number.isInteger(item.usedLanes) && item.usedLanes > 0 ?
      item.usedLanes + ' 路' : '暂无数据' })
  }
  if (['1.0', '1.1', '2', '2.0', '3', '3.0'].includes(item.httpVersion)) {
    facts.push({ title: '探测协议', value: 'HTTP/' + item.httpVersion })
  }
  if (Number.isInteger(item.httpStatus) && item.httpStatus >= 100 && item.httpStatus <= 599) {
    facts.push({ title: '探测状态码', value: item.httpStatus.toString() })
  }
  if (Number.isInteger(item.timedRanges) && item.timedRanges > 0 && Number.isInteger(item.tlsRanges) &&
    item.tlsRanges >= 0 && item.tlsRanges <= item.timedRanges) {
    facts.push({ title: '有 TLS 握手耗时的分片', value: item.tlsRanges + ' / ' + item.timedRanges })
  }
  if (Number.isInteger(item.retries) && item.retries >= 0) {
    facts.push({ title: '应用累计重试', value: item.retries + ' 次' })
  }
  return facts
}

@Component
struct TransferNumber {
  @Prop title: string = ''
  @Prop hint: string = ''
  @Prop min: number = 0
  @Prop max: number = 0
  @Prop allowZero: boolean = false
  @Prop @Watch('resetDraft') value: number = 0
  @State private draft: string = ''
  private pending: boolean = false
  change: (value: number) => void = () => {}

  aboutToAppear(): void { this.resetDraft() }

  private resetDraft(): void {
    if (!this.pending) this.draft = this.value.toString()
  }

  private applyValue(): void {
    // Done can be followed by a blur. Commit the same edit exactly once.
    if (!this.pending) return
    this.pending = false
    const n = settingNumber(this.draft, this.min, this.max, this.allowZero)
    if (n < 0) {
      this.resetDraft()
      this.getUIContext().getPromptAction().showToast({ message: '请输入' + (this.allowZero ? ' 0 或' : '') +
        ' ' + this.min + ' 至 ' + this.max + ' 的整数' })
      return
    }
    this.draft = n.toString()
    if (n !== this.value) this.change(n)
  }

  build() {
    Row({ space: 8 }) {
      Column({ space: 2 }) {
        Text(this.title).fontSize(16).fontColor($r('app.color.ink'))
        Text(this.hint).fontSize(12).fontColor($r('app.color.muted'))
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      TextInput({ text: this.draft }).type(InputType.Number).selectAll(true).enterKeyType(EnterKeyType.Done)
        .width(this.max > 100 ? 112 : 76).height(40).padding({ left: 8, right: 8 })
        .backgroundColor($r('app.color.soft')).fontColor($r('app.color.ink')).fontSize(16)
        .textAlign(TextAlign.Center).accessibilityText(this.title)
        .onChange((value: string) => { this.pending = true; this.draft = value })
        .onSubmit(() => this.applyValue())
        .onEditChange((editing: boolean) => { if (!editing) this.applyValue() })
    }.width('100%').constraintSize({ minHeight: 72 }).padding({ top: 8, bottom: 8 })
  }
}

@Component
struct TransferChoice {
  @Prop title: string = ''
  @Prop checked: boolean = false
  tap: () => void = () => {}

  build() {
    Button(this.title).attributeModifier(pressLight).height(36).fontSize(14).fontWeight(FontWeight.Medium)
      .padding({ left: 12, right: 12 })
      .backgroundColor(this.checked ? '#0A59F7' : $r('app.color.soft'))
      .fontColor(this.checked ? Color.White : $r('app.color.link')).onClick(() => this.tap())
  }
}

@Component
export struct TransferPanel {
  @Prop tint: string = ''
  @Prop frosted: boolean = false
  @Prop @Watch('syncTimer') activeTab: boolean = false
  @Prop @Watch('syncTimer') foreground: boolean = true
  @Prop nested: boolean = false
  @Prop bottomInset: number = 8
  @Prop @Watch('refresh') revision: number = 0
  onBackReady?: (handler: () => boolean) => () => void
  onBack: (handler: () => boolean) => void = () => {}
  onPlay: (url: string, title: string) => void = () => {}
  onPlayDuringDownload: (item: Download) => void = () => {}
  onPreview: (path: string, title: string) => void = () => {}
  @State private rows: Download[] = []
  @State private buckets: TransferSection[] = []
  @State private expanded: string[] = []
  @State private selected: string[] = []
  @State private operating: boolean = false
  @State private leaving: boolean = false
  @State private settings: boolean = false
  @State private folderLabel: string = ''
  @State private choosingFolder: boolean = false
  private folderRevision: number = 0
  @State private reviews: TemporaryReview[] = []
  private viewCopy?: TemporaryReview
  onTemporary: (platform: string, id: string) => void = () => {}
  onRetryLogin?: (item: Download) => boolean
  onOpen: (platform: string, id: string) => void = () => {}
  onCopy: (value: string) => Promise<boolean> = () => Promise.resolve(false)
  @State private inspecting: boolean = false
  @State private facts: TransferFact[] = []
  private inspectedId: string = ''
  private inspectedRoute: string = ''
  @State @Watch('groupDownloads') private tab: number = 0
  @State @Watch('groupDownloads') private statusFilter: DownloadFilter = DownloadFilter.All
  @State private visibleCount: number = 0
  @State private uploads: boolean = false
  @State private uploadFilter: number = 0
  @State private concurrent: number = 3
  @State private crossConcurrent: number = 3
  @State private limit: number = 0
  @State private retries: number = 64
  @State private lanes: number = 0
  @State private profile: number = 0
  private readonly profiles: ConnectionProfile[] = connectionProfiles()
  @State private parallel: boolean = false
  @State private wifi: boolean = false
  @State private quarkFast: boolean = true
  @State private quarkGuest: boolean = false
  @State private ucGuest: boolean = true
  @State private temporaryShares: boolean = true
  @State private throughput: number = 0
  @State private warning: string = ''
  @State private exporting: string = ''
  @State private exportCount: number = 0
  private timer: number = -1
  private exportRevision: number = 0
  private loginRevision: number = 0
  private panelBack?: () => boolean
  private releaseBack?: () => void

  aboutToAppear(): void {
    if (this.nested) {
      const back = (): boolean => this.previous()
      this.panelBack = back
      this.releaseBack = this.onBackReady?.(back)
    }
    this.syncTimer()
  }

  private previous(): boolean {
    if (this.leaving || !this.activeTab || !this.foreground) return true
    if (this.inspecting) this.inspecting = false
    else if (this.settings) this.settings = false
    else if (this.selected.length) this.selected = []
    else {
      // The outgoing destination can still be mounted during the next push.
      this.leaving = true
      this.syncTimer()
      return false
    }
    return true
  }

  private syncTimer(): void {
    this.loginRevision++
    if (this.timer >= 0) clearInterval(this.timer)
    this.timer = -1
    if (this.leaving || !this.activeTab || !this.foreground) return
    this.refresh()
    this.reconcile()
    let lastSync = Date.now()
    this.timer = setInterval(() => {
      // Detect a foreground return even when ArkUI retains the tab instance.
      if (Date.now() - lastSync > 15000) {
        this.reconcile()
        lastSync = Date.now()
      }
      this.refresh()
    }, 1100)
  }

  aboutToDisappear(): void {
    this.panelBack = undefined
    this.releaseBack?.()
    this.releaseBack = undefined
    this.loginRevision++
    this.folderRevision++
    this.choosingFolder = false
    this.exportRevision++
    this.exporting = ''
    if (this.timer >= 0) clearInterval(this.timer)
    this.timer = -1
  }

  private async reconcile(): Promise<void> {
    try {
      await Queue.reconcile()
      if (this.timer >= 0) this.refresh()
    } catch (_) {
      if (this.timer >= 0) this.warning = '未能同步系统下载任务'
    }
  }

  private refresh(): void {
    const config = Queue.options()
    this.folderLabel = Queue.folderLabel()
    this.concurrent = config.concurrency
    this.crossConcurrent = config.crossTransferConcurrent
    this.limit = config.limit
    this.retries = config.retryLimit
    this.wifi = config.wifi
    this.parallel = config.parallel
    this.quarkFast = config.quarkFast
    this.quarkGuest = config.quarkGuest
    this.ucGuest = config.ucGuest
    this.temporaryShares = config.temporaryShares
    this.lanes = Queue.connectionSetting(this.profileId())
    this.warning = Queue.warning || Queue.controlWarning || Queue.cleanupWarning || Queue.folderWarning
    if (this.settings) this.refreshReviews()
    this.rows = Queue.all()
    if (this.inspecting) {
      const current = this.rows.find((row: Download) => row.tid === this.inspectedId)
      if (current) this.facts = transferFacts(current, this.inspectedRoute)
      else this.inspecting = false
    }
    this.groupDownloads()
  }

  private groupDownloads(): void {
    const rows = this.matching()
    this.visibleCount = rows.length
    let running = 0
    let total = 0
    for (const item of rows) {
      if (item.phase !== Phase.Running) continue
      running++
      total += item.rate
    }
    this.throughput = running > 1 ? total : 0
    this.buckets = sections(rows, this.rows)
    if (this.selected.length) {
      const visible = new Set(rows.map((item: Download) => item.tid))
      this.selected = this.selected.filter((id: string) => visible.has(id))
    }
  }

  private matching(): Download[] {
    return this.rows.filter((item: Download) => matchesDownload(item, this.tab, this.statusFilter))
  }

  private toggleUploads(): void {
    this.loginRevision++
    this.uploads = !this.uploads
  }

  private toggleSettings(): void {
    this.loginRevision++
    this.refreshReviews()
    this.settings = !this.settings
  }

  private chooseTab(index: number): void {
    if (this.tab === index) return
    this.loginRevision++
    this.statusFilter = DownloadFilter.All
    this.tab = index
  }

  private chooseStatus(index: number): void {
    const options = downloadFilters(this.tab)
    if (index < 0 || index >= options.length || options[index] === this.statusFilter) return
    this.loginRevision++
    this.statusFilter = options[index]
  }

  private selectVisible(): void {
    const ids = this.matching().map((row: Download) => row.tid)
    const selected = new Set(this.selected)
    this.selected = ids.every((id: string) => selected.has(id)) ? [] : ids
  }

  private toggle(id: string): void {
    this.loginRevision++
    if (this.selected.includes(id)) {
      this.selected = this.selected.filter((value: string) => value !== id)
    } else {
      this.selected = this.selected.concat([id])
    }
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message })
  }

  private playable(item: Download): boolean {
    return item.phase === Phase.Running && item.transport === 'stream' && item.received > 0 && isMedia(item.name)
  }

  private async open(item: Download, outside: boolean): Promise<void> {
    this.loginRevision++
    if (!Queue.verify(item)) {
      this.refresh()
      this.toast('文件缺失或大小不正确，请重新下载')
      return
    }
    const path = Queue.path(item)
    if (outside) {
      try {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext
        await openOutside(context, path, mimeOf(extension(item.name, path)))
      } catch (_) {
        this.toast('未找到可打开此文件的应用，请先导出')
      }
    } else if (isMedia(item.name)) {
      this.onPlay(path, item.name)
    } else {
      this.onPreview(path, item.name)
    }
  }

  private async save(item: Download): Promise<void> {
    this.loginRevision++
    if (item.delivery === Delivery.Pending || item.delivery === Delivery.Saving) {
      this.toast('正在保存到下载目录')
      return
    }
    try {
      if (await Queue.exportFile(item)) this.toast('文件已导出')
    } catch (_) {
      this.refresh()
      this.toast(item.phase === Phase.Invalid ? '文件缺失或大小不正确，请重新下载' : '导出未完成，请检查目标文件夹和剩余空间')
    }
  }

  private async operate(items: Download[], action: string): Promise<void> {
    if (!items.length || this.operating) return
    if (items.some((row: Download) => !matchesDownload(row, this.tab, this.statusFilter))) {
      this.refresh()
      this.toast('任务列表已变化，请重新选择')
      return
    }
    this.operating = true
    touchFeedback()
    const selecting = this.selected.length > 0
    // A different task can hold the scheduler open after a login failure.
    // Neither a changed reservation nor a later visit owns this navigation.
    const revision = this.loginRevision
    const tid = items[0].tid
    const file = items[0].file
    const owner = items[0].owner
    const platform = items[0].platform
    try {
      const result = await Queue.batch(items, action)
      if (selecting) this.selected = result.retained
      if (result.login && !selecting && action === 'resume' && items.length === 1) {
        if (revision !== this.loginRevision || !this.activeTab || this.uploads || this.settings ||
          this.inspecting || this.exporting || this.selected.length) return
        const row = Queue.all().find((entry: Download) => entry.tid === tid && entry.file === file &&
          entry.owner === owner && entry.platform === platform)
        if (!row || !canResume(row.phase) || !matchesDownload(row, this.tab, this.statusFilter)) return
        if (this.onRetryLogin?.(row)) return
      }
      if (selecting || result.failed) {
        const label = action === 'pause' ? '已暂停' : action === 'remove' ? '已删除' : '已加入队列'
        const summary = label + ' ' + result.applied + ' 项'
        this.toast(summary + (result.failed ? '，' + result.failed + ' 项未完成' : '') +
          (result.login ? '，请先登录下载时使用的账号' : ''))
      }
    } catch {
      this.toast('操作未完成，请核对下载列表')
    } finally {
      this.operating = false
      this.refresh()
    }
  }

  private askRemove(items: Download[]): void {
    if (this.operating || !items.length) return
    if (items.some(savingDownload)) {
      this.toast('文件正在保存，请稍后再试')
      return
    }
    const tab = this.tab
    const filter = this.statusFilter
    const targets = new Map<string, string>()
    for (const item of items) targets.set(item.tid, item.file)
    let answered = false
    this.getUIContext().showAlertDialog({
      title: '删除下载任务？',
      message: '将停止所选的 ' + items.length + ' 个任务并删除应用内文件。已导出的副本会保留。',
      primaryButton: { value: '取消', action: () => { answered = true } },
      secondaryButton: { value: '删除', fontColor: $r('app.color.danger'), action: () => {
        if (answered) return
        answered = true
        // A queued original may have obtained a new system id, or a job
        // may have left the filtered list while confirmation was open.
        const current = Queue.all().filter((row: Download) =>
          targets.get(row.tid) === row.file && !savingDownload(row) && matchesDownload(row, tab, filter))
        if (this.tab !== tab || this.statusFilter !== filter || targets.size !== items.length ||
          current.length !== items.length) {
          this.refresh()
          this.toast('任务列表已变化，请重新选择')
          return
        }
        this.operate(current, 'remove')
      } }
    })
  }

  private group(): Download[] {
    const selected = new Set(this.selected)
    return this.matching().filter((row: Download) => selected.has(row.tid))
  }

  private update(max: number, wifi: boolean, limit: number, parallel: boolean, retries: number): void {
    Queue.configure(max, wifi, limit, parallel, Queue.options().driveConnections, retries)
    this.refresh()
  }

  private updateUploads(count: number): void {
    Queue.configureCrossTransfer(count)
    this.crossConcurrent = Queue.options().crossTransferConcurrent
    UploadQueue.setConcurrency(this.crossConcurrent)
  }

  private sources(fast: boolean, quark: boolean, uc: boolean, temporary: boolean): void {
    Queue.configureSources(fast, quark, uc, temporary)
    this.refresh()
  }

  private inspect(item: Download): void {
    this.loginRevision++
    this.inspectedId = item.tid
    this.inspectedRoute = item.wifi ? WifiAccess.status() || 'wifi-ready' : ''
    this.facts = transferFacts(item, this.inspectedRoute)
    this.inspecting = true
  }

  private exportable(group: TransferSection): boolean {
    if (this.exporting || group.failed || group.stopped || !group.count || group.done !== group.count ||
      group.items.length !== group.count) return false
    const first = group.items[0]
    return group.items.every((row: Download) =>
      !!row.safePath?.length && row.platform === first.platform && row.owner === first.owner &&
      row.delivery !== Delivery.Pending && row.delivery !== Delivery.Saving)
  }

  private selectGroup(group: TransferSection): void {
    this.loginRevision++
    const ids = new Set(this.selected)
    const visible = group.items.filter((item: Download) => matchesDownload(item, this.tab, this.statusFilter))
    const all = visible.every((item: Download) => ids.has(item.tid))
    for (const item of visible) {
      if (all) ids.delete(item.tid)
      else ids.add(item.tid)
    }
    this.selected = Array.from(ids)
  }

  private expand(id: string): void {
    this.loginRevision++
    this.expanded = this.expanded.includes(id) ?
      this.expanded.filter((key: string) => key !== id) : this.expanded.concat([id])
  }

  private menuIcon(icon: Resource): SymbolGlyphModifier {
    return new SymbolGlyphModifier(icon).fontSize(20).fontColor([$r('app.color.ink')])
  }

  @Builder
  private groupMenu(group: TransferSection) {
    Menu() {
      if (canSelectFolder()) {
        MenuItem({ content: group.removed ? '仅导出剩余文件' : '按目录导出', symbolEndIcon: this.menuIcon($r('sys.symbol.folder')) })
          .onClick(() => { this.saveGroup(group) })
      }
      MenuItem({ content: '多选', symbolEndIcon: this.menuIcon($r('sys.symbol.checkmark_circle')) })
        .onClick(() => this.selectGroup(group))
    }
  }

  private async saveGroup(group: TransferSection): Promise<void> {
    if (!this.exportable(group)) return
    this.loginRevision++
    this.exporting = group.id
    this.exportCount = 0
    const revision = ++this.exportRevision
    const active = (): boolean => this.exportRevision === revision && this.exporting === group.id
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const copied = await FolderExport.save(context, group, active, (done: number) => {
        if (active()) this.exportCount = done
      })
      if (copied && active()) this.toast('已导出 ' + copied + ' 个文件')
    } catch (error) {
      if (!active()) return
      const reason = (error as Error).message
      if (reason === 'export-unsupported') this.toast('此设备不支持选择文件夹')
      else if (reason === 'export-source') this.toast('下载文件已变化，请检查后再导出')
      else if (reason === 'export-busy') this.toast('文件正在使用')
      else if (reason === 'export-path') this.toast('请选择可写入的本机文件夹')
      else if (reason === 'export-partial') this.toast('已导出 ' + this.exportCount + ' 个文件，其余文件导出失败')
      else this.toast('导出未完成，请检查目标文件夹和剩余空间')
    } finally {
      if (active()) {
        this.exporting = ''
        this.refresh()
      }
    }
  }

  @Builder
  private fileMenu(item: Download) {
    Menu() {
      MenuItem({ content: '导出到文件管理', symbolEndIcon: this.menuIcon($r('sys.symbol.folder')) })
        .onClick(() => { this.save(item) })
      MenuItem({ content: '用其他应用打开', symbolEndIcon: this.menuIcon($r('sys.symbol.share')) })
        .onClick(() => { this.open(item, true) })
      MenuItem({ content: '下载详情', symbolEndIcon: this.menuIcon($r('sys.symbol.doc_text')) })
        .onClick(() => this.inspect(item))
      MenuItem({ content: '多选', symbolEndIcon: this.menuIcon($r('sys.symbol.checkmark_circle')) })
        .onClick(() => this.toggle(item.tid))
    }
  }

  private profileId(): string {
    return this.profiles[this.profile]?.id ?? ''
  }

  private laneName(lanes: number): string {
    if (lanes === -1) return '跟随全局'
    return lanes === 0 ? '自动' : lanes === 1 ? '单路' : lanes + ' 路'
  }

  private async changeFolder(reset: boolean): Promise<void> {
    if (this.choosingFolder || !this.settings || !this.activeTab) return
    touchFeedback()
    const revision = ++this.folderRevision
    const current = (): boolean => revision === this.folderRevision && this.activeTab && this.settings
    this.choosingFolder = true
    try {
      const pending = Queue.unfinished()
      let include: Download[] = []
      if (reset && !this.folderLabel) {
        const assigned = pending.filter((row: Download) => !!row.folderId)
        if (!assigned.length) return
        try {
          const answer = await this.getUIContext().getPromptAction().showDialog({
            title: '恢复默认下载目录',
            message: '有 ' + assigned.length + ' 个任务仍使用之前的下载目录。',
            buttons: [
              { text: '取消', color: $r('app.color.ink') },
              { text: '恢复默认', color: $r('app.color.link') }
            ]
          })
          if (!current() || answer.index !== 1) return
          include = assigned
        } catch { return }
      } else if (pending.length) {
        try {
          const answer = await this.getUIContext().getPromptAction().showDialog({
            title: reset ? '恢复默认下载目录' : '更改下载目录',
            message: '是否同时更改 ' + pending.length + ' 个未完成任务的保存位置？',
            buttons: [
              { text: '仅新任务', color: $r('app.color.link') },
              { text: '包括未完成任务', color: $r('app.color.link') },
              { text: '取消', color: $r('app.color.ink') }
            ]
          })
          if (!current() || (answer.index !== 0 && answer.index !== 1)) return
          if (answer.index === 1) include = pending
        } catch { return }
      }
      if (await Queue.changeFolder(reset, include, current) && current()) this.refresh()
    } catch (error) {
      if (!current()) return
      const reason = (error as Error).message
      this.toast(reason === 'export-unsupported' ? '此设备不支持选择文件夹' :
        reason === 'index' ? '目录设置未保存，请检查剩余空间' : '无法使用此目录，请选择其他本地文件夹')
    } finally {
      if (revision === this.folderRevision) this.choosingFolder = false
    }
  }

  @Builder
  private downloadFolder() {
    Row({ space: 10 }) {
      Row({ space: 10 }) {
        Column({ space: 2 }) {
          Text('下载目录').fontSize(16).fontColor($r('app.color.ink'))
          Text(this.folderLabel || SYSTEM_DOWNLOAD_LABEL).fontSize(12).fontColor($r('app.color.muted'))
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (canSelectFolder()) {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([$r('app.color.muted')])
        }
      }.layoutWeight(1).constraintSize({ minHeight: 72 }).padding({ top: 6, bottom: 6 })
        .enabled(canSelectFolder() && !this.choosingFolder).accessibilityGroup(true)
        .accessibilityText((canSelectFolder() ? '更改下载目录，' : '下载目录，') + (this.folderLabel || SYSTEM_DOWNLOAD_LABEL))
        .onClick(() => { this.changeFolder(false) }).attributeModifier(pressLight)
      if (this.folderLabel || this.rows.some((row: Download) => !!row.folderId && !terminal(row.phase))) {
        Button('恢复默认').fontSize(14).height(40).fontColor($r('app.color.link'))
          .backgroundColor(Color.Transparent).enabled(!this.choosingFolder).attributeModifier(pressLight)
          .accessibilityText('恢复默认下载目录').onClick(() => { this.changeFolder(true) })
      }
    }.width('100%')
  }

  @Builder
  private divider() {
    Divider().strokeWidth(0.5).color($r('app.color.files_divider'))
  }

  @Builder
  private settingSwitch(title: string, hint: string, read: () => boolean, change: (value: boolean) => void) {
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        Text(title).fontSize(16).fontColor($r('app.color.ink'))
        if (hint) {
          Text(hint).fontSize(12).fontColor($r('app.color.muted'))
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Toggle({ type: ToggleType.Switch, isOn: read() }).selectedColor('#0A59F7')
        .accessibilityText(title).onChange(change)
    }.width('100%').constraintSize({ minHeight: hint ? 72 : 52 }).padding({ top: 6, bottom: 6 })
  }

  @Builder
  private connections() {
    Column({ space: 10 }) {
      Text('单文件并发上限').fontSize(16).fontColor($r('app.color.ink'))
      Row({ space: 8 }) {
        Select(this.profiles.map((p: ConnectionProfile): SelectOption => { return { value: p.label } }))
          .selected(this.profile).value(this.profiles[this.profile].label).font({ size: 14 })
          .layoutWeight(1).accessibilityText('选择网盘')
          .onSelect((idx: number) => {
            if (idx < 0 || idx >= this.profiles.length) return
            this.profile = idx
            this.lanes = Queue.connectionSetting(this.profileId())
          })
        Select(limitsFor(this.profileId()).map((count: number): SelectOption => { return { value: this.laneName(count) } }))
          .selected(limitsFor(this.profileId()).indexOf(this.lanes)).value(this.laneName(this.lanes))
          .font({ size: 14 }).layoutWeight(1).accessibilityText('并发上限')
          .onSelect((idx: number) => {
            const id = this.profileId()
            const choices = limitsFor(id)
            if (idx < 0 || idx >= choices.length) return
            Queue.setConnections(id, choices[idx])
            this.lanes = Queue.connectionSetting(id)
          })
      }.width('100%')
    }.alignItems(HorizontalAlign.Start).width('100%').padding({ top: 14, bottom: 14 })
  }

  private refreshReviews(): void {
    const next = TemporaryCopies.reviews()
    if (this.reviews.length !== next.length || next.some((r: TemporaryReview, i: number) =>
      r.id !== this.reviews[i].id || r.ready !== this.reviews[i].ready)) this.reviews = next
  }

  @Builder
  private retained(row: TemporaryReview) {
    Row({ space: 6 }) {
      Column({ space: 3 }) {
        Text(providers.find((p: Provider) => p.id === row.platform)?.label ?? '网盘').fontSize(15)
          .fontColor($r('app.color.ink')).maxLines(1)
        Text(row.path).fontColor($r('app.color.muted')).fontSize(12)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      if (row.ready) {
        IconAction({ glyph: $r('sys.symbol.arrow_clockwise'), label: '重新检查临时副本', action: () => {
          if (TemporaryCopies.recheck(row.id)) this.toast('正在重新核对')
          else this.refreshReviews()
        } })
      }
      if (!this.nested) {
        IconAction({ glyph: $r('sys.symbol.folder'), label: '查看临时目录', action: () => {
          this.viewCopy = row
          this.settings = false
        } })
      }
    }.width('100%').padding({ top: 8, bottom: 8 })
  }

  @Builder
  preferences() {
    Column({ space: 12 }) {
      Column() {
        this.downloadFolder()
        this.divider()
        this.settingSwitch('仅 Wi-Fi 下载', '', () => this.wifi, (value: boolean) => {
          this.update(this.concurrent, value, this.limit, this.parallel, this.retries)
        })
        this.divider()
        TransferNumber({ title: '同时下载', hint: '1 至 32 个任务', min: 1, max: 32, value: this.concurrent,
          change: (n: number) => this.update(n, this.wifi, this.limit, this.parallel, this.retries) })
        this.divider()
        TransferNumber({ title: '同时上传与复制', hint: '上传与跨网盘复制合计 1 至 8 个任务', min: 1, max: 8,
          value: this.crossConcurrent, change: (n: number) => this.updateUploads(n) })
        this.divider()
        TransferNumber({ title: '每项限速 (KB/s)', hint: '0 不限速，最低 16 KB/s', min: 16, max: 10000000,
          allowZero: true, value: this.limit,
          change: (n: number) => this.update(this.concurrent, this.wifi, n, this.parallel, this.retries) })
        this.divider()
        TransferNumber({ title: '分片重试上限', hint: '每个分片 0 至 64 次', min: 0, max: 64, value: this.retries,
          change: (n: number) => this.update(this.concurrent, this.wifi, this.limit, this.parallel, n) })
        this.divider()
        this.connections()
      }.width('100%').padding({ left: 12, right: 12 }).borderRadius(16)
        .backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
      Text('下载方式').fontSize(14).fontColor($r('app.color.muted')).padding({ left: 12 })
      Column() {
        this.settingSwitch('夸克快传', '仅用于夸克个人网盘文件', () => this.quarkFast, (value: boolean) => {
          this.sources(value, this.quarkGuest, this.ucGuest, this.temporaryShares)
        })
        this.divider()
        this.settingSwitch('夸克游客直下', '适用于不超过 50 MB 的分享文件', () => this.quarkGuest, (value: boolean) => {
          this.sources(this.quarkFast, value, this.ucGuest, this.temporaryShares)
        })
        this.divider()
        this.settingSwitch('UC 游客直下', '', () => this.ucGuest, (value: boolean) => {
          this.sources(this.quarkFast, this.quarkGuest, value, this.temporaryShares)
        })
        this.divider()
        this.settingSwitch('分享临时转存', '下载或预览结束后，自动清理已核实的副本', () => this.temporaryShares,
          (value: boolean) => { this.sources(this.quarkFast, this.quarkGuest, this.ucGuest, value) })
        this.divider()
        this.settingSwitch('公开直链分片', '', () => this.parallel, (value: boolean) => {
          this.update(this.concurrent, this.wifi, this.limit, value, this.retries)
        })
      }.width('100%').padding({ left: 12, right: 12 }).borderRadius(16)
        .backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
      if (this.reviews.length > 0) {
        Column() {
          Text('待核对的临时副本').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
            .margin({ top: 12, bottom: 4 })
          ForEach(this.reviews, (row: TemporaryReview) => {
            this.retained(row)
          }, (row: TemporaryReview) => row.id + String(row.ready))
        }.alignItems(HorizontalAlign.Start).width('100%').padding({ left: 12, right: 12 }).borderRadius(16)
          .backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
      }
      Text('下载完成后另存到下载目录，应用内保留原件。' +
        '调低同时下载数会暂停超额任务。网络、分片、限速和重试设置对新任务生效。').fontSize(12).fontColor($r('app.color.muted'))
        .padding({ left: 12, right: 12 })
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ top: 8, left: 16, right: 16, bottom: 24 })
  }

  @Builder
  private diagnostics() {
    Scroll() {
      Column({ space: 12 }) {
        Column() {
          ForEach(this.facts, (fact: TransferFact, index: number) => {
            if (index) { this.divider() }
            Row({ space: 12 }) {
              Text(fact.title).fontSize(15).fontColor($r('app.color.ink')).layoutWeight(1)
              Text(fact.value).fontSize(14).fontColor($r('app.color.muted')).textAlign(TextAlign.End)
                .constraintSize({ maxWidth: '55%' })
            }.width('100%').constraintSize({ minHeight: 48 }).padding({ top: 6, bottom: 6 })
          }, (fact: TransferFact, index: number) => index + ':' + fact.title + ':' + fact.value)
        }.padding({ left: 12, right: 12 }).width('100%').borderRadius(16)
          .backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
        TransferChoice({ title: '多选', tap: () => {
          this.inspecting = false
          this.toggle(this.inspectedId)
        } })
      }.width('100%').padding({ top: 8, left: 16, right: 16, bottom: 24 })
    }.width('100%').scrollBar(BarState.Auto)
  }

  @Builder
  private transferActions(getItems: () => Download[]) {
    if (getItems().some((f: Download) => canPause(f.phase))) {
      IconAction({ glyph: $r('sys.symbol.pause'), label: '暂停', action: () => { this.operate(getItems(), 'pause') } })
    }
    if ((this.selected.length || !getItems().some((f: Download) => canPause(f.phase))) &&
      getItems().some((f: Download) => canResume(f.phase))) {
      IconAction({ glyph: $r('sys.symbol.play_fill'), label: '开始', action: () => { this.operate(getItems(), 'resume') } })
    }
    IconAction({ glyph: $r('sys.symbol.trash'), label: '删除', action: () => this.askRemove(getItems()) })
  }

  @Builder
  private task(view: TaskView) {
    if (!this.selected.length && view.item.phase === Phase.Done) {
      Column() { this.taskRow({ item: view.item }) }.width('100%').borderRadius(20)
        .bindContextMenu(this.fileMenu(view.item), ResponseType.LongPress, {
          preview: MenuPreviewMode.IMAGE, hapticFeedbackMode: HapticFeedbackMode.AUTO
        })
    } else {
      Column() { this.taskRow({ item: view.item }) }.width('100%')
        .accessibilityDescription(this.selected.length ? '长按切换选中状态' : '长按查看下载详情')
        .gesture(LongPressGesture().onAction(() => {
          touchFeedback()
          if (this.selected.length) this.toggle(view.item.tid)
          else this.inspect(view.item)
        }))
    }
  }

  @Builder
  private taskRow(view: TaskView) {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        if (this.selected.length) {
          Checkbox({ name: view.item.tid }).select(this.selected.includes(view.item.tid)).selectedColor($r('app.color.link'))
            .width(20).height(20).onChange((checked: boolean) => {
              if (checked !== this.selected.includes(view.item.tid)) this.toggle(view.item.tid)
            })
        } else {
          FileGlyph({ name: view.item.name, folder: false, extent: 36 })
            .accessibilityDescription(this.playable(view.item) ? '点按任务边下边播' : '')
        }
        Column({ space: 4 }) {
          Text(view.item.relativePath || view.item.name).fontWeight(FontWeight.Medium).fontSize(16)
            .fontColor($r('app.color.ink')).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (view.item.phase === Phase.Done || view.item.owner) {
            Row({ space: 6 }) {
              if (view.item.phase === Phase.Done) {
                Text(displaySize(view.item.received)).fontSize(12).fontColor($r('app.color.muted')).maxLines(1)
                if (savingDownload(view.item)) {
                  LoadingProgress().width(16).height(16).color($r('app.color.link')).accessibilityText('正在保存到下载目录')
                } else if (!view.item.delivery || view.item.delivery === Delivery.Saved) {
                  SymbolGlyph($r('sys.symbol.checkmark')).fontColor([$r('app.color.done')]).fontSize(14)
                }
              }
              if (view.item.owner) {
                Text(Queue.ownerTitle(view.item)).fontSize(12).fontColor($r('app.color.muted')).layoutWeight(1)
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }.width('100%')
          }
          if (deliveryNote(view.item)) {
            Text(deliveryNote(view.item)).fontSize(12).fontColor($r('app.color.muted'))
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        if (!this.selected.length) { this.transferActions(() => [view.item]) }
      }.width('100%')
      if (view.item.phase !== Phase.Done) {
        Column({ space: 6 }) {
          if (active(view.item.phase) || view.item.phase === Phase.Paused) {
            Progress({ value: view.item.total ? Math.min(100, view.item.received * 100 / view.item.total) : 0, total: 100 })
              .color($r('app.color.link')).backgroundColor($r('app.color.track')).width('100%')
          }
          Row({ space: 8 }) {
            Text(displaySize(view.item.received) + (view.item.total > 0 ? ' / ' + displaySize(view.item.total) : ''))
              .fontSize(12).fontColor($r('app.color.muted')).layoutWeight(1).maxLines(2)
            if (view.item.phase === Phase.Running && view.item.rate > 0) {
              Text(displaySize(view.item.rate) + '/s').fontColor($r('app.color.link')).fontSize(13).maxLines(1)
            }
          }.width('100%')
          if (view.item.phase === Phase.Failed || view.item.phase === Phase.Invalid || view.item.phase === Phase.Lost) {
            Text(view.item.phase === Phase.Lost && view.item.detail ? view.item.detail :
              view.item.phase + (view.item.detail ? '  ' + view.item.detail : '')).fontSize(12)
              .fontColor($r('app.color.danger')).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.alignItems(HorizontalAlign.Start).width('100%').padding({ right: 6 })
      }
    }.padding({ top: 12, bottom: 12, left: 16, right: 10 }).width('100%').borderRadius(20)
      .backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
      .onClick(() => {
        if (this.selected.length) this.toggle(view.item.tid)
        else if (view.item.phase === Phase.Done) this.open(view.item, kind(view.item.name) === 'file')
        else if (this.playable(view.item)) this.onPlayDuringDownload(view.item)
      })
      .attributeModifier(pressLight)
  }

  @Builder
  private groupHeader(view: GroupView) {
    Row({ space: 10 }) {
      if (this.selected.length) {
        Checkbox({ name: view.group.id })
          .select(view.group.items.every((item: Download) => this.selected.includes(item.tid)))
          .width(20).height(20).onChange((checked: boolean) => {
            if (checked !== view.group.items.every((item: Download) => this.selected.includes(item.tid))) {
              this.selectGroup(view.group)
            }
          })
      } else {
        FileGlyph({ name: view.group.title, folder: true, extent: 36 })
      }
      Column({ space: 7 }) {
        Row({ space: 6 }) {
          Text(view.group.title).fontColor($r('app.color.ink')).fontSize(16).fontWeight(FontWeight.Medium)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          if (view.group.items.length < view.group.count - view.group.notAdded) {
            Text(view.group.items.length + ' 项').fontSize(12).fontColor($r('app.color.muted')).maxLines(1)
          }
          SymbolGlyph(this.expanded.includes(view.group.id) ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
            .fontColor([$r('app.color.muted')]).fontSize(14)
        }
        if (this.exporting === view.group.id || view.group.done < view.group.count) {
          Progress({ value: this.exporting === view.group.id ? this.exportCount : view.group.done,
            total: view.group.count }).width('100%').color($r('app.color.link')).backgroundColor($r('app.color.track'))
        }
        if (this.exporting === view.group.id) {
          Text('正在导出 ' + this.exportCount + ' / ' + view.group.count).fontSize(12).fontColor($r('app.color.link'))
        } else {
          Text('完成 ' + view.group.done + ' / ' + view.group.count + '   ' + displaySize(view.group.received) +
            (view.group.removed ? '   已移除 ' + view.group.removed : '') +
            (view.group.notAdded ? '   未加入 ' + view.group.notAdded : '') +
            (view.group.failed > view.group.notAdded ? '   失败 ' + (view.group.failed - view.group.notAdded) : '') +
            (view.group.stopped ? '   未全部加入' : '')).fontSize(12).fontColor($r('app.color.muted'))
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (this.exporting === view.group.id) {
        IconAction({ glyph: $r('sys.symbol.xmark'), label: '取消导出', action: () => {
          this.exporting = ''
          this.toast('已停止，已导出的文件会保留')
        } })
      } else if (!this.selected.length) {
        this.transferActions(() => view.group.items)
      }
    }.padding({ top: 16, bottom: 16, left: 16, right: 10 }).width('100%').borderRadius(20)
      .attributeModifier(pressLight).onClick(() => this.expand(view.group.id))
      .accessibilityDescription((this.expanded.includes(view.group.id) ? '收起' : '展开') +
        (this.exportable(view.group) ? '，长按导出或多选' : '，长按多选'))
  }

  @Builder
  private section(view: GroupView) {
    if (view.group.title) {
      Column() {
        if (!this.selected.length && this.exportable(view.group)) {
          Column() { this.groupHeader({ group: view.group }) }.width('100%').borderRadius(20)
            .backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
            .bindContextMenu(this.groupMenu(view.group), ResponseType.LongPress, {
              preview: MenuPreviewMode.IMAGE, hapticFeedbackMode: HapticFeedbackMode.AUTO
            })
        } else {
          Column() { this.groupHeader({ group: view.group }) }.width('100%')
            .gesture(LongPressGesture().onAction(() => { touchFeedback(); this.selectGroup(view.group) }))
        }
        if (this.expanded.includes(view.group.id)) {
          Divider().color($r('app.color.files_divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })
          ForEach(view.group.items, (childTask: Download, index: number) => {
            this.task({ item: view.group.items[index] })
          }, (item: Download, index: number) => item.tid + ':' + index)
        }
      }.borderRadius(20).alignItems(HorizontalAlign.Start).width('100%').backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
    } else {
      this.task({ item: view.group.items[0] })
    }
  }

  build() {
    Column({ space: 14 }) {
      Row() {
        if (this.nested) {
          IconAction({ action: () => {
            if (this.panelBack && this.activeTab && this.foreground) this.onBack(this.panelBack)
          } })
            .margin({ right: 8 })
        }
        Text(this.uploads ? '上传' : '传输').fontSize(this.nested ? 20 : 30)
          .fontWeight(this.nested ? FontWeight.Medium : FontWeight.Bold).fontColor($r('app.color.ink'))
          .maxLines(1).maxFontScale(this.nested ? 1.3 : 2)
        Blank()
        if (this.selected.length) {
          TransferChoice({ title: this.selected.length === this.visibleCount ? '取消全选' : '全选', tap: () => this.selectVisible() })
        } else {
          Button({ type: ButtonType.Capsule }) {
            Row({ space: 4 }) {
              SymbolGlyph(this.uploads ? $r('sys.symbol.arrow_down_circle') : $r('sys.symbol.arrow_up_circle'))
                .fontSize(18).fontColor([$r('app.color.ink')])
              Text(this.uploads ? '下载任务' : '上传任务').fontColor($r('app.color.ink')).fontSize(14)
                .maxLines(1).maxFontScale(1.3)
            }
          }.attributeModifier(pressLight).height(40).backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
            .padding({ left: 14, right: 14 }).margin({ right: this.uploads ? 0 : 8 })
            .onClick(() => {
              this.getUIContext().animateTo({ duration: 190, curve: Curve.EaseOut }, () => {
                this.toggleUploads()
              })
            })
        }
        if (!this.selected.length) {
          IconAction({ glyph: this.settings ? $r('sys.symbol.xmark') : $r('sys.symbol.gearshape'),
            label: this.settings ? '收起' : '传输设置', action: () => { this.toggleSettings() } })
        }
      }.width('100%').height(48)
        .bindSheet($$this.settings, this.preferences(), { height: SheetSize.LARGE,
          title: { title: '传输设置' }, showClose: true, onDisappear: () => {
            this.folderRevision++
            this.choosingFolder = false
            const row = this.viewCopy
            this.viewCopy = undefined
            if (row && !this.nested && this.activeTab && !this.settings) this.onTemporary(row.platform, row.id)
          } })
      if (this.selected.length > 0) {
        Row({ space: 6 }) {
          TransferChoice({ title: '取消 ' + this.selected.length, tap: () => { this.selected = [] } })
          Blank()
          this.transferActions(() => this.group())
        }.width('100%')
      } else if (this.uploads) {
        Sections({ labels: ['全部', '进行中', '已完成', '待处理'], selected: this.uploadFilter,
          choose: (i: number) => { this.uploadFilter = i } })
      } else {
        Sections({ labels: ['全部', '未完成', '已完成'], selected: this.tab, choose: (i: number) => this.chooseTab(i) })
      }
      if (this.uploads) {
        UploadList({ tint: this.tint, frosted: this.frosted, active: this.activeTab && !this.leaving, filter: this.uploadFilter,
          inset: this.bottomInset, allowOpen: !this.nested, onOpen: this.onOpen, onCopy: this.onCopy }).layoutWeight(1)
      } else {
        this.downloads()
      }
    }.width('100%').height('100%').backgroundColor(Color.Transparent).enabled(!this.operating && !this.leaving)
      .padding({ left: 16, right: 16, top: 16 })
      .bindSheet($$this.inspecting, this.diagnostics(), { height: SheetSize.FIT_CONTENT,
        title: { title: '下载详情' }, showClose: true })
  }

  @Builder
  private downloads() {
    if (!this.selected.length && (this.rows.length || this.statusFilter !== DownloadFilter.All)) {
      Row({ space: 8 }) {
        Select(downloadFilters(this.tab).map((status: DownloadFilter): SelectOption => { return { value: status } }))
          .selected(downloadFilters(this.tab).indexOf(this.statusFilter)).value(this.statusFilter)
          .font({ size: 14, weight: FontWeight.Medium }).fontColor(this.statusFilter === DownloadFilter.All ?
            $r('app.color.ink') : $r('app.color.link')).selectedOptionFontColor($r('app.color.link'))
          .backgroundColor(this.tint || $r('app.color.surface')).height(36)
          .accessibilityText('筛选下载任务，' + this.statusFilter)
          .onSelect((i: number) => this.chooseStatus(i))
        Text(this.visibleCount + ' 项').fontSize(13).fontColor($r('app.color.muted')).maxLines(1)
        Blank()
        if (this.throughput > 0) {
          Text(displaySize(this.throughput) + '/s').fontColor($r('app.color.link')).fontSize(14)
            .maxLines(1).maxFontScale(1.2)
        }
      }.width('100%').padding({ right: 8 })
    }
    if (this.warning.length > 0) {
      Text(this.warning).fontSize(13).fontColor($r('app.color.danger'))
    }
    List({ space: 12 }) {
      if (this.buckets.length === 0) {
        ListItem() {
          EmptyList({ glyph: $r('sys.symbol.arrow_down_circle'),
            label: this.statusFilter !== DownloadFilter.All ? '没有符合条件的任务' :
              this.tab === 2 ? '还没有已完成的下载' : this.tab === 1 ? '没有未完成的下载' : '暂无下载任务' })
        }
      }
      ForEach(this.buckets, (bucket: TransferSection, i: number) => {
        ListItem() { this.section({ group: this.buckets[i] }) }
      }, (group: TransferSection, i: number) => group.id + ':' + i)
    }.width('100%').layoutWeight(1).scrollBar(BarState.Off).contentEndOffset(this.bottomInset)
  }
}
