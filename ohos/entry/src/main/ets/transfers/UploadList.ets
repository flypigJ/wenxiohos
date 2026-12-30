import { longPressMenu, sheetMaterial } from '../core/SystemMaterial'
import { deviceInfo } from '@kit.BasicServicesKit'
import { CardSurface } from '../core/Backdrop'
import { cardEffect, cardLight } from '../core/BackdropLayer'
import { AccountStore } from '../cloud/AccountStore'
import { UploadQueue, UploadRow, UploadDetail, UploadDetails } from '../cloud/uploads/UploadQueue'
import { FileGlyph } from '../cloud/FileIcons'
import { fileCommandIcon } from '../cloud/FileControls'
import { DriveFile } from '../cloud/Files'
import { IconAction, EmptyList } from '../core/Controls'
import { touchFeedback } from '../core/Feedback'
import { providers, Provider } from '../core/Providers'
import { pressLight } from '../core/TouchLight'
import { displaySize } from './TransferModel'

interface UploadView {
  item: UploadRow
  key: number
  current: () => boolean
}

const DETAIL_SIZE = 12
const DETAIL_STATUS: string[] = ['', 'running', 'waiting', 'success', 'skipped', 'failed', 'uncertain']
const DETAIL_LABELS: string[] = ['全部', '传输中', '等待中', '已完成', '已跳过', '失败', '未确认']

function detailCounts(page: UploadDetails): string {
  const counts: string[] = []
  if (page.rapid) counts.push('秒传 ' + page.rapid)
  if (page.uploaded) counts.push('中转 ' + page.uploaded)
  if (page.skipped) counts.push('同名跳过 ' + page.skipped)
  if (page.failed) counts.push('失败 ' + page.failed)
  if (page.uncertain) counts.push('未确认 ' + page.uncertain)
  return counts.join('  ')
}

function byteProgress(entry: UploadDetail): boolean {
  return entry.status === 'running' && entry.total > 0 &&
    (entry.phase === '正在下载' || entry.phase === '正在上传')
}

function detailKey(entry: UploadDetail): string {
  return [String(entry.index), entry.status, entry.phase, String(entry.done), String(entry.total), entry.error].join(':')
}

function sameTask(a: UploadRow, b: UploadRow): boolean {
  return a.id === b.id && a.platform === b.platform && a.ownerId === b.ownerId
}

function resumable(item: UploadRow): boolean {
  return item.retryable && !item.uncertain && !item.active && !item.finished
}

function batchResumable(item: UploadRow): boolean {
  return resumable(item) && !item.reselect
}

function canCheck(item: UploadRow): boolean {
  return item.checkable === true && item.copying && item.uncertain && !item.active && !item.finished
}

function section(item: UploadRow): number {
  if (item.uncertain) return 3
  if (item.active) return 1
  return item.finished ? 2 : item.retryable ? 3 : 0
}

function uploadSpeed(item: UploadRow): string {
  if (!item.active) return ''
  const rates: string[] = []
  const up = item.uploadRate ?? 0
  const down = item.downloadRate ?? 0
  if (Number.isFinite(up) && up > 0) rates.push('上行 ' + (up < 1 ? '<1 B' : displaySize(up)) + '/s')
  if (Number.isFinite(down) && down > 0) rates.push('下行 ' + (down < 1 ? '<1 B' : displaySize(down)) + '/s')
  return rates.join('  ')
}

function uploadFolder(view: UploadView): string {
  if (!view.current()) return ''
  const item = view.item
  const target = UploadQueue.location(item.id)
  if (!target || !target.owner || target.owner !== item.ownerId || target.platform !== item.platform) return ''
  return target.path.length ? target.path.map((file: DriveFile) => file.name).join(' / ') : '全部文件'
}

@Component
struct UploadSummary {
  @Prop item: UploadRow
  @Prop expanded: boolean = false

  private caption(): string {
    const p = providers.find((provider: Provider) => provider.id === this.item.platform)
    const counts = this.item.folder && this.item.files ? '  ' +
      (this.item.completed + (this.item.copying ? this.item.skipped : 0)) + '/' + this.item.files + ' 个文件' : ''
    const account = this.item.ownerId ? AccountStore.ownerTitle(this.item.platform, this.item.ownerId) : ''
    return (this.item.copying ? '复制到' : '') + (p?.label ?? '') + (account ? ' · ' + account : '') +
      (this.item.uncertain ? '' : '  ' + this.item.phase) + counts
  }

  build() {
    Row({ space: 10 }) {
      FileGlyph({ name: this.item.name, folder: this.item.folder, extent: 36 })
      Column({ space: 5 }) {
        Text(this.item.name).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .maxLines(this.expanded ? 128 : 2).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.item.uncertain) {
          Text(this.item.active ? '正在核对文件' : '结果未确认').fontSize(13).fontWeight(FontWeight.Medium)
            .fontColor(this.item.active ? $r('app.color.link') : $r('app.color.danger'))
        }
        Text(this.caption()).fontSize(12).fontColor($r('app.color.muted')).maxLines(this.expanded ? 8 : 2)
        if (!this.item.finished && this.item.total > 0) {
          Progress({ value: Math.min(100, 100 * this.item.done / this.item.total), total: 100 })
            .width('100%').color($r('app.color.link')).backgroundColor($r('app.color.track'))
        }
        if (this.item.total > 0) {
          Text((this.item.finished ? '' : displaySize(this.item.done) + ' / ') + displaySize(this.item.total))
            .fontSize(12).fontColor($r('app.color.muted'))
        }
        if (uploadSpeed(this.item)) {
          Text(uploadSpeed(this.item)).fontSize(12).fontColor($r('app.color.link'))
        }
        if (this.item.skipped) {
          Text('已跳过 ' + this.item.skipped + (this.item.copying ? ' 个同名文件' : ' 个符号链接')).fontSize(12).fontColor($r('app.color.muted'))
        }
        if (this.item.error) {
          Text(this.item.error).fontSize(12).fontColor($r('app.color.danger'))
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }.width('100%')
  }
}

@Component
export struct UploadList {
  @Prop cards: CardSurface = { tint: '', frosted: false, light: false, adjustable: false }
  @Prop @Watch('sync') filter: number = 0
  @Prop @Watch('sync') active: boolean = false
  @Prop inset: number = 8
  @Prop allowOpen: boolean = true
  onOpen: (platform: string, id: string) => void = () => {}
  onCopy: (value: string) => Promise<boolean> = () => Promise.resolve(false)
  @State private rows: UploadView[] = []
  @State private inspecting: boolean = false
  @State private detail?: UploadView = undefined
  @State private results?: UploadDetails = undefined
  @State private resultFilter: number = 0
  @State private resultPage: number = 0
  @State private continuing: boolean = false
  private opening?: UploadView
  private copyingName: boolean = false
  private sequence: number = 0
  private revision: number = 0
  private stop?: () => void

  aboutToAppear(): void { this.sync() }
  aboutToDisappear(): void {
    this.revision++
    this.stop?.()
    this.stop = undefined
    this.opening = undefined
    this.inspecting = false
    this.detail = undefined
    this.clearResults()
  }

  private sync(): void {
    const revision = ++this.revision
    this.stop?.()
    this.stop = undefined
    this.rows = []
    this.opening = undefined
    this.inspecting = false
    this.detail = undefined
    this.clearResults()
    if (this.active) {
      this.stop = UploadQueue.watch((all: UploadRow[]) => {
        if (revision === this.revision) this.refresh(all)
      })
    }
  }

  // Keep the same control identity across progress updates, never across
  // removal, account changes or filter changes. Details can outlive a filter hit.
  private refresh(all: UploadRow[]): void {
    const previous = new Map<string, UploadView>()
    for (const view of this.rows) previous.set(view.item.id, view)
    if (this.detail) previous.set(this.detail.item.id, this.detail)
    const rows: UploadView[] = []
    let detail: UploadView | undefined = undefined
    for (const item of all) {
      const visible = !this.filter || this.filter === section(item)
      if (!visible && this.detail?.item.id !== item.id) continue
      const old = previous.get(item.id)
      const view: UploadView = old && sameTask(old.item, item) && old.current() ?
        { item, key: old.key, current: old.current } :
        { item, key: ++this.sequence, current: AccountStore.watching(item.platform) }
      if (visible) rows.push(view)
      if (this.detail?.key === view.key) detail = view
    }
    this.rows = rows
    if (this.detail) {
      this.detail = detail
      if (!detail) {
        this.opening = undefined
        this.inspecting = false
        this.clearResults()
      } else if (this.inspecting) this.loadResults(detail, this.resultFilter, this.resultPage)
    }
  }

  private live(view: UploadView): UploadRow | undefined {
    if (!this.active || !this.stop || !view.current() ||
      (this.detail?.key !== view.key && !this.rows.some((r: UploadView) => r.key === view.key))) return undefined
    return UploadQueue.rows().find((row: UploadRow) => sameTask(row, view.item))
  }

  private inspect(view: UploadView): void {
    if (this.inspecting || this.opening) return
    const item = this.live(view)
    if (!item) return
    this.detail = { item, key: view.key, current: view.current }
    this.inspecting = true
    this.loadResults(this.detail, 0, 0)
  }

  private clearResults(): void {
    this.results = undefined
    this.resultFilter = 0
    this.resultPage = 0
  }

  private loadResults(view: UploadView, filter: number, page: number): void {
    const shown = this.detail
    if (!this.inspecting || !shown || shown.key !== view.key || !Number.isInteger(filter) ||
      filter < 0 || filter >= DETAIL_STATUS.length || !Number.isSafeInteger(page) || page < 0) return
    // The control can retain its initial view while directory scanning finishes.
    if (!shown.item.copying || !shown.item.folder || !shown.item.detailCount) {
      this.clearResults()
      return
    }
    const item = this.live(view)
    if (!item || !view.current()) {
      this.inspecting = false
      this.detail = undefined
      this.clearResults()
      return
    }
    if (!item.copying || !item.folder || !item.detailCount) {
      this.clearResults()
      return
    }
    const status = DETAIL_STATUS[filter]
    let next = UploadQueue.details(item.id, page * DETAIL_SIZE, DETAIL_SIZE, status)
    // Progress callbacks can remove the last entry from a filtered page.
    if (next && page && page * DETAIL_SIZE >= next.total) {
      page = Math.max(0, Math.ceil(next.total / DETAIL_SIZE) - 1)
      next = UploadQueue.details(item.id, page * DETAIL_SIZE, DETAIL_SIZE, status)
    }
    if (!this.inspecting || this.detail?.key !== view.key) return
    if (!view.current()) {
      this.inspecting = false
      this.detail = undefined
      this.clearResults()
      return
    }
    if (!next) { this.clearResults(); return }
    this.resultFilter = filter
    this.resultPage = page
    this.results = next
  }

  private openFolder(view: UploadView): void {
    if (!this.allowOpen || this.opening) return
    const item = this.live(view)
    if (!item || !uploadFolder(view)) return
    if (this.inspecting) {
      if (this.detail?.key !== view.key) return
      this.opening = view
      this.inspecting = false
      this.clearResults()
    } else this.onOpen(item.platform, item.id)
  }

  private dismissed(): void {
    if (this.inspecting) return
    const view = this.opening
    const item = view ? this.live(view) : undefined
    this.opening = undefined
    this.detail = undefined
    this.clearResults()
    if (this.allowOpen && item && view && uploadFolder(view)) this.onOpen(item.platform, item.id)
  }

  private async copyName(view: UploadView): Promise<void> {
    const item = this.live(view)
    if (!item || this.copyingName) return
    this.copyingName = true
    try { await this.onCopy(item.name) } catch {
      if (this.live(view)) this.getUIContext().getPromptAction().showToast({ message: '复制失败' })
    } finally { this.copyingName = false }
  }

  private control(view: UploadView, pause: boolean): void {
    const item = this.live(view)
    if (!item || this.continuing || (pause ? !item.active :
      !resumable(item) || !!item.reselect !== !!view.item.reselect)) return
    if (pause) UploadQueue.pause(item.id)
    else UploadQueue.start(item.id)
    touchFeedback()
  }

  private checkReceipt(view: UploadView): void {
    const item = this.live(view)
    if (!item || this.continuing || !canCheck(item)) return
    touchFeedback()
    UploadQueue.checkReceipt(item.id).catch(() => {
      if (this.live(view)) this.getUIContext().getPromptAction().showToast({ message: '未能核对目标文件' })
    })
  }

  private remove(view: UploadView): void {
    const item = this.live(view)
    if (!item || this.continuing || (item.uncertain && item.active)) return
    const acknowledge = item.acknowledge === true
    const operation = item.copying ? '复制' : '上传'
    this.getUIContext().showAlertDialog({
      title: acknowledge ? '移除结果未确认的任务？' : '移除' + operation + (item.finished ? '记录？' : '任务？'),
      message: acknowledge ? '请先核对目标网盘。移除后会解除此任务的同名限制，原文件和已传文件都会保留。' :
        item.copying ? '原文件和已复制到目标网盘的文件会保留。' : '已上传的内容和本机原文件会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: acknowledge ? '已核对并移除' : '移除', fontColor: $r('app.color.danger'), action: () => {
        const now = this.live(view)
        if (!now || this.continuing || now.uncertain !== item.uncertain || now.active !== item.active ||
          now.finished !== item.finished || (now.acknowledge === true) !== acknowledge) return
        UploadQueue.remove(item.id, acknowledge)
        touchFeedback()
      } }
    })
  }

  private async resumeAll(): Promise<void> {
    if (!this.active || !this.stop || this.filter !== 3 || this.continuing) return
    const latest = new Map<string, UploadRow>()
    for (const item of UploadQueue.rows()) if (batchResumable(item)) latest.set(item.id, item)
    const selected: UploadView[] = []
    for (const view of this.rows) {
      const item = latest.get(view.item.id)
      if (!item || !sameTask(item, view.item) || !batchResumable(view.item) || !view.current()) continue
      selected.push(view)
      latest.delete(item.id)
    }
    if (!selected.length) return
    const revision = this.revision
    const current = (): boolean => this.revision === revision && this.active &&
      selected.every((view: UploadView) => view.current())
    this.continuing = true
    try {
      await UploadQueue.resumeAll(selected.map((view: UploadView) => view.item.id), current)
    } catch {
      if (current()) this.getUIContext().getPromptAction().showToast({ message: '部分任务未能继续，请查看任务详情' })
    } finally { this.continuing = false }
  }

  @Builder
  private menu(view: UploadView) {
    Menu() {
      MenuItem({ content: '详情', symbolEndIcon: fileCommandIcon('详情', $r('sys.symbol.doc_text')) })
        .onClick(() => this.inspect(view))
      MenuItem({ content: '复制名称', symbolEndIcon: fileCommandIcon('复制名称', $r('sys.symbol.doc_text_on_doc_text')) })
        .onClick(() => { this.copyName(view) })
      if (view.item.reselect && resumable(view.item)) {
        MenuItem({ content: '重新选择原文件', symbolEndIcon: fileCommandIcon('重新选择原文件', $r('sys.symbol.folder')) })
          .onClick(() => this.control(view, false))
      }
      if (canCheck(view.item)) {
        MenuItem({ content: '核对结果', symbolEndIcon: fileCommandIcon('核对结果', $r('sys.symbol.magnifyingglass')) })
          .onClick(() => this.checkReceipt(view))
      }
      if (this.allowOpen && uploadFolder(view)) {
        MenuItem({ content: '打开目标目录', symbolEndIcon: fileCommandIcon('打开目标目录', $r('sys.symbol.folder')) })
          .onClick(() => this.openFolder(view))
      }
    }
  }

  @Builder
  private detailActions(view: UploadView) {
    Row({ space: 12 }) {
      Button('复制名称').attributeModifier(pressLight).height(44).layoutWeight(1).fontSize(15)
        .backgroundColor($r('app.color.soft')).fontColor($r('app.color.link'))
        .onClick(() => { this.copyName(view) })
      if (canCheck(view.item)) {
        Button('核对结果').attributeModifier(pressLight).height(44).layoutWeight(1).fontSize(15)
          .enabled(!this.continuing).onClick(() => this.checkReceipt(view))
      } else if (this.allowOpen && uploadFolder(view)) {
        Button('打开目标目录').attributeModifier(pressLight).height(44).layoutWeight(1).fontSize(15)
          .backgroundColor($r('app.color.soft')).fontColor($r('app.color.link'))
          .onClick(() => this.openFolder(view))
      }
    }.width('100%')
  }

  @Builder
  private resultRow(entry: UploadDetail) {
    Column({ space: 3 }) {
      Text(entry.path).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
        .maxLines(deviceInfo.sdkApiVersion >= 24 ? 2 : 1).textOverflow({ overflow: TextOverflow.Ellipsis })
        .ellipsisMode(deviceInfo.sdkApiVersion >= 24 ? EllipsisMode.MULTILINE_START : EllipsisMode.START)
        .accessibilityText(entry.path)
      Text(entry.phase + '  ' + (byteProgress(entry) ? displaySize(entry.done) + ' / ' : '') + displaySize(entry.total))
        .fontSize(14).fontColor(entry.status === 'running' ? $r('app.color.link') : $r('app.color.muted'))
      if (byteProgress(entry)) {
        Progress({ value: Math.min(100, 100 * entry.done / entry.total), total: 100 })
          .width('100%').color($r('app.color.link')).backgroundColor($r('app.color.track'))
      }
      if (entry.error) {
        Text(entry.error).fontSize(14).fontColor($r('app.color.danger'))
      }
    }.width('100%').alignItems(HorizontalAlign.Start).justifyContent(FlexAlign.Center)
    .constraintSize({ minHeight: entry.error ? 96 : 64 }).padding({ top: 10, bottom: 10 })
  }

  @Builder
  private resultArea(view: UploadView) {
    if (this.results) {
      Column({ space: 8 }) {
        Row() {
          Text('文件明细').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          Blank()
          Text('共 ' + (this.detail?.item.detailCount ?? 0) + ' 项').fontSize(14).fontColor($r('app.color.muted'))
        }.width('100%')
        if (detailCounts(this.results)) {
          Text(detailCounts(this.results)).fontSize(14).fontColor($r('app.color.muted'))
        }
        Row({ space: 8 }) {
          Select(DETAIL_LABELS.map((title: string): SelectOption => { return { value: title } }))
            .selected(this.resultFilter).value(DETAIL_LABELS[this.resultFilter]).font({ size: 14 })
            .height(40).accessibilityText('按文件状态筛选')
            .onSelect((index: number) => this.loadResults(view, index, 0))
          Blank()
          if (this.results.total > DETAIL_SIZE) {
            IconAction({ glyph: $r('sys.symbol.chevron_left'), label: '上一页',
              action: () => this.loadResults(view, this.resultFilter, this.resultPage - 1) })
              .enabled(this.resultPage > 0)
            Text((this.resultPage + 1) + ' / ' + Math.ceil(this.results.total / DETAIL_SIZE))
              .fontSize(14).fontColor($r('app.color.muted'))
            IconAction({ glyph: $r('sys.symbol.chevron_right'), label: '下一页',
              action: () => this.loadResults(view, this.resultFilter, this.resultPage + 1) })
              .enabled((this.resultPage + 1) * DETAIL_SIZE < this.results.total)
          } else if (this.resultFilter) {
            Text(this.results.total + ' 项').fontSize(14).fontColor($r('app.color.muted'))
          }
        }.width('100%')
        Column() {
          if (!this.results.items.length) {
            Text('没有符合条件的文件').fontSize(14).fontColor($r('app.color.muted')).height(64)
          }
          ForEach(this.results.items, (entry: UploadDetail, i: number) => {
            Column() {
              if (i > 0) {
                Divider().strokeWidth(0.5).color($r('app.color.files_divider'))
              }
              this.resultRow(entry)
            }.width('100%')
          }, (entry: UploadDetail, i: number) => view.key + ':' + i + ':' + detailKey(entry))
        }.width('100%').padding({ left: 16, right: 16 }).borderRadius(16)
        .cardStyle()
      }.width('100%').alignItems(HorizontalAlign.Start)
    }
  }

  @Builder
  private details() {
    Scroll() {
      Column({ space: 16 }) {
        if (this.detail) {
          Column({ space: 12 }) {
            UploadSummary({ item: this.detail.item, expanded: true })
            if (uploadFolder(this.detail)) {
              Row({ space: 12 }) {
                Text('目标目录').fontSize(15).fontColor($r('app.color.ink'))
                Text(uploadFolder(this.detail)).fontSize(14).fontColor($r('app.color.muted'))
                  .textAlign(TextAlign.End).layoutWeight(1)
              }.width('100%').constraintSize({ minHeight: 40 })
            }
          }.width('100%').padding(16).borderRadius(16)
            .cardStyle()
          this.detailActions(this.detail)
          this.resultArea(this.detail)
        }
      }.width('100%').padding({ top: 8, left: 16, right: 16, bottom: 24 })
    }.width('100%').scrollBar(BarState.Auto)
  }

  @Styles
  cardStyle() {
    .backgroundColor(this.cards.tint || $r('app.color.surface'))
    .backgroundEffect(cardEffect(this.cards.frosted))
    .linearGradient(cardLight(this.cards.light))
  }

  build() {
    List({ space: 12 }) {
      if (this.filter === 3 && this.rows.some((view: UploadView) => batchResumable(view.item))) {
        ListItem() {
          Row() {
            Blank()
            Button('全部继续').attributeModifier(pressLight).height(40).fontSize(14).fontWeight(FontWeight.Medium)
              .backgroundColor($r('app.color.soft')).fontColor($r('app.color.link'))
              .enabled(!this.continuing).onClick(() => { this.resumeAll() })
          }.width('100%')
        }
      }
      if (!this.rows.length) {
        ListItem() {
          EmptyList({ glyph: $r('sys.symbol.arrow_up_circle'),
            label: this.filter === 1 ? '暂无进行中的任务' : this.filter === 2 ? '还没有已完成的上传' :
              this.filter === 3 ? '暂无待处理任务' : '暂无上传任务' })
        }
      }
      ForEach(this.rows, (view: UploadView, i: number) => {
        ListItem() {
          Row({ space: 10 }) {
            Row() {
              UploadSummary({ item: this.rows[i]?.item ?? view.item })
            }.layoutWeight(1).padding({ left: 16, top: 16, bottom: 16 })
              .accessibilityDescription('点击查看详情，长按显示更多操作').onClick(() => this.inspect(view))
            if (this.rows[i]?.item.active) {
              IconAction({ glyph: $r('sys.symbol.pause'), label: this.rows[i]?.item.uncertain ? '停止核对' : view.item.copying ? '暂停复制' : '暂停上传',
                action: () => this.control(view, true) }).enabled(!this.continuing)
            } else if (canCheck(this.rows[i]?.item ?? view.item)) {
              IconAction({ glyph: $r('sys.symbol.magnifyingglass'), label: '核对结果',
                action: () => this.checkReceipt(view) }).enabled(!this.continuing)
            } else if (this.rows[i]?.item.reselect && resumable(this.rows[i]?.item ?? view.item)) {
              IconAction({ glyph: $r('sys.symbol.folder'), label: '重新选择原文件',
                action: () => this.control(view, false) }).enabled(!this.continuing)
            } else if (resumable(this.rows[i]?.item ?? view.item)) {
              IconAction({ glyph: $r('sys.symbol.play_fill'), label: view.item.copying ? '开始复制' : '开始上传',
                action: () => this.control(view, false) }).enabled(!this.continuing)
            }
            IconAction({ glyph: $r('sys.symbol.trash'), label: view.item.copying ? '移除复制' : '移除上传',
              action: () => this.remove(view) }).enabled(!this.continuing)
          }.width('100%').padding({ right: 10 }).borderRadius(20)
            .cardStyle()
            .bindContextMenu(this.menu(view), ResponseType.LongPress, longPressMenu())
        }
      }, (view: UploadView, i: number) => view.key + ':' + i)
    }.width('100%').height('100%').scrollBar(BarState.Off).contentEndOffset(this.inset)
      .bindSheet($$this.inspecting, this.details(), { systemMaterial: sheetMaterial(),
        height: this.results && this.results.items.length > 3 ? '86%' : SheetSize.FIT_CONTENT,
        title: { title: this.detail?.item.copying ? '复制详情' : '上传详情' },
        showClose: true, onDisappear: () => this.dismissed() })
  }
}
