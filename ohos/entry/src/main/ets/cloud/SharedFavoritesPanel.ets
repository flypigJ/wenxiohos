import { EmptyList } from '../core/Controls'
import { driveIcon } from '../core/DriveIcons'
import { pressLight, rowPress } from '../core/TouchLight'
import { DirectoryRows } from './DirectoryRows'
import { FileAction, FILE_MENU_WIDTH, fileCommandIcon, fileMenuOptions } from './FileControls'
import { FavoriteChange, FavoriteCollection, FavoriteEntry, FavoriteFolder, FavoriteSort, FileFavorite, FileFavorites } from './FileFavorites'
import { FileGlyph } from './FileIcons'
import { SavedFiles } from './SavedFiles'

@Component
export struct SharedFavoritesPanel {
  @Prop limit: number = 640
  close: () => void = () => {}
  use: (item: FavoriteEntry) => void = () => {}
  onBackReady: (back: () => boolean) => void = () => {}
  copyName: (name: string) => void = () => {}
  @State private query: string = ''
  @State private total: number = 0
  @State private hasItems: boolean = false
  @State private busy: boolean = true
  @State private failed: boolean = false
  @State private expired: boolean = false
  @State private source: number = 0
  @State private category: string | undefined = undefined
  @State private choosing: boolean = false
  @State private editing: string = ''
  @State private editorBrowsing: boolean = false
  @State private editorRows: FileFavorite[] = []
  @State private editorFolders: FavoriteFolder[] = []
  @State private editorSort: FavoriteSort = 'manual'
  private editor?: FavoriteCollection
  private editorBack?: () => boolean
  private items: FavoriteEntry[] = []
  private shown: FavoriteEntry[] = []
  private data: DirectoryRows<FavoriteEntry> = new DirectoryRows<FavoriteEntry>()
  private categories: DirectoryRows<string> = new DirectoryRows<string>()
  private active: boolean = false
  private revision: number = 0

  aboutToAppear(): void {
    this.active = true
    this.onBackReady(() => this.back())
    this.load()
  }

  aboutToDisappear(): void {
    this.active = false
    this.revision++
    this.query = ''
    this.clearEditor()
    this.clear()
  }

  private clear(): void {
    this.items = []
    this.shown = []
    this.data.replace([])
    this.categories.replace([])
    this.total = 0
    this.hasItems = false
  }

  private async load(): Promise<void> {
    if (!this.active) return
    const revision = ++this.revision
    this.busy = true
    this.failed = false
    try {
      let partial = false
      const rows = await FileFavorites.all(() => { partial = true })
      if (!this.active || revision !== this.revision) return
      if (partial && !rows.length) throw new Error('未能读取文件收藏')
      if (partial) this.getUIContext().getPromptAction().showToast({ message: '部分收藏无法读取，已保留原记录' })
      this.items = rows
      this.expired = partial
      this.filter()
    } catch {
      if (!this.active || revision !== this.revision) return
      this.clear()
      this.failed = true
    } finally {
      if (this.active && revision === this.revision) this.busy = false
    }
  }

  private filter(): void {
    const current = this.items.filter((item: FavoriteEntry) => item.valid())
    if (current.length !== this.items.length) this.expired = true
    this.items = current
    this.hasItems = current.length > 0
    const selected = current.filter((item: FavoriteEntry) =>
      !this.source || item.personal === (this.source === 1))
    const labels = new Set<string>()
    for (const item of selected) labels.add(item.category)
    if (this.category && !labels.has(this.category)) this.category = undefined
    labels.delete('')
    this.categories.replace(Array.from(labels).sort())
    const term = this.query.trim().toLowerCase()
    this.shown = selected.filter((item: FavoriteEntry) => {
      if (this.category !== undefined && item.category !== this.category) return false
      if (!term) return true
      return [item.name, item.note, item.label, item.platform, item.path, item.category || '未分类',
        item.personal ? '个人网盘' : '分享文件'].some((text: string) => text.toLowerCase().includes(term))
    })
    this.data.replace(this.shown)
    this.total = this.shown.length
  }

  private chooseSource(source: number): void {
    if (!this.active || this.busy || this.editing || this.choosing || this.source === source) return
    this.source = source
    this.category = undefined
    this.filter()
  }

  private chooseCategory(category?: string): void {
    if (!this.active || this.busy || !this.choosing) return
    this.choosing = false
    this.category = category
    this.filter()
  }

  // A menu or dialog can outlive its account or a reload with the same ID.
  private current(item: FavoriteEntry): boolean {
    if (!this.active || this.busy || this.choosing || this.editing || !this.shown.includes(item)) return false
    if (item.valid()) return true
    this.filter()
    this.getUIContext().getPromptAction().showToast({ message: '账号状态已变化，请刷新收藏' })
    return false
  }

  private async remove(item: FavoriteEntry): Promise<void> {
    if (!this.current(item)) return
    const revision = this.revision
    this.busy = true
    try {
      await item.remove()
    } catch {
      if (!this.active || this.revision !== revision) return
      this.busy = false
      if (this.current(item)) this.getUIContext().getPromptAction().showToast({ message: '未能取消收藏，请重试' })
      return
    }
    if (this.active && this.revision === revision) await this.load()
  }

  private confirmRemoval(item: FavoriteEntry): void {
    if (!this.current(item)) return
    this.getUIContext().showAlertDialog({
      title: '取消收藏“' + (item.note || item.name) + '”？',
      message: item.personal ? '仅移除这条收藏，网盘文件会保留。' : '仅移除这条收藏，原分享和网盘文件会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移除', fontColor: $r('app.color.danger'), action: () => { this.remove(item) } }
    })
  }

  private back(): boolean {
    if (!this.active) return false
    if (this.busy) return true
    if (this.choosing) {
      this.choosing = false
      this.filter()
      return true
    }
    if (!this.editing) return false
    if (!this.editorBack?.()) this.leaveEditor()
    return true
  }

  private clearEditor(): void {
    this.editor = undefined
    this.editorBack = undefined
    this.editorBrowsing = false
    this.editorRows = []
    this.editorFolders = []
    this.editorSort = 'manual'
    this.editing = ''
  }

  private leaveEditor(): void {
    if (!this.active || this.busy || !this.editor) return
    this.clearEditor()
    this.clear()
    this.load()
  }

  private showEditor(group: FavoriteCollection): void {
    this.editor = group
    this.editorRows = group.rows
    this.editorFolders = group.folders
    this.editorSort = group.order
  }

  private organize(item: FavoriteEntry): void {
    if (!this.current(item)) return
    this.revision++
    this.showEditor(item.organize())
    this.editorBrowsing = true
    this.editing = item.label + (item.personal ? ' · 个人网盘' : ' · 分享文件')
  }

  private bodyLimit(): number {
    // The header stays reachable while the list shrinks on rotation.
    return Math.max(80, this.limit - 48 - 8 - 8 - 16)
  }

  private browseEditor(round: number, browsing: boolean): void {
    if (this.active && this.editor && this.revision === round) this.editorBrowsing = browsing
  }

  private editorBounds(): ConstraintSizeOptions {
    if (!this.editorBrowsing) return { minHeight: 0 }
    // SavedFiles uses a weighted list only on its collection page. Give it
    // a finite viewport without imposing a height on its editor and pickers.
    const controls = 24 + 3 * 40 + 3 * 8
    const content = this.editorRows.length ? Math.min(this.editorRows.length * 68,
      Math.max(68, this.limit - controls)) : 160
    return { minHeight: controls + content, maxHeight: controls + content }
  }

  private currentEditor(round: number): boolean {
    if (!this.active || this.busy || this.revision !== round || !this.editor) return false
    if (this.editor.valid()) return true
    this.leaveEditor()
    this.getUIContext().getPromptAction().showToast({ message: '账号状态已变化，请重新选择' })
    return false
  }

  private async update(round: number, operation: FavoriteChange): Promise<boolean> {
    const editor = this.editor
    if (!editor || !this.currentEditor(round)) return false
    this.busy = true
    try {
      const next = await editor.change(operation)
      if (!this.active || this.editor !== editor || this.revision !== round || !next.valid()) return false
      this.showEditor(next)
      return true
    } catch (err) {
      if (!this.active || this.revision !== round || this.editor !== editor) return false
      const detail = (err as Error).message
      const message = /^(已有同名分类|分类名称需|最多可新建|备注最多)/.test(detail) ? detail : '收藏已变化，请重新选择'
      this.getUIContext().getPromptAction().showToast({ message })
      if (message !== detail) {
        this.busy = false
        this.leaveEditor()
      }
      return false
    } finally {
      if (this.active && this.revision === round) {
        this.busy = false
        if (!this.editor?.valid()) this.leaveEditor()
      }
    }
  }

  private locate(round: number, id: string, copy: boolean): void {
    if (!this.currentEditor(round)) return
    const item = this.editor?.items.find((entry: FavoriteEntry) => entry.id === id)
    if (!item || !item.valid()) return
    if (copy) this.copyName(item.note || item.name)
    else this.use(item)
  }

  @Builder
  private organizer(round: number) {
    Scroll() {
      Column() {
        SavedFiles({ rows: $editorRows, folders: $editorFolders, order: $editorSort, drive: this.editing,
          close: () => { if (this.revision === round) this.leaveEditor() },
          onBrowse: (large: boolean) => this.browseEditor(round, large),
          onBackReady: (back: () => boolean) => { if (this.revision === round) this.editorBack = back },
          locate: (id: string) => this.locate(round, id, false),
          copyName: (id: string) => this.locate(round, id, true),
          change: (operation: FavoriteChange) => this.update(round, operation) })
      }.width('100%').constraintSize(this.editorBounds())
    }.width('100%').constraintSize({ maxHeight: this.limit }).align(Alignment.TopStart)
  }

  @Builder
  private menu(item: FavoriteEntry) {
    Menu() {
      MenuItem({ content: item.personal ? '整理此网盘收藏' : '整理此分享收藏',
        symbolEndIcon: fileCommandIcon('编辑', $r('sys.symbol.square_and_pencil')) })
        .onClick(() => this.organize(item))
      MenuItem({ content: '取消收藏', symbolEndIcon: fileCommandIcon('取消收藏', $r('sys.symbol.star')) })
        .onClick(() => this.confirmRemoval(item))
    }.width(FILE_MENU_WIDTH)
  }

  @Builder
  private entry(item: FavoriteEntry) {
    Row({ space: 12 }) {
      FileGlyph({ name: item.name, folder: item.folder, extent: 40 })
      Column({ space: 3 }) {
        Row({ space: 5 }) {
          if (item.pinned) {
            SymbolGlyph($r('sys.symbol.pin_fill')).fontSize(14).fontColor([$r('app.color.link')]).accessibilityText('已置顶')
          }
          Text(item.note || item.name).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
            .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
        }
        Row({ space: 5 }) {
          Image(driveIcon(item.platform)).width(16).height(16).objectFit(ImageFit.Contain).borderRadius(4)
            .draggable(false).accessibilityLevel('no')
          Text(item.label + (item.personal ? ' · 个人' : ' · 分享') + (item.category ? ' · ' + item.category : '') +
            (item.path ? ' / ' + item.path : '') + (item.note ? ' / ' + item.name : ''))
            .fontSize(13).fontColor($r('app.color.muted')).layoutWeight(1).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
        }.width('100%')
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
    }.layoutWeight(1).constraintSize({ minHeight: 68 }).padding({ top: 8, bottom: 8 })
    .borderRadius(14).attributeModifier(rowPress).accessibilityGroup(true)
    .accessibilityDescription('点按打开，长按可整理或取消收藏')
    .onClick(() => { if (this.current(item)) this.use(item) })
    .bindContextMenu(this.menu(item), ResponseType.LongPress, fileMenuOptions())
  }

  private categoryLabel(name?: string): string {
    if (name === undefined) return '全部分类'
    return !name ? '未分类' : name === '全部分类' || name === '未分类' ? '「' + name + '」' : name
  }

  @Builder
  private categoryRow(name?: string) {
    Row({ space: 12 }) {
      SymbolGlyph($r('sys.symbol.folder')).fontSize(22).fontColor([$r('app.color.link')])
      Text(this.categoryLabel(name)).fontSize(16).fontColor($r('app.color.ink')).layoutWeight(1)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.category === name) {
        SymbolGlyph($r('sys.symbol.checkmark')).fontSize(18).fontColor([$r('app.color.link')])
      }
    }.width('100%').constraintSize({ minHeight: 52 }).borderRadius(12).attributeModifier(rowPress)
      .accessibilityGroup(true).onClick(() => this.chooseCategory(name))
  }

  @Builder
  private sources() {
    Menu() {
      MenuItem({ content: '全部来源' }).onClick(() => this.chooseSource(0))
      MenuItem({ content: '个人网盘' }).onClick(() => this.chooseSource(1))
      MenuItem({ content: '分享文件' }).onClick(() => this.chooseSource(2))
    }
  }

  @Builder
  private tools() {
    Search({ value: this.query, placeholder: '搜索名称、目录、网盘或分类' }).height(40).maxLength(120)
      .enabled(!this.busy).onChange((value: string) => { this.query = value; this.filter() })
    Row({ space: 8 }) {
      Button() {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.folder')).fontSize(18).fontColor([$r('app.color.link')])
          Text(this.categoryLabel(this.category)).fontSize(14).fontColor($r('app.color.link'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('app.color.link')])
        }
      }.attributeModifier(pressLight).height(40).backgroundColor($r('app.color.surface')).flexShrink(1)
        .accessibilityText('筛选分类 ' + this.categoryLabel(this.category))
        .onClick(() => { this.filter(); this.choosing = this.hasItems })
      Blank()
      Button() {
        Row({ space: 6 }) {
          Text(this.source === 1 ? '个人网盘' : this.source === 2 ? '分享文件' : '全部来源')
            .fontSize(14).fontColor($r('app.color.ink'))
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('app.color.ink')])
        }
      }.attributeModifier(pressLight).height(40).backgroundColor(Color.Transparent).bindMenu(this.sources())
    }.enabled(!this.busy).width('100%')
  }

  @Builder
  private catalog() {
    Column({ space: 8 }) {
      if (this.busy && !this.hasItems) {
        LoadingProgress().width(32).height(32).accessibilityText('正在读取收藏')
      } else if (this.failed) {
        EmptyList({ glyph: $r('sys.symbol.star'), label: '未能读取文件收藏' })
        Button('重试').attributeModifier(pressLight).height(44).width('100%').onClick(() => { this.load() })
      } else if (!this.hasItems) {
        EmptyList({ glyph: $r('sys.symbol.star'),
          label: this.expired ? '账号状态已变化，请重新登录后刷新' : '暂无文件收藏' })
        if (this.expired) {
          Button('刷新').attributeModifier(pressLight).height(44).width('100%').onClick(() => { this.load() })
        }
      } else {
        this.tools()
        if (!this.total) {
          EmptyList({ glyph: $r('sys.symbol.star'), label: '未找到相关收藏' })
        } else {
          List() {
            LazyForEach(this.data, (item: FavoriteEntry, index: number) => {
              ListItem() {
                Row({ space: 6 }) {
                  this.entry(item)
                  Button({ type: ButtonType.Circle }) {
                    SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(21).fontColor([$r('app.color.muted')])
                  }.attributeModifier(pressLight).width(40).height(40).padding(0).backgroundColor(Color.Transparent)
                    .accessibilityText((item.note || item.name) + '的收藏操作').bindMenu(this.menu(item))
                }.width('100%')
              }
            }, (_item: FavoriteEntry, index: number) => this.data.key(index))
          }.width('100%').constraintSize({ maxHeight: Math.max(68, this.bodyLimit() - 2 * 40 - 2 * 8) })
            .enabled(!this.busy)
            .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
            .divider({ strokeWidth: 0.5, startMargin: 52, endMargin: 8, color: $r('app.color.files_divider') })
        }
      }
    }.width('100%')
  }

  @Builder
  private overview() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        if (this.choosing) {
          FileAction({ title: '返回', icon: $r('sys.symbol.chevron_left'), action: () => { this.back() } })
        }
        Text(this.choosing ? '收藏分类' : '文件收藏').fontSize(20).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.ink')).layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (!this.choosing && this.expired && this.hasItems && !this.busy) {
          FileAction({ title: '刷新收藏', icon: $r('sys.symbol.arrow_clockwise'), action: () => { this.load() } })
        }
        FileAction({ title: '关闭文件收藏', icon: $r('sys.symbol.xmark'),
          action: () => { this.active = false; this.close() } })
      }.width('100%').height(48)
      if (this.choosing) {
        List() {
          ListItem() { this.categoryRow() }
          ListItem() { this.categoryRow('') }
          LazyForEach(this.categories, (name: string) => {
            ListItem() { this.categoryRow(name) }
          }, (_name: string, index: number) => this.categories.key(index))
        }.constraintSize({ maxHeight: this.bodyLimit() }).width('100%')
          .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
          .divider({ strokeWidth: 0.5, startMargin: 34, endMargin: 8, color: $r('app.color.files_divider') })
      } else {
        Scroll() {
          this.catalog()
        }.width('100%').constraintSize({ maxHeight: this.bodyLimit() }).align(Alignment.TopStart)
      }
    }.width('100%').padding({ left: 20, right: 16, top: 8, bottom: 16 })
  }

  build() {
    if (this.editing) {
      this.organizer(this.revision)
    } else {
      this.overview()
    }
  }
}
