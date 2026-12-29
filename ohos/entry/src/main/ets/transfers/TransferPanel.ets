import { LengthMetrics } from '@kit.ArkUI'
import { common } from '@kit.AbilityKit'
import { extension, mimeOf } from '../media/MediaFormat'
import { openOutside } from '../media/Preview'
import { Queue } from './Queue'
import { active, canPause, canResume, displaySize, Download, isMedia, Phase } from './TransferModel'

@Component
export struct TransferPanel {
  @Prop @Watch('refresh') revision: number = 0
  onPlay: (url: string, title: string) => void = () => {}
  onPreview: (path: string, title: string) => void = () => {}
  @State private rows: Download[] = []
  @State private selected: string[] = []
  @State private settings: boolean = false
  @State private tab: number = 0
  @State private concurrent: number = 3
  @State private limit: number = 0
  @State private parallel: boolean = false
  @State private wifi: boolean = false
  @State private throughput: number = 0
  @State private warning: string = ''
  private timer: number = -1

  aboutToAppear(): void {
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
      secondaryButton: { value: '删除', fontColor: '#BF3640', action: () => this.operate(items, 'remove') }
    })
  }

  private group(): Download[] {
    return this.rows.filter((row: Download) => this.selected.includes(row.tid))
  }

  private update(max: number, wifi: boolean, limit: number): void {
    Queue.configure(max, wifi, limit, this.parallel)
    this.refresh()
  }

  @Builder
  chip(title: string, checked: boolean, onTap: () => void) {
    Button(title)
      .height(34)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .padding({ left: 10, right: 10 })
      .backgroundColor(checked ? '#235EDF' : '#E8EFFD')
      .fontColor(checked ? Color.White : '#235EDF')
      .onClick(onTap)
  }

  @Builder
  preferences() {
    Column({ space: 10 }) {
      Row() {
        Text('同时下载').fontColor('#17243A').layoutWeight(1)
        this.chip('−', false, () => this.update(this.concurrent - 1, this.wifi, this.limit))
        Text(this.concurrent.toString()).width(40).textAlign(TextAlign.Center).fontColor('#17243A')
        this.chip('＋', false, () => this.update(this.concurrent + 1, this.wifi, this.limit))
      }.width('100%')
      Row() {
        Text('仅 Wi-Fi 下载').fontColor('#17243A').layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.wifi })
          .selectedColor('#235EDF')
          .onChange((value: boolean) => this.update(this.concurrent, value, this.limit))
      }.width('100%')
      Row() {
        Text('四路分片下载').fontColor('#17243A').layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.parallel })
          .selectedColor('#235EDF')
          .onChange((value: boolean) => {
            this.parallel = value
            this.update(this.concurrent, this.wifi, this.limit)
          })
      }.width('100%')
      if (this.parallel) {
        Text('前台加速支持分片的公开直链，限速、仅 Wi-Fi、需要登录或重启后改用系统下载。')
          .fontSize(12).fontColor('#62728A')
      }
      Text('每项限速').fontColor('#17243A')
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
        ForEach([0, 256, 1024, 4096], (kb: number) => {
          this.chip(kb === 0 ? '不限速' : displaySize(kb * 1024) + '/s', this.limit === kb,
            () => this.update(this.concurrent, this.wifi, kb))
        })
      }.width('100%')
      Text('网络和限速设置适用于新任务。调整并发数不会中断正在下载的文件。下载 HLS 点播请保持应用在前台，退出进程后需重新添加链接。')
        .fontSize(12).fontColor('#62728A')
    }
    .padding(16)
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor(Color.White)
    .borderRadius(18)
  }

  @Builder
  task(item: Download) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Checkbox({ name: item.tid })
          .select(this.selected.includes(item.tid))
          .onChange((checked: boolean) => {
            if (checked !== this.selected.includes(item.tid)) this.toggle(item.tid)
          })
          .selectedColor('#235EDF')
          .width(19).height(19)
        Text(item.name)
          .fontWeight(FontWeight.Medium)
          .fontColor('#17243A')
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
        if (item.phase === Phase.Done) {
          Text('完成').fontSize(12).fontColor('#168158')
        }
      }.width('100%')
      if (active(item.phase) || item.phase === Phase.Paused) {
        if (item.total > 0) {
          Progress({ value: Math.min(100, 100 * item.received / item.total), total: 100, type: ProgressType.Linear })
            .color('#235EDF').backgroundColor('#DCE3F3').width('100%')
        } else {
          Progress({ value: 0, total: 1, type: ProgressType.Linear }).backgroundColor('#DCE3F3').width('100%')
        }
      }
      Row({ space: 8 }) {
        Text(displaySize(item.received) +
          (item.total > 0 && item.phase !== Phase.Done ? ' / ' + displaySize(item.total) : ''))
          .fontSize(12).fontColor('#62728A')
        if (item.phase !== Phase.Done) {
          Text(item.phase + (item.detail ? '  ' + item.detail : ''))
            .layoutWeight(1).fontSize(12)
            .fontColor(item.phase === Phase.Failed || item.phase === Phase.Invalid || item.phase === Phase.Lost ?
              '#BF3640' : '#62728A')
        }
        if (item.rate > 0 && item.phase === Phase.Running) {
          Text(displaySize(item.rate) + '/s').fontColor('#235EDF').fontSize(12)
        }
      }.width('100%')
      Row({ space: 5 }) {
        if (canPause(item.phase)) {
          this.chip('暂停', false, () => this.operate([item], 'pause'))
        } else if (canResume(item.phase)) {
          this.chip(item.phase === Phase.Failed ? '重试' : '继续', false, () => this.operate([item], 'resume'))
        } else if (item.phase === Phase.Done) {
          this.chip(isMedia(item.name) ? '播放' : '预览', true, () => this.open(item, false))
          this.chip('外部打开', false, () => this.open(item, true))
          this.chip('导出', false, () => this.save(item))
        }
        Blank()
        Button('删除').fontSize(13).fontColor('#BF3640').backgroundColor('#FFF1F2')
          .height(34).padding({ left: 10, right: 10 }).onClick(() => this.askRemove([item]))
      }.width('100%')
    }
    .padding(15)
    .width('100%')
    .borderRadius(18)
    .backgroundColor(Color.White)
  }

  build() {
    Column({ space: 14 }) {
      Row() {
        Text('传输').fontSize(28).fontWeight(FontWeight.Bold).fontColor('#17243A')
        Blank()
        if (this.throughput > 0) {
          Text(displaySize(this.throughput) + '/s').fontColor('#235EDF').fontSize(14).margin({ right: 10 })
        }
        this.chip(this.settings ? '收起' : '下载设置', this.settings, () => this.settings = !this.settings)
      }.width('100%')
      if (this.selected.length > 0) {
        Row({ space: 6 }) {
          this.chip('取消 ' + this.selected.length, false, () => this.selected = [])
          this.chip('暂停', false, () => this.operate(this.group(), 'pause'))
          this.chip('继续', false, () => this.operate(this.group(), 'resume'))
          this.chip('删除', false, () => this.askRemove(this.group()))
        }.width('100%')
      } else {
        Row({ space: 6 }) {
          ForEach(['全部', '未完成', '已完成'], (title: string, idx: number) => {
            this.chip(title, this.tab === idx, () => this.tab = idx)
          })
          Blank()
          if (this.matching().length > 0) {
            this.chip('全选', false, () => this.selected = this.matching().map((row: Download) => row.tid))
          }
        }.width('100%')
      }
      if (this.warning.length > 0) {
        Text(this.warning).fontSize(13).fontColor('#BF3640')
      }
      List({ space: 12 }) {
        if (this.settings) {
          ListItem() { this.preferences() }
        }
        if (this.matching().length === 0) {
          ListItem() {
            Column({ space: 10 }) {
              Text(this.tab === 2 ? '还没有已完成的下载' : '暂无下载任务')
                .fontSize(18).fontWeight(FontWeight.Medium).fontColor('#17243A')
              Text('在解析页选择文件开始下载。完成后可以播放、预览或导出到系统文件夹。')
                .fontColor('#62728A').fontSize(14).lineHeight(22).textAlign(TextAlign.Center)
            }.padding(30).width('100%').margin({ top: 32 })
          }
        }
        ForEach(this.matching(), (item: Download) => {
          ListItem() { this.task(item) }
        }, (row: Download) => row.tid + ':' + row.phase + ':' + row.received + ':' + row.total + ':' + row.rate + ':' + row.detail)
      }.width('100%').layoutWeight(1).scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F4F6FA')
    .padding({ left: 16, right: 16, top: 16 })
  }
}
