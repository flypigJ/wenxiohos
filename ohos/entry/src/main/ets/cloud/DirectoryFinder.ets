import { copySelection } from './copy/CopyPolicy'
import { shareCopySelection } from './copy/ShareCopy'
import { pressLight } from '../core/TouchLight'
import { EmptyList } from '../core/Controls'
import { DirectoryHistory, DirectoryProgress, directoryTypes, matchesDirectory } from './DirectorySearchModel'
import { DirectorySearch } from './DirectorySearch'
import { DirectoryRows } from './DirectoryRows'
import { DriveFile } from './Files'
import { FileAction, fileMenuOptions, fileMenuPreview, fileSummary } from './FileControls'
import { FileGlyph } from './FileIcons'
import { ThumbnailSession } from './ThumbnailSession'
import { Personal } from './Personal'
import { ShareSession } from './ShareSession'

interface Hit {
  file: DriveFile
  path: DriveFile[]
  location: string
}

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
  close: () => void = () => {}
  choose: (action: string, path: DriveFile[], file: DriveFile) => void = () => {}
  onError: (error: Error) => void = () => {}
  @State private word: string = ''
  @State private type: string = '全部'
  @State private total: number = 0
  @State private running: boolean = false
  @State private status: string = ''
  @State private terms: string[] = []
  @State private remember: boolean = false
  private data: DirectoryRows<Hit> = new DirectoryRows<Hit>()
  private task?: DirectorySearch
  private previews?: ThumbnailSession
  private closed: boolean = false
  private scroller: ListScroller = new ListScroller()

  aboutToAppear(): void {
    if (this.platform === 'quark' || this.platform === 'uc') {
      this.previews = new ThumbnailSession(this.platform, !!this.session && !this.owner)
    }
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
    this.status = ''
    const rows: Hit[] = []
    for (const file of this.rows) {
      if (matchesDirectory(file, this.word, this.type)) rows.push({ file, path: this.path, location: '' })
    }
    this.data.replace(rows)
    this.total = rows.length
  }

  private display(progress: DirectoryProgress): void {
    const rows: Hit[] = []
    for (const group of progress.groups) {
      for (const file of group.files) rows.push({ file, path: group.path, location: group.relative })
    }
    this.data.replace(rows, true)
    this.total = rows.length
    this.status = (progress.partial ? '部分结果 · ' : '') + rows.length + ' 项 · ' + progress.directories + ' 个目录'
  }

  private async submit(): Promise<void> {
    if (this.running || this.closed || (!this.word.trim() && this.type === '全部')) return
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
      })
      if (this.task === task && task.valid()) this.display(result)
    } catch (err) {
      if (this.closed || this.task !== task) return
      this.filter()
      this.onError(err as Error)
    } finally {
      if (this.task === task) this.running = false
    }
  }

  private open(name: string, hit: Hit): void {
    if (this.closed || (this.task && !this.task.valid())) return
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
  private menu(hit: Hit) {
    Menu() {
      MenuItem({ content: '打开所在目录' }).onClick(() => this.open('定位', hit))
      if (!hit.file.space && !hit.file.downloadBlocked && (this.downloadable || !!hit.file.download ||
        this.platform === 'ilanzou' && hit.file.folder)) {
        MenuItem({ content: '下载' }).onClick(() => this.open('下载', hit))
        if (this.canCopy && (this.owner ? copySelection(hit.file, this.platform) : shareCopySelection(hit.file, this.platform))) {
          MenuItem({ content: '复制到' }).onClick(() => this.open('复制到', hit))
        }
      }
      if (!hit.file.space) {
        MenuItem({ content: '多选' }).onClick(() => this.open('多选', hit))
      }
      MenuItem({ content: '复制名称' }).onClick(() => this.open('复制名称', hit))
      MenuItem({ content: '详情' }).onClick(() => this.open('详情', hit))
    }
  }

  @Builder
  private result(hit: Hit) {
    Row({ space: 12 }) {
      FileGlyph({ name: hit.file.name, folder: hit.file.folder, extent: 38, thumbnail: hit.file.thumbnail ?? '',
        previews: this.previews })
      Column({ space: 3 }) {
        Text(hit.file.name).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(fileSummary(hit.file)).fontSize(12).fontColor($r('app.color.muted')).maxLines(1)
        if (hit.location) {
          Text(hit.location).fontSize(12).fontColor($r('app.color.link')).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).onClick(() => this.open('定位', hit))
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (hit.file.folder) {
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('app.color.files_chevron')])
      } else if (!hit.file.downloadBlocked && (this.downloadable || hit.file.download)) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.arrow_down_circle')).fontSize(22).fontColor([$r('app.color.link')])
        }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
          .accessibilityText('下载 ' + hit.file.name).onClick(() => this.open('下载', hit))
      }
    }.padding({ top: 9, bottom: 9, left: 16, right: 16 }).width('100%').constraintSize({ minHeight: 60 })
      .attributeModifier(pressLight).onClick(() => this.open('打开', hit))
      .bindContextMenu(this.menu(hit), ResponseType.LongPress,
        fileMenuOptions(() => { fileMenuPreview(hit.file, this.previews) }))
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        FileAction({ title: '取消', icon: $r('sys.symbol.xmark'), action: () => this.close() })
        Search({ placeholder: '搜索本目录', value: this.word }).height(40).layoutWeight(1).defaultFocus(true)
          .maxLength(120).backgroundColor($r('app.color.files_glass'))
          .onChange((v: string) => { this.word = v; this.filter() }).onSubmit(() => { this.submit() })
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.clock')).fontSize(22).fontColor([$r('app.color.ink')])
        }.attributeModifier(pressLight).width(40).height(40).backgroundColor($r('app.color.files_glass'))
          .accessibilityText('搜索记录').bindMenu(this.historyMenu())
      }.height(56).padding({ left: 16, right: 16 }).width('100%')
      Scroll() {
        Row({ space: 8 }) {
          ForEach(directoryTypes, (label: string) => {
            Button(label).attributeModifier(pressLight).fontSize(14).height(36)
              .fontColor(this.type === label ? Color.White : $r('app.color.ink'))
              .backgroundColor(this.type === label ? '#0A59F7' : $r('app.color.files_glass'))
              .accessibilitySelected(this.type === label).onClick(() => { this.type = label; this.filter() })
          })
        }.padding({ left: 16, right: 16 })
      }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%').height(48).align(Alignment.Start)
      if (!this.word && this.terms.length && !this.status) {
        Scroll() {
          Row({ space: 8 }) {
            ForEach(this.terms, (term: string) => {
              Button(term).fontSize(14).height(36).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft'))
                .constraintSize({ maxWidth: 200 }).attributeModifier(pressLight)
                .onClick(() => { this.word = term; this.filter() })
            })
          }.padding({ left: 16, right: 16 })
        }.height(44).scrollable(ScrollDirection.Horizontal).width('100%').align(Alignment.Start).scrollBar(BarState.Off)
      }
      if (this.word.trim() || this.type !== '全部') {
        Row({ space: 8 }) {
          if (this.running) { LoadingProgress().width(20).height(20) }
          Text(this.status || '本目录 ' + this.total + ' 项').fontColor($r('app.color.muted')).fontSize(13)
            .layoutWeight(1).maxLines(2)
          Button(this.running ? '停止搜索' : this.status ? '仅看本目录' : '搜索子目录')
            .attributeModifier(pressLight).height(36).fontSize(14).fontColor($r('app.color.link'))
            .backgroundColor(Color.Transparent).onClick(() => {
              if (this.running) { this.stop(); this.status = '已停止 · ' + this.total + ' 项' }
              else if (this.status) this.filter()
              else this.submit()
            })
        }.width('100%').padding({ left: 16, right: 8 }).height(44)
      }
      List({ scroller: this.scroller }) {
        if (!this.running && !this.total) {
          ListItem() { EmptyList({ label: '没有匹配的文件' }) }
        }
        LazyForEach(this.data, (hit: Hit) => {
          ListItem() { this.result(hit) }
        }, (_hit: Hit, index: number) => this.data.key(index))
      }.width('100%').layoutWeight(1).divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'),
        startMargin: 66, endMargin: 16 }).contentEndOffset(16)
    }.width('100%').height('100%')
  }
}
