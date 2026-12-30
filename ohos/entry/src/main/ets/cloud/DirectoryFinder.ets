import { copySelection } from './copy/CopyPolicy'
import { shareCopySelection } from './copy/ShareCopy'
import { touchFeedback } from '../core/Feedback'
import { pressLight } from '../core/TouchLight'
import { EmptyList } from '../core/Controls'
import { DirectoryGroup, DirectoryHistory, DirectoryHit, DirectoryProgress, directorySelection, directoryTypes, matchesDirectory } from './DirectorySearchModel'
import { DirectorySearch } from './DirectorySearch'
import { DirectoryRows } from './DirectoryRows'
import { DriveFile } from './Files'
import { FileAction, fileMenuOptions, fileMenuPreview, fileSummary } from './FileControls'
import { FileGlyph } from './FileIcons'
import { ThumbnailSession } from './ThumbnailSession'
import { Personal } from './Personal'
import { ShareSession } from './ShareSession'

@Component
export struct DirectoryFinder {
  platform: string = ''
  owner?: Personal
  session?: ShareSession
  path: DriveFile[] = []
  rows: DriveFile[] = []
  recent: DirectoryHistory = new DirectoryHistory()
  downloadable: boolean = false
  canCopy: boolean = false
  favoriteAction: (path: DriveFile[], file: DriveFile) => string = () => ''
  close: () => void = () => {}
  choose: (action: string, path: DriveFile[], file: DriveFile) => void = () => {}
  batch: (action: string, groups: DirectoryGroup[]) => void = () => {}
  onBackReady: (handler: () => boolean) => void = () => {}
  onError: (error: Error) => void = () => {}
  @State private everywhere: boolean = true
  @State private picking: boolean = false
  @State private chosen: number[] = []
  private selectable: number[] = []
  @State private word: string = ''
  @State private type: string = '全部'
  @State private total: number = 0
  @State private running: boolean = false
  @State private status: string = ''
  @State private terms: string[] = []
  @State private remember: boolean = false
  private data: DirectoryRows<DirectoryHit> = new DirectoryRows<DirectoryHit>()
  private task?: DirectorySearch
  private previews?: ThumbnailSession
  private closed: boolean = false
  private scroller: ListScroller = new ListScroller()

  aboutToAppear(): void {
    if (this.platform === 'quark' || this.platform === 'uc') {
      this.previews = new ThumbnailSession(this.platform, !!this.session && !this.owner)
    }
    this.onBackReady(() => this.endSelection())
    this.remember = this.recent.isEnabled()
    this.terms = this.recent.list()
    this.filter()
  }

  aboutToDisappear(): void {
    this.closed = true
    this.previews?.close()
    this.stop()
  }

  private stop(): void {
    this.task?.cancel()
    this.task = undefined
    this.running = false
  }

  private filter(): void {
    this.stop()
    this.endSelection()
    this.status = ''
    const rows: DirectoryHit[] = []
    for (const file of this.rows) {
      if (matchesDirectory(file, this.word, this.type)) rows.push({ file, path: this.path, location: '' })
    }
    this.data.replace(rows)
    this.total = rows.length
  }

  private display(progress: DirectoryProgress): void {
    const rows: DirectoryHit[] = []
    for (const group of progress.groups) {
      for (const file of group.files) rows.push({ file, path: group.path, location: group.relative })
    }
    this.data.replace(rows, true)
    this.total = rows.length
    this.status = (progress.partial ? '部分结果 · ' : '') + rows.length + ' 项 · ' + progress.directories + ' 个目录'
  }

  private async submit(): Promise<void> {
    if (this.running || this.closed || this.picking || (!this.word.trim() && this.type === '全部')) return
    this.stop()
    this.recent.add(this.word)
    this.terms = this.recent.list()
    const task = new DirectorySearch(this.platform, this.owner, this.session)
    this.task = task
    this.running = true
    this.data.replace([])
    this.total = 0
    this.status = '正在搜索'
    this.getUIContext().getFocusController().clearFocus()
    try {
      const result = await task.start(this.path, this.rows, this.word, this.type, (progress: DirectoryProgress) => {
        if (this.task === task && task.valid()) this.display(progress)
      }, this.everywhere)
      if (this.task === task && task.valid()) this.display(result)
    } catch (err) {
      if (this.closed || this.task !== task) return
      this.filter()
      this.onError(err as Error)
    } finally {
      if (this.task === task) this.running = false
    }
  }

  private eligible(hit: DirectoryHit): boolean {
    const file = hit.file
    return !file.space && !file.downloadBlocked &&
      (this.downloadable || !!file.download || this.platform === 'ilanzou' && file.folder)
  }

  private endSelection(): boolean {
    if (!this.picking || this.closed) return false
    this.picking = false
    this.chosen = []
    this.selectable = []
    return true
  }

  private begin(index: number = -1): void {
    if (this.closed || (this.task && !this.task.valid())) return
    const available: number[] = []
    for (let i = 0; i < this.data.totalCount(); i++) {
      if (this.eligible(this.data.getData(i))) available.push(i)
    }
    if (!available.length || index >= 0 && !available.includes(index)) {
      this.onError(new Error('没有可下载或复制的文件'))
      return
    }
    const active = this.running
    this.stop()
    if (active) this.status = '已停止 · ' + this.total + ' 项'
    touchFeedback()
    this.getUIContext().getFocusController().clearFocus()
    this.selectable = available
    this.chosen = index >= 0 ? [index] : []
    this.picking = true
  }

  private toggle(index: number): void {
    if (!this.picking || !this.selectable.includes(index)) return
    this.chosen = this.chosen.includes(index) ?
      this.chosen.filter((value: number) => value !== index) : this.chosen.concat([index])
  }

  private apply(name: string): void {
    if (!this.picking || !this.chosen.length || this.closed) return
    try {
      const hits = this.chosen.map((i: number) => this.data.getData(i))
      this.batch(name, directorySelection(hits))
    } catch (err) { this.onError(err as Error) }
  }

  private open(name: string, hit: DirectoryHit): void {
    if (this.closed || this.picking || (this.task && !this.task.valid())) return
    if (name === '复制名称') { this.choose(name, hit.path, hit.file); return }
    this.stop()
    this.choose(name, hit.path, hit.file)
  }

  @Builder
  private historyMenu() {
    Menu() {
      MenuItem({ content: this.remember ? '停用本次搜索记录' : '记住本次搜索' }).onClick(() => {
        this.remember = !this.remember
        this.recent.setEnabled(this.remember)
        this.terms = this.recent.list()
      })
      if (this.terms.length) {
        MenuItem({ content: '清空记录' }).onClick(() => { this.recent.clear(); this.terms = [] })
      }
    }
  }

  @Builder
  private menu(hit: DirectoryHit, index: number) {
    Menu() {
      MenuItem({ content: '打开所在目录' }).onClick(() => this.open('定位', hit))
      if (this.favoriteAction(hit.path, hit.file) === '收藏') {
        MenuItem({ content: '收藏' }).onClick(() => this.open('收藏', hit))
      } else if (this.favoriteAction(hit.path, hit.file) === '取消收藏') {
        MenuItem({ content: '取消收藏' }).onClick(() => this.open('取消收藏', hit))
      }
      if (this.eligible(hit)) {
        MenuItem({ content: '下载' }).onClick(() => this.open('下载', hit))
        if (this.canCopy && (this.owner ? copySelection(hit.file, this.platform) : shareCopySelection(hit.file, this.platform))) {
          MenuItem({ content: '复制到' }).onClick(() => this.open('复制到', hit))
        }
        MenuItem({ content: '多选' }).onClick(() => this.begin(index))
      }
      MenuItem({ content: '复制名称' }).onClick(() => this.open('复制名称', hit))
      MenuItem({ content: '详情' }).onClick(() => this.open('详情', hit))
    }
  }

  @Builder
  private result(hit: DirectoryHit, index: number) {
    Row({ space: 12 }) {
      FileGlyph({ name: hit.file.name, folder: hit.file.folder, extent: 38, thumbnail: hit.file.thumbnail ?? '',
        previews: this.previews })
      Column({ space: 3 }) {
        Text(hit.file.name).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(fileSummary(hit.file)).fontSize(12).fontColor($r('app.color.muted')).maxLines(1)
        if (hit.location) {
          Text(hit.location).fontSize(12).fontColor($r('app.color.link')).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => this.picking ? this.toggle(index) : this.open('定位', hit))
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (this.picking) {
        Checkbox().width(20).height(20).margin({ left: 8, right: 8 }).select(this.chosen.includes(index))
          .enabled(this.eligible(hit)).hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
      } else if (hit.file.folder) {
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('app.color.files_chevron')])
      } else if (!hit.file.downloadBlocked && (this.downloadable || hit.file.download)) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.arrow_down_circle')).fontSize(22).fontColor([$r('app.color.link')])
        }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
          .accessibilityText('下载 ' + hit.file.name).onClick(() => this.open('下载', hit))
      }
    }.padding({ top: 9, bottom: 9, left: 16, right: 16 }).width('100%').constraintSize({ minHeight: 60 })
      .attributeModifier(pressLight).accessibilityChecked(this.picking ? this.chosen.includes(index) : undefined)
      .onClick(() => this.picking ? this.toggle(index) : this.open('打开', hit))
      .bindContextMenu(this.menu(hit, index), ResponseType.LongPress,
        fileMenuOptions(() => { fileMenuPreview(hit.file, this.previews) }))
  }

  @Builder
  private scopeMenu() {
    Menu() {
      MenuItem({ content: '全部文件' }).onClick(() => this.scope(true))
      MenuItem({ content: '当前文件夹' }).onClick(() => this.scope(false))
    }
  }

  private scope(all: boolean): void {
    if (this.everywhere === all) return
    this.everywhere = all
    this.filter()
    this.submit()
  }

  @Builder
  private selectionHeader() {
    Row({ space: 10 }) {
      FileAction({ title: '取消多选', icon: $r('sys.symbol.xmark'), action: () => { this.endSelection() } })
      Text('已选择 ' + this.chosen.length + ' 项').layoutWeight(1).fontSize(18).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.ink')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      FileAction({ title: this.chosen.length === this.selectable.length ? '取消全选' : '全选', pill: true,
        action: () => { this.chosen = this.chosen.length === this.selectable.length ? [] : this.selectable.slice() } })
    }.height(56).padding({ left: 16, right: 16 }).width('100%')
  }

  @Builder
  private searchHeader() {
    Row({ space: 8 }) {
      FileAction({ title: '取消', icon: $r('sys.symbol.xmark'), action: () => this.close() })
      Search({ placeholder: this.everywhere ? '搜索全部文件' : '搜索当前文件夹', value: this.word }).height(40).layoutWeight(1).defaultFocus(true)
        .maxLength(120).backgroundColor($r('app.color.files_glass'))
        .onChange((v: string) => { this.word = v; this.filter() }).onSubmit(() => { this.submit() })
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.clock')).fontSize(22).fontColor([$r('app.color.ink')])
      }.attributeModifier(pressLight).width(40).height(40).backgroundColor($r('app.color.files_glass'))
        .accessibilityText('搜索记录').bindMenu(this.historyMenu())
    }.height(56).padding({ left: 16, right: 16 }).width('100%')
    Scroll() {
      Row({ space: 8 }) {
        if (this.path.length) {
          Button() {
            Row({ space: 4 }) {
              Text(this.everywhere ? '全部文件' : '当前文件夹').fontSize(14).fontColor($r('app.color.ink'))
              SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('app.color.ink')])
            }
          }.attributeModifier(pressLight).height(36).padding({ left: 12, right: 12 })
            .backgroundColor($r('app.color.files_glass')).bindMenu(this.scopeMenu())
        }
        ForEach(directoryTypes, (label: string) => {
          Button(label).attributeModifier(pressLight).fontSize(14).height(36)
            .fontColor(this.type === label ? Color.White : $r('app.color.ink'))
            .backgroundColor(this.type === label ? '#0A59F7' : $r('app.color.files_glass'))
            .accessibilitySelected(this.type === label).onClick(() => { this.type = label; this.filter(); this.submit() })
        })
      }.padding({ left: 16, right: 16 })
    }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%').height(48).align(Alignment.Start)
    if (!this.word && this.terms.length && !this.status) {
      Scroll() {
        Row({ space: 8 }) {
          ForEach(this.terms, (term: string) => {
            Button(term).fontSize(14).height(36).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft'))
              .constraintSize({ maxWidth: 200 }).attributeModifier(pressLight)
              .onClick(() => { this.word = term; this.filter(); this.submit() })
          })
        }.padding({ left: 16, right: 16 })
      }.height(44).scrollable(ScrollDirection.Horizontal).width('100%').align(Alignment.Start).scrollBar(BarState.Off)
    }
    if (this.word.trim() || this.type !== '全部') {
      Row({ space: 8 }) {
        if (this.running) { LoadingProgress().width(20).height(20) }
        Text(this.status || '本目录 ' + this.total + ' 项').fontColor($r('app.color.muted')).fontSize(13)
          .layoutWeight(1).maxLines(2)
        if (this.total) {
          FileAction({ title: '多选', icon: $r('sys.symbol.checkmark_circle'), action: () => this.begin() })
        }
        Button(this.running ? '停止搜索' : this.status ? '仅看本目录' : this.everywhere ? '搜索全部' : '搜索子目录')
          .attributeModifier(pressLight).height(36).fontSize(14).fontColor($r('app.color.link'))
          .backgroundColor(Color.Transparent).onClick(() => {
            if (this.running) { this.stop(); this.status = '已停止 · ' + this.total + ' 项' }
            else if (this.status) this.filter()
            else this.submit()
          })
      }.width('100%').padding({ left: 16, right: 8 }).height(44)
    }
  }

  build() {
    Column() {
      if (this.picking) { this.selectionHeader() }
      else { this.searchHeader() }
      List({ scroller: this.scroller }) {
        if (!this.running && !this.total) {
          ListItem() { EmptyList({ label: '没有匹配的文件' }) }
        }
        LazyForEach(this.data, (hit: DirectoryHit, index: number) => {
          ListItem() { this.result(hit, index) }
        }, (_hit: DirectoryHit, index: number) => this.data.key(index))
      }.width('100%').layoutWeight(1).divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'),
        startMargin: 66, endMargin: 16 }).contentEndOffset(16)
      if (this.picking) {
        Row({ space: 32 }) {
          FileAction({ title: '下载', icon: $r('sys.symbol.arrow_down_circle'), active: !!this.chosen.length,
            action: () => this.apply('下载') })
          if (this.canCopy) {
            FileAction({ title: '复制到', icon: $r('sys.symbol.plus_square_on_square'), active: !!this.chosen.length,
              action: () => this.apply('复制到') })
          }
        }.width('100%').height(64).justifyContent(FlexAlign.Center)
      }
    }.width('100%').height('100%')
  }
}
