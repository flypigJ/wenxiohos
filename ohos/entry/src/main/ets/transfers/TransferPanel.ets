import { IconAction, EmptyList, Sections } from '../core/Controls'
import { LengthMetrics } from '@kit.ArkUI'
import { common } from '@kit.AbilityKit'
import { extension, mimeOf } from '../media/MediaFormat'
import { openOutside } from '../media/Preview'
import { sections, TransferSection } from './Folder'
import { Queue } from './Queue'
import { active, canPause, canResume, displaySize, Download, isMedia, Phase } from './TransferModel'

@Component
export struct TransferPanel {
  @Prop @Watch('syncTimer') activeTab: boolean = false
  @Prop bottomInset: number = 8
  @Prop @Watch('refresh') revision: number = 0
  onPlay: (url: string, title: string) => void = () => {}
  onPreview: (path: string, title: string) => void = () => {}
  @State private rows: Download[] = []
  @State private expanded: string[] = []
  @State private selected: string[] = []
  @State private settings: boolean = false
  @State private tab: number = 0
  @State private concurrent: number = 3
  @State private limit: number = 0
  @State private lanes: number = 32
  @State private parallel: boolean = false
  @State private wifi: boolean = false
  @State private throughput: number = 0
  @State private warning: string = ''
  private timer: number = -1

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
    this.lanes = config.driveConnections
    this.warning = Queue.warning
    this.rows = Queue.all()
    let total = 0
    for (const item of this.rows) {
      if (item.phase === Phase.Running) total += item.rate
    }
    this.throughput = total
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
    let errors = 0
    for (const item of items) {
      try {
        if (action === 'remove') await Queue.remove(item)
        else if (action === 'pause' && canPause(item.phase)) await Queue.pause(item)
        else if (action === 'resume' && canResume(item.phase)) await Queue.resume(item)
      } catch (_) {
        errors++
      }
    }
    if (errors > 0) this.toast(errors.toString() + ' 项操作未完成，请稍后重试')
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
    Queue.configure(max, wifi, limit, this.parallel, this.lanes)
    this.refresh()
  }

  @Builder
  chip(title: string, checked: boolean, onTap: () => void) {
    Button(title)
      .height(34)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .padding({ left: 10, right: 10 })
      .backgroundColor(checked ? '#0A59F7' : $r('app.color.soft'))
      .fontColor(checked ? Color.White : $r('app.color.link'))
      .onClick(onTap)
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
      Text('网盘单文件并发上限').fontColor($r('app.color.ink'))
      Row() {
        Text('夸克、UC').layoutWeight(1).fontColor($r('app.color.muted')).fontSize(14)
        Select([{ value: '单路' }, { value: '4 路' }, { value: '8 路' }, { value: '16 路' }, { value: '32 路' }, { value: '64 路' }])
          .selected([1, 4, 8, 16, 32, 64].indexOf(this.lanes)).value(this.lanes === 1 ? '单路' : this.lanes + ' 路')
          .onSelect((idx: number) => { this.lanes = [1, 4, 8, 16, 32, 64][idx]; this.update(this.concurrent, this.wifi, this.limit) })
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
      if (this.parallel) {
        Text('公开直链使用四路分片。限速或仅 Wi-Fi 时由系统接管公开直链。')
          .fontSize(12).fontColor($r('app.color.muted'))
      }
      Text('每项限速').fontColor($r('app.color.ink'))
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
        ForEach([0, 256, 1024, 4096], (kb: number) => {
          this.chip(kb === 0 ? '不限速' : displaySize(kb * 1024) + '/s', this.limit === kb,
            () => this.update(this.concurrent, this.wifi, kb))
        })
      }.width('100%')
      Text('网络和限速设置适用于新任务。调整并发数不会中断正在下载的文件。下载 HLS 点播请保持应用在前台，退出进程后需重新添加链接。')
        .fontSize(12).fontColor($r('app.color.muted'))
    }
    .padding(16)
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.surface'))
    .borderRadius(18)
  }

  @Builder
  private taskMenu(item: Download) {
    Menu() {
      if (item.phase === Phase.Done) {
        MenuItem({ content: '外部打开' }).onClick(() => this.open(item, true))
        MenuItem({ content: '导出到文件' }).onClick(() => this.save(item))
      }
      MenuItem({ content: '多选' }).onClick(() => this.toggle(item.tid))
      MenuItem({ content: '删除' }).contentFontColor($r('app.color.danger')).onClick(() => this.askRemove([item]))
    }
  }

  @Builder
  task(item: Download) {
    Row({ space: 10 }) {
      if (this.selected.length) {
        Checkbox({ name: item.tid }).select(this.selected.includes(item.tid)).selectedColor('#0A59F7')
          .width(20).height(20).onChange((checked: boolean) => {
            if (checked !== this.selected.includes(item.tid)) this.toggle(item.tid)
          })
      }
      Column({ space: 7 }) {
        Text(item.relativePath || item.name).fontWeight(FontWeight.Medium).fontSize(16)
          .fontColor($r('app.color.ink')).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (active(item.phase) || item.phase === Phase.Paused) {
          Progress({ value: item.total ? Math.min(100, item.received * 100 / item.total) : 0, total: 100 })
            .color($r('app.color.link')).backgroundColor($r('app.color.track')).width('100%')
        }
        Row({ space: 4 }) {
          Text(displaySize(item.received) + (item.total > 0 && item.phase !== Phase.Done ?
            ' / ' + displaySize(item.total) : '')).fontSize(12).fontColor($r('app.color.muted'))
          Blank()
          if (item.phase === Phase.Running && item.rate > 0) {
            Text(displaySize(item.rate) + '/s').fontColor($r('app.color.link')).fontSize(13)
          } else if (item.phase === Phase.Done) {
            SymbolGlyph($r('sys.symbol.checkmark')).fontColor([$r('app.color.done')]).fontSize(15)
          }
        }.width('100%')
        if (item.phase !== Phase.Done && (item.phase !== Phase.Running || item.detail)) {
          Text(item.phase === Phase.Running ? item.detail : item.phase + (item.detail ? '  ' + item.detail : ''))
            .fontSize(12).fontColor(item.phase === Phase.Failed || item.phase === Phase.Invalid || item.phase === Phase.Lost ?
              $r('app.color.danger') : $r('app.color.muted'))
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        .onClick(() => {
          if (this.selected.length) this.toggle(item.tid)
          else if (item.phase === Phase.Done) this.open(item, false)
        })
      if (!this.selected.length) {
        if (canPause(item.phase)) {
          IconAction({ glyph: $r('sys.symbol.pause'), label: '暂停', action: () => { this.operate([item], 'pause') } })
        } else if (canResume(item.phase)) {
          IconAction({ glyph: item.phase === Phase.Failed ? $r('sys.symbol.arrow_clockwise') : $r('sys.symbol.play_fill'),
            label: item.phase === Phase.Failed ? '重试' : '继续', action: () => { this.operate([item], 'resume') } })
        } else if (item.phase === Phase.Done) {
          IconAction({ glyph: $r('sys.symbol.square_and_arrow_down'), label: '导出', action: () => { this.save(item) } })
        }
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(21).fontColor([$r('app.color.muted')])
        }.width(40).height(40).backgroundColor(Color.Transparent).accessibilityText('更多').bindMenu(this.taskMenu(item))
      }
    }.padding({ top: 16, bottom: 16, left: 16, right: 10 }).width('100%').borderRadius(20)
      .backgroundColor($r('app.color.surface'))
      .gesture(LongPressGesture().onAction(() => this.toggle(item.tid)))
  }

  @Builder
  private section(group: TransferSection) {
    if (group.title) {
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.folder_fill')).fontColor(['#E9A12B']).fontSize(24)
          Text(group.title).fontColor($r('app.color.ink')).fontSize(16).fontWeight(FontWeight.Medium)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          this.chip(this.expanded.includes(group.id) ? '收起' : '展开', false, () => {
            this.expanded = this.expanded.includes(group.id) ?
              this.expanded.filter((id: string) => id !== group.id) : this.expanded.concat([group.id])
          })
        }.width('100%')
        Progress({ value: group.done, total: group.items.length }).width('100%').color('#0A59F7')
        Text('完成 ' + group.done + ' / ' + group.items.length + '  ·  已下载 ' + displaySize(group.received) +
          (group.failed ? '  ·  异常 ' + group.failed : '')).fontSize(13).fontColor($r('app.color.muted'))
        Row({ space: 8 }) {
          this.chip('暂停', false, () => this.operate(group.items, 'pause'))
          this.chip('继续', false, () => this.operate(group.items, 'resume'))
          this.chip('删除', false, () => this.askRemove(group.items))
        }
        if (this.expanded.includes(group.id)) {
          ForEach(group.items, (item: Download) => { this.task(item) },
            (item: Download) => item.tid + ':' + item.phase + ':' + item.received + ':' + item.rate)
        }
      }.padding(14).borderRadius(18).alignItems(HorizontalAlign.Start).width('100%').backgroundColor($r('app.color.surface'))
    } else {
      this.task(group.items[0])
    }
  }

  build() {
    Column({ space: 14 }) {
      Row() {
        Text('传输').fontSize(30).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
        Blank()
        if (this.throughput > 0 && this.rows.filter((r: Download) => r.phase === Phase.Running).length > 1) {
          Text(displaySize(this.throughput) + '/s').fontColor($r('app.color.link')).fontSize(14).margin({ right: 10 })
        }
        if (this.selected.length) {
          this.chip('全选', false, () => this.selected = this.matching().map((row: Download) => row.tid))
        }
        IconAction({ glyph: this.settings ? $r('sys.symbol.xmark') : $r('sys.symbol.gearshape'),
          label: this.settings ? '收起' : '下载设置', action: () => { this.settings = !this.settings } })
      }.width('100%').height(48)
      if (this.selected.length > 0) {
        Row({ space: 6 }) {
          this.chip('取消 ' + this.selected.length, false, () => this.selected = [])
          IconAction({ glyph: $r('sys.symbol.pause'), label: '暂停', action: () => { this.operate(this.group(), 'pause') } })
          IconAction({ glyph: $r('sys.symbol.play_fill'), label: '继续', action: () => { this.operate(this.group(), 'resume') } })
          IconAction({ glyph: $r('sys.symbol.trash'), label: '删除', action: () => this.askRemove(this.group()) })
        }.width('100%')
      } else {
        Sections({ labels: ['全部', '未完成', '已完成'], selected: this.tab, choose: (i: number) => { this.tab = i } })
      }
      if (this.warning.length > 0) {
        Text(this.warning).fontSize(13).fontColor($r('app.color.danger'))
      }
      List({ space: 12 }) {
        if (this.matching().length === 0) {
          ListItem() {
            EmptyList({ glyph: $r('sys.symbol.arrow_down_circle'),
              label: this.tab === 2 ? '还没有已完成的下载' : '暂无下载任务' })
          }
        }
        ForEach(sections(this.matching()), (group: TransferSection) => {
          ListItem() { this.section(group) }
        }, (group: TransferSection) => group.id + ':' + JSON.stringify(group.items))
      }.width('100%').layoutWeight(1).scrollBar(BarState.Off).contentEndOffset(this.bottomInset)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.start_window_background'))
    .padding({ left: 16, right: 16, top: 16 })
    .bindSheet($$this.settings, this.preferences(), { height: SheetSize.FIT_CONTENT,
      title: { title: '下载设置' }, showClose: true })
  }
}
