import { pressLight, rowPress } from '../core/TouchLight'
import { DriveFile, fileKey } from './Files'
import { copySelection } from './copy/CopyPolicy'
import { shareCopySelection } from './copy/ShareCopy'
import { DirectoryRows } from './DirectoryRows'
import { FileGlyph } from './FileIcons'
import { ThumbnailSession } from './ThumbnailSession'
import { ActionTile, browseOnlyEntry, FILE_MENU_WIDTH, fileCommandIcon, fileMenuOptions, fileSummary } from './FileControls'
import { canSelectFolder } from '../transfers/FolderWriter'
import { kind } from '../core/Links'
import { EmptyList } from '../core/Controls'
import { ucVideo } from './UcContent'
import { canCopyDownload } from './DownloadLink'

@Component
export struct DirectoryList {
  @Link @Watch('changed') rows: DriveFile[]
  private data: DirectoryRows<DriveFile> = new DirectoryRows<DriveFile>()
  @State private empty: boolean = true
  current: () => boolean = () => true

  private previews?: ThumbnailSession

  aboutToAppear(): void {
    if (this.platform === 'quark' || this.platform === 'uc') this.previews = new ThumbnailSession(this.platform, !this.drive)
    this.changed()
  }

  aboutToDisappear(): void { this.previews?.close() }
  private changed(): void {
    // A departing Refresh stays alive until its transition ends. It must
    // keep displaying its own rows even as the new folder finishes loading.
    if (!this.current()) return
    this.empty = this.rows.length === 0
    let append = !this.drive && this.platform === 'lanzou' && this.data.totalCount() > 0 &&
      this.rows.length > this.data.totalCount()
    // Preserve the active gesture only while every displayed row still
    // targets the same object in the same position after sorting.
    for (let i = 0; append && i < this.data.totalCount(); i++) {
      append = this.data.getData(i) === this.rows[i]
    }
    this.data.replace(this.rows, append)
  }
  @Prop pageState: string = ''
  loadPage: (automatic: boolean) => void = () => {}
  @Prop grid: boolean
  @Prop picking: boolean
  @Prop chosen: string[]
  @Prop drive: boolean
  @Prop writable: boolean = false
  @Prop platform: string
  @Prop downloadable: boolean
  @Prop share: boolean
  @Prop canCopy: boolean = false
  @Prop familyPath: DriveFile[] = []
  @Prop canUcShare: boolean = false
  @Prop canSave: boolean = false
  @Prop saved: string[] = []
  @Prop @Watch('reveal') highlight: string = ''
  @Prop selectable: boolean
  action: (name: string, item: DriveFile) => void = () => {}
  @State private lanes: number = 3
  restoreOffset: number = 0
  onOffset: (value: number) => void = () => {}
  private scroller: ListScroller = new ListScroller()

  private reveal(): void {
    if (!this.current() || !this.highlight) return
    const index = this.rows.findIndex((file: DriveFile) => fileKey(file) === this.highlight)
    if (index < 0) return
    this.getUIContext().postFrameCallback({ onIdle: () => {}, onFrame: () => {
      if (this.current() && this.highlight && index < this.rows.length) this.scroller.scrollToIndex(index, false, ScrollAlign.CENTER)
    } })
  }

  private direct(file: DriveFile): boolean {
    return !file.space && !file.downloadBlocked && (this.downloadable || !!file.download ||
      this.platform === 'ilanzou' && file.folder)
  }

  private editable(file: DriveFile): boolean {
    return this.drive && this.writable && !file.readOnly && !file.space && !browseOnlyEntry(this.platform, true, file)
  }

  private movable(file: DriveFile): boolean {
    return this.editable(file) && (!file.folder || this.platform !== 'lanzou')
  }

  private copyShortcut(item: DriveFile): boolean {
    return this.canCopy && (this.drive ? copySelection(item, this.platform, this.familyPath) : this.direct(item) && shareCopySelection(item, this.platform))
  }

  private nameBelowShortcuts(item: DriveFile): boolean {
    if (this.drive) return this.share && this.editable(item)
    return this.share && !item.restoreBlocked && this.copyShortcut(item)
  }

  @Builder
  private quick(name: string, icon: Resource, item: DriveFile) {
    ActionTile({ title: name, icon, menu: true, action: () => this.action(name, item) }).layoutWeight(1)
  }

  @Builder
  private shortcuts(item: DriveFile) {
    Row() {
      if (this.drive) {
        if (this.share && this.editable(item)) { this.quick('分享', $r('sys.symbol.share'), item) }
        if (this.copyShortcut(item)) { this.quick('复制到', $r('sys.symbol.plus_square_on_square'), item) }
        else if (this.direct(item)) { this.quick('下载', $r('sys.symbol.arrow_down_circle'), item) }
        if (this.movable(item)) { this.quick('移动', $r('sys.symbol.arrow_right_folder_circle'), item) }
      } else {
        if (this.direct(item)) { this.quick('下载', $r('sys.symbol.arrow_down_circle'), item) }
        if (this.share && !item.restoreBlocked) { this.quick('转存', $r('sys.symbol.folder_badge_plus'), item) }
        if (this.copyShortcut(item)) { this.quick('复制到', $r('sys.symbol.plus_square_on_square'), item) }
      }
      if (!this.nameBelowShortcuts(item)) {
        this.quick('复制名称', $r('sys.symbol.doc_text_on_doc_text'), item)
      }
    }.width('100%').height(54)
  }

  @Builder
  private command(name: string, icon: Resource, item: DriveFile) {
    MenuItem({ content: name, symbolEndIcon: fileCommandIcon(name, icon) })
      .contentFontColor(name === '删除' ? $r('app.color.danger') : $r('app.color.ink'))
      .onClick(() => this.action(name, item))
  }

  @Builder
  private fileMenu(item: DriveFile) {
    Menu() {
      if (browseOnlyEntry(this.platform, this.drive, item)) {
        this.command('复制名称', $r('sys.symbol.doc_text_on_doc_text'), item)
      } else {
        MenuItem(this.shortcuts(item))
        MenuItemGroup() {
          if (this.drive && this.copyShortcut(item) && this.direct(item)) {
            this.command('下载', $r('sys.symbol.arrow_down_circle'), item)
          }
          if (this.direct(item) && canSelectFolder()) {
            this.command('下载到…', $r('sys.symbol.folder'), item)
          }
          if (this.direct(item) && canCopyDownload(this.platform, this.drive, item)) {
            this.command('复制下载链接', $r('sys.symbol.link'), item)
          }
          if (this.platform === 'uc' && (this.drive || (this.canUcShare && !item.restoreBlocked)) &&
            this.direct(item) && ucVideo(item)) {
            this.command('下载可播放版本', $r('sys.symbol.film'), item)
          }
          if (!item.folder && this.direct(item) && kind(item.name) !== 'file') {
            this.command(kind(item.name) === 'media' ? '播放' : '预览', $r('sys.symbol.eye'), item)
          }
          if (this.canSave && !item.space && (!this.drive || !item.readOnly || item.spaceId?.startsWith('@' + this.platform + ':'))) {
            if (this.saved.includes(fileKey(item))) { this.command('取消收藏', $r('sys.symbol.star_fill'), item) }
            else { this.command('收藏', $r('sys.symbol.star'), item) }
          }
          if (this.selectable) {
            this.command('多选', $r('sys.symbol.checkmark_circle'), item)
          }
          if (this.nameBelowShortcuts(item)) {
            this.command('复制名称', $r('sys.symbol.doc_text_on_doc_text'), item)
          }
          if (this.editable(item)) {
            this.command('重命名', $r('sys.symbol.rename'), item)
          } else {
            this.command('原网页', $r('sys.symbol.rectangle_on_rectangle'), item)
          }
        }
      }
      MenuItemGroup() {
        this.command('详情', $r('sys.symbol.doc_text'), item)
        if (this.editable(item)) { this.command('删除', $r('sys.symbol.trash'), item) }
      }
    }.width(FILE_MENU_WIDTH)
  }

  @Builder
  private check(item: DriveFile) {
    Checkbox().width(20).height(20).margin({ left: 8, right: 8 }).select(this.chosen.includes(fileKey(item)))
      .hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
  }

  @Builder
  private icon(item: DriveFile, size: number) {
    Stack({ alignContent: Alignment.TopStart }) {
      FileGlyph({ name: item.name, folder: item.folder, extent: size, thumbnail: item.thumbnail ?? '', previews: this.previews })
      if (this.saved.includes(fileKey(item))) {
        SymbolGlyph($r('sys.symbol.star_fill')).fontSize(13).fontColor(['#ED9913'])
          .width(17).height(17).borderRadius(9).backgroundColor($r('app.color.files_background'))
          .accessibilityText('已收藏')
      }
    }
  }

  @Builder
  private line(item: DriveFile) {
    Row() {
      this.icon(item, 38)
      Column({ space: 3 }) {
        Text(item.name).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(fileSummary(item)).fontSize(12).fontColor($r('app.color.muted')).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1).margin({ left: 16, right: 4 })
      if (this.picking) {
        this.check(item)
      } else if (item.folder) {
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('app.color.files_chevron')])
      } else if (!this.direct(item)) {
        SymbolGlyph(this.drive ? $r('sys.symbol.ellipsis_circle') : $r('sys.symbol.rectangle_on_rectangle'))
          .fontSize(20).fontColor([$r('app.color.muted')]).margin({ right: 5 })
      }
    }.width('100%').padding({ top: 6, bottom: 6, left: 8, right: 8 }).constraintSize({ minHeight: 59 })
  }

  @Builder
  private tile(item: DriveFile) {
    Column({ space: 5 }) {
      Stack({ alignContent: Alignment.BottomEnd }) {
        Row() { this.icon(item, 90) }.width('100%').justifyContent(FlexAlign.Center)
        if (this.picking) {
          Row() { this.check(item) }.height(30).borderRadius(16).backgroundColor($r('app.color.files_background'))
        }
      }.width('100%').height(90)
      Text(item.name).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
        .maxLines(2).textAlign(TextAlign.Center).textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(fileSummary(item)).fontSize(11).fontColor($r('app.color.muted')).maxLines(2)
        .textAlign(TextAlign.Center).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.padding({ top: 16, left: 4, right: 4 }).width('100%').constraintSize({ minHeight: 169 })
  }

  @Builder
  private entry(item: DriveFile) {
    Column() {
      if (this.grid) { this.tile(item) }
      else { this.line(item) }
    }.width('100%').borderRadius(16).attributeModifier(rowPress).accessibilityGroup(this.picking)
      .backgroundColor(this.highlight === fileKey(item) ? $r('app.color.files_target') : Color.Transparent)
      .accessibilitySelected(this.picking && this.chosen.includes(fileKey(item)))
      .enabled(!this.picking || !browseOnlyEntry(this.platform, this.drive, item))
      .onClick(() => this.action('打开', item))
  }

  @Builder
  private pageFooter() {
    Row({ space: 8 }) {
      if (this.pageState === 'loading') {
        LoadingProgress().width(20).height(20)
        Text('正在加载').fontColor($r('app.color.muted')).fontSize(14)
      } else {
        Button(this.pageState === 'refresh' ? '刷新目录' : this.pageState === 'retry' ? '加载失败，点击重试' : '加载更多')
          .attributeModifier(pressLight).fontSize(14).fontColor($r('app.color.link'))
          .backgroundColor(Color.Transparent).height(44).onClick(() => this.loadPage(false))
      }
    }.width('100%').height(52).justifyContent(FlexAlign.Center)
  }

  build() {
    List({ scroller: this.scroller }) {
      if (this.empty && !this.pageState) {
        ListItem() { EmptyList({ label: '目录为空' }) }
      }
      LazyForEach(this.data, (item: DriveFile) => {
        ListItem() {
          if (this.picking) { this.entry(item) }
          else {
            Column() { this.entry(item) }.width('100%').borderRadius(16)
              .bindContextMenu(this.fileMenu(item), ResponseType.LongPress,
                fileMenuOptions())
          }
        }
      }, (_item: DriveFile, index: number) => this.data.key(index))
      if (this.pageState) { ListItemGroup({ header: this.pageFooter() }) {} }
    }.lanes(this.grid && !this.empty ? this.lanes : 1).cachedCount(4)
      .divider(this.grid ? undefined : { strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 62, endMargin: 8 })
      .padding({ left: 8, right: 8 }).contentEndOffset(76).height('100%').width('100%')
      .onAppear(() => {
        if (this.highlight) { this.reveal(); return }
        const y = this.restoreOffset
        if (y > 0) this.getUIContext().postFrameCallback({ onIdle: () => {}, onFrame: () => {
          if (this.current()) this.scroller.scrollTo({ xOffset: 0, yOffset: y, animation: false })
        } })
      })
      .onReachEnd(() => { if (this.current() && this.pageState === 'more') this.loadPage(true) })
    .onDidScroll(() => this.onOffset(Math.max(0, this.scroller.currentOffset().yOffset)))
      .onAreaChange((_old: Area, area: Area) => {
        const columns = Math.max(2, Math.min(8, Math.floor((Number(area.width) - 16) / 106)))
        if (this.lanes !== columns) this.lanes = columns
      })
  }
}
