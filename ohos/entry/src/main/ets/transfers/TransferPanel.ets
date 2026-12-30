import { cardEffect } from '../core/BackdropLayer'
import { SymbolGlyphModifier } from '@kit.ArkUI'
import { pressLight } from '../core/TouchLight'
import { touchFeedback } from '../core/Feedback'
import { kind } from '../core/Links'
import { FileGlyph } from '../cloud/FileIcons'
import { IconAction, EmptyList, Sections } from '../core/Controls'
import { common } from '@kit.AbilityKit'
import { extension, mimeOf } from '../media/MediaFormat'
import { openOutside } from '../media/Preview'
import { FolderExport } from './FolderExport'
import { sections, TransferSection } from './Folder'
import { Queue } from './Queue'
import { UploadList } from './UploadList'
import { Provider, providers } from '../core/Providers'
import { limitsFor, active, canPause, canResume, displaySize, Download, isMedia, Phase } from './TransferModel'

interface TaskView { item: Download }
interface GroupView { group: TransferSection }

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
  @Prop bottomInset: number = 8
  @Prop @Watch('refresh') revision: number = 0
  onPlay: (url: string, title: string) => void = () => {}
  onPlayDuringDownload: (item: Download) => void = () => {}
  onPreview: (path: string, title: string) => void = () => {}
  @State private rows: Download[] = []
  @State private buckets: TransferSection[] = []
  @State private expanded: string[] = []
  @State private selected: string[] = []
  @State private settings: boolean = false
  @State @Watch('groupDownloads') private tab: number = 0
  @State private uploads: boolean = false
  @State private concurrent: number = 3
  @State private limit: number = 0
  private readonly rates: number[] = [0, 256, 1024, 4096]
  @State private lanes: number = 0
  @State private profile: number = 0
  private readonly profiles: Provider[] = providers.filter((p: Provider) => limitsFor(p.id).length > 0)
  @State private parallel: boolean = false
  @State private wifi: boolean = false
  @State private throughput: number = 0
  @State private warning: string = ''
  @State private exporting: string = ''
  @State private exportCount: number = 0
  private timer: number = -1
  private exportRevision: number = 0

  aboutToAppear(): void { this.syncTimer() }

  private syncTimer(): void {
    if (this.timer >= 0) clearInterval(this.timer)
    this.timer = -1
    if (!this.activeTab) return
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
      this.warning = '未能同步系统下载任务'
    }
  }

  private refresh(): void {
    const config = Queue.options()
    this.concurrent = config.concurrency
    this.limit = config.limit
    this.wifi = config.wifi
    this.parallel = config.parallel
    this.lanes = Queue.connectionSetting(this.profileId())
    this.warning = Queue.warning
    this.rows = Queue.all()
    this.groupDownloads()
    let total = 0
    for (const item of this.rows) {
      if (item.phase === Phase.Running) total += item.rate
    }
    this.throughput = total
  }

  private groupDownloads(): void {
    const rows = this.matching()
    this.buckets = sections(rows, this.rows)
    if (this.selected.length) {
      const visible = new Set(rows.map((item: Download) => item.tid))
      this.selected = this.selected.filter((id: string) => visible.has(id))
    }
  }

  private matching(): Download[] {
    return this.rows.filter((item: Download) => this.tab === 0 ||
      (this.tab === 1 ? item.phase !== Phase.Done : item.phase === Phase.Done))
  }

  private toggle(id: string): void {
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
    try {
      if (await Queue.exportFile(item)) this.toast('文件已导出')
    } catch (_) {
      this.refresh()
      this.toast(item.phase === Phase.Invalid ? '文件缺失或大小不正确，请重新下载' : '导出未完成，请检查目标文件夹和剩余空间')
    }
  }

  private async operate(items: Download[], action: string): Promise<void> {
    if (items.length === 0) return
    touchFeedback()
    let errors = 0
    let needsLogin = false
    for (const item of items) {
      try {
        if (action === 'remove') await Queue.remove(item)
        else if (action === 'pause' && canPause(item.phase)) await Queue.pause(item)
        else if (action === 'resume' && canResume(item.phase)) await Queue.resume(item)
      } catch (err) {
        errors++
        if ((err as Error).message === '请先登录下载时使用的账号') needsLogin = true
      }
    }
    if (needsLogin) this.toast('请先登录下载时使用的账号')
    else if (errors > 0) this.toast(errors.toString() + ' 项操作未完成，请稍后重试')
    this.selected = []
    this.refresh()
  }

  private askRemove(items: Download[]): void {
    this.getUIContext().showAlertDialog({
      title: '删除下载任务？',
      message: '将停止所选的 ' + items.length + ' 个任务并删除应用内文件。已导出的副本会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', fontColor: $r('app.color.danger'), action: () => this.operate(items, 'remove') }
    })
  }

  private group(): Download[] {
    return this.rows.filter((row: Download) => this.selected.includes(row.tid))
  }

  private update(max: number, wifi: boolean, limit: number): void {
    Queue.configure(max, wifi, limit, this.parallel, Queue.options().driveConnections)
    this.refresh()
  }

  private exportable(group: TransferSection): boolean {
    if (this.exporting || group.failed || group.stopped || !group.count || group.done !== group.count ||
      group.items.length !== group.count) return false
    const first = group.items[0]
    return group.items.every((row: Download) =>
      !!row.safePath?.length && row.platform === first.platform && row.owner === first.owner)
  }

  private selectGroup(group: TransferSection): void {
    const ids = new Set(this.selected)
    const all = group.items.every((item: Download) => ids.has(item.tid))
    for (const item of group.items) {
      if (all) ids.delete(item.tid)
      else ids.add(item.tid)
    }
    this.selected = Array.from(ids)
  }

  private expand(id: string): void {
    this.expanded = this.expanded.includes(id) ?
      this.expanded.filter((key: string) => key !== id) : this.expanded.concat([id])
  }

  private menuIcon(icon: Resource): SymbolGlyphModifier {
    return new SymbolGlyphModifier(icon).fontSize(20).fontColor([$r('app.color.ink')])
  }

  @Builder
  private groupMenu(group: TransferSection) {
    Menu() {
      MenuItem({ content: group.removed ? '仅导出剩余文件' : '按目录导出', symbolEndIcon: this.menuIcon($r('sys.symbol.folder')) })
        .onClick(() => { this.saveGroup(group) })
      MenuItem({ content: '多选', symbolEndIcon: this.menuIcon($r('sys.symbol.checkmark_circle')) })
        .onClick(() => this.selectGroup(group))
    }
  }

  private async saveGroup(group: TransferSection): Promise<void> {
    if (!this.exportable(group)) return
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
      MenuItem({ content: '多选', symbolEndIcon: this.menuIcon($r('sys.symbol.checkmark_circle')) })
        .onClick(() => this.toggle(item.tid))
    }
  }

  private profileId(): string {
    return this.profiles[this.profile - 1]?.id ?? ''
  }

  private profileLabels(): string[] {
    return ['全局默认'].concat(this.profiles.map((item: Provider) => item.label))
  }

  private rateName(value: number): string {
    return !value ? '不限速' : value % 1024 === 0 ? (value / 1024) + ' MB/s' : value + ' KB/s'
  }

  private laneName(lanes: number): string {
    if (lanes === -1) return '跟随全局'
    return lanes === 0 ? '自动' : lanes === 1 ? '单路' : lanes + ' 路'
  }

  @Builder
  preferences() {
    Column({ space: 10 }) {
      Row() {
        Text('同时下载').fontColor($r('app.color.ink')).layoutWeight(1)
        IconAction({ glyph: $r('sys.symbol.minus'), label: '减少', action: () => this.update(this.concurrent - 1, this.wifi, this.limit) })
        Text(this.concurrent.toString()).width(40).textAlign(TextAlign.Center).fontColor($r('app.color.ink'))
        IconAction({ glyph: $r('sys.symbol.plus'), label: '增加', action: () => this.update(this.concurrent + 1, this.wifi, this.limit) })
      }.width('100%')
      Row() {
        Text('仅 Wi-Fi 下载').fontColor($r('app.color.ink')).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.wifi })
          .selectedColor('#0A59F7')
          .onChange((value: boolean) => this.update(this.concurrent, value, this.limit))
      }.width('100%')
      Text('单文件并发上限').fontColor($r('app.color.ink'))
      Row({ space: 8 }) {
        Select(this.profileLabels().map((label: string): SelectOption => { return { value: label } }))
          .selected(this.profile).value(this.profileLabels()[this.profile]).font({ size: 14 })
          .layoutWeight(1).accessibilityText('选择网盘')
          .onSelect((idx: number) => {
            if (idx < 0 || idx > this.profiles.length) return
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
      Row() {
        Text('公开直链分片').fontColor($r('app.color.ink')).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.parallel })
          .selectedColor('#0A59F7')
          .onChange((value: boolean) => {
            this.parallel = value
            this.update(this.concurrent, this.wifi, this.limit)
          })
      }.width('100%')
      Row() {
        Text('每项限速').fontColor($r('app.color.ink')).layoutWeight(1)
        Select(this.rates.map((rate: number): SelectOption => { return { value: this.rateName(rate) } }))
          .selected(this.rates.indexOf(this.limit)).value(this.rateName(this.limit)).font({ size: 14 })
          .accessibilityText('每项限速').onSelect((idx: number) => {
            if (idx >= 0 && idx < this.rates.length) this.update(this.concurrent, this.wifi, this.rates[idx])
          })
      }.width('100%')
      Text('网络、并发上限和限速设置对新任务生效。').fontSize(12).fontColor($r('app.color.muted'))
    }
    .padding(16)
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.surface'))
    .borderRadius(18)
  }

  @Builder
  private transferActions(getItems: () => Download[]) {
    if (getItems().some((f: Download) => canPause(f.phase))) {
      IconAction({ glyph: $r('sys.symbol.pause'), label: '暂停', action: () => { this.operate(getItems(), 'pause') } })
    } else if (getItems().some((f: Download) => canResume(f.phase))) {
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
        .gesture(LongPressGesture().onAction(() => { touchFeedback(); this.toggle(view.item.tid) }))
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
                SymbolGlyph($r('sys.symbol.checkmark')).fontColor([$r('app.color.done')]).fontSize(14)
              }
              if (view.item.owner) {
                Text(Queue.ownerTitle(view.item)).fontSize(12).fontColor($r('app.color.muted')).layoutWeight(1)
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }.width('100%')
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
            Text(view.item.phase + (view.item.detail ? '  ' + view.item.detail : '')).fontSize(12)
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
        Text(this.uploads ? '上传' : '传输').fontSize(30).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
        Blank()
        if (this.selected.length) {
          TransferChoice({ title: '全选', tap: () => { this.selected = this.matching().map((row: Download) => row.tid) } })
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
                this.tab = 0
                this.uploads = !this.uploads
              })
            })
        }
        if (!this.uploads && !this.selected.length) {
          IconAction({ glyph: this.settings ? $r('sys.symbol.xmark') : $r('sys.symbol.gearshape'),
            label: this.settings ? '收起' : '下载设置', action: () => { this.settings = !this.settings } })
        }
      }.width('100%').height(48)
      if (this.selected.length > 0) {
        Row({ space: 6 }) {
          TransferChoice({ title: '取消 ' + this.selected.length, tap: () => { this.selected = [] } })
          Blank()
          this.transferActions(() => this.group())
        }.width('100%')
      } else {
        Sections({ labels: ['全部', '未完成', '已完成'], selected: this.tab, choose: (i: number) => { this.tab = i } })
      }
      if (this.uploads) {
        UploadList({ tint: this.tint, frosted: this.frosted, active: this.activeTab, filter: this.tab, inset: this.bottomInset }).layoutWeight(1)
      } else {
        this.downloads()
      }
    }.width('100%').height('100%').backgroundColor(Color.Transparent)
      .padding({ left: 16, right: 16, top: 16 })
      .bindSheet($$this.settings, this.preferences(), { height: SheetSize.FIT_CONTENT,
        title: { title: '下载设置' }, showClose: true })
  }

  @Builder
  private downloads() {
    if (this.throughput > 0 && this.rows.filter((r: Download) => r.phase === Phase.Running).length > 1) {
      Text(displaySize(this.throughput) + '/s').fontColor($r('app.color.link')).fontSize(14)
        .width('100%').textAlign(TextAlign.End).margin({ right: 10 })
    }
    if (this.warning.length > 0) {
      Text(this.warning).fontSize(13).fontColor($r('app.color.danger'))
    }
    List({ space: 12 }) {
      if (this.buckets.length === 0) {
        ListItem() {
          EmptyList({ glyph: $r('sys.symbol.arrow_down_circle'),
            label: this.tab === 2 ? '还没有已完成的下载' : '暂无下载任务' })
        }
      }
      ForEach(this.buckets, (bucket: TransferSection, i: number) => {
        ListItem() { this.section({ group: this.buckets[i] }) }
      }, (group: TransferSection, i: number) => group.id + ':' + i)
    }.width('100%').layoutWeight(1).scrollBar(BarState.Off).contentEndOffset(this.bottomInset)
  }
}
