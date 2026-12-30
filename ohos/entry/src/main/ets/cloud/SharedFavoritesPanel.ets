import { EmptyList } from '../core/Controls'
import { driveIcon } from '../core/DriveIcons'
import { pressLight } from '../core/TouchLight'
import { DirectoryRows } from './DirectoryRows'
import { FileAction, fileCommandIcon } from './FileControls'
import { FileFavorites, SharedFavorite } from './FileFavorites'
import { FileGlyph } from './FileIcons'

@Component
export struct SharedFavoritesPanel {
  close: () => void = () => {}
  use: (item: SharedFavorite) => void = () => {}
  @State private query: string = ''
  @State private total: number = 0
  @State private hasItems: boolean = false
  @State private busy: boolean = true
  @State private failed: boolean = false
  @State private expired: boolean = false
  private items: SharedFavorite[] = []
  private data: DirectoryRows<SharedFavorite> = new DirectoryRows<SharedFavorite>()
  private active: boolean = false
  private revision: number = 0

  aboutToAppear(): void {
    this.active = true
    this.load()
  }

  aboutToDisappear(): void {
    this.active = false
    this.revision++
    this.query = ''
    this.clear()
  }

  private clear(): void {
    this.items = []
    this.data.replace([])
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
      const rows = await FileFavorites.shared(() => { partial = true })
      if (!this.active || revision !== this.revision) return
      if (partial && !rows.length) throw new Error('未能读取分享文件收藏')
      if (partial) this.getUIContext().getPromptAction().showToast({ message: '部分分享收藏无法读取，已保留原记录' })
      this.items = rows
      this.expired = false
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
    const current = this.items.filter((item: SharedFavorite) => item.valid())
    if (current.length !== this.items.length) this.expired = true
    this.items = current
    this.hasItems = current.length > 0
    const term = this.query.trim().toLowerCase()
    const rows = term ? current.filter((item: SharedFavorite) =>
      [item.name, item.note, item.label, item.path].some((text: string) => text.toLowerCase().includes(term))) : current
    this.data.replace(rows)
    this.total = rows.length
  }

  // A menu or dialog can outlive its account or a reload with the same ID.
  private current(item: SharedFavorite): boolean {
    if (!this.active || this.busy || !this.items.includes(item)) return false
    if (item.valid()) return true
    this.filter()
    this.getUIContext().getPromptAction().showToast({ message: '账号状态已变化，请刷新收藏' })
    return false
  }

  private async remove(item: SharedFavorite): Promise<void> {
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

  private confirmRemoval(item: SharedFavorite): void {
    if (!this.current(item)) return
    this.getUIContext().showAlertDialog({
      title: '取消收藏“' + (item.note || item.name) + '”？',
      message: '仅移除这条收藏，原分享和网盘文件会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移除', fontColor: $r('app.color.danger'), action: () => { this.remove(item) } }
    })
  }

  @Builder
  private menu(item: SharedFavorite) {
    Menu() {
      MenuItem({ content: '取消收藏', symbolEndIcon: fileCommandIcon('取消收藏', $r('sys.symbol.star')) })
        .onClick(() => this.confirmRemoval(item))
    }
  }

  @Builder
  private entry(item: SharedFavorite) {
    Row({ space: 12 }) {
      FileGlyph({ name: item.name, folder: item.folder, extent: 40 })
      Column({ space: 3 }) {
        Text(item.note || item.name).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
        Row({ space: 5 }) {
          Image(driveIcon(item.platform)).width(16).height(16).objectFit(ImageFit.Contain).borderRadius(4)
            .draggable(false).accessibilityLevel('no')
          Text(item.label + (item.path ? ' / ' + item.path : '') + (item.note ? ' / ' + item.name : ''))
            .fontSize(13).fontColor($r('app.color.muted')).layoutWeight(1).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
        }.width('100%')
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (item.folder) {
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('app.color.files_chevron')])
          .accessibilityLevel('no')
      }
    }.width('100%').constraintSize({ minHeight: 68 }).padding({ top: 8, bottom: 8, right: 8 })
    .borderRadius(14).attributeModifier(pressLight).accessibilityGroup(true)
    .accessibilityDescription('点按打开，长按可取消收藏')
    .onClick(() => { if (this.current(item)) this.use(item) })
    .bindContextMenu(this.menu(item), ResponseType.LongPress,
      { preview: MenuPreviewMode.IMAGE, hapticFeedbackMode: HapticFeedbackMode.AUTO })
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text('分享文件收藏').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
        if (this.expired && this.hasItems && !this.busy) {
          FileAction({ title: '刷新收藏', icon: $r('sys.symbol.arrow_clockwise'), action: () => { this.load() } })
        }
        FileAction({ title: '关闭分享文件收藏', icon: $r('sys.symbol.xmark'),
          action: () => { this.active = false; this.close() } })
      }.width('100%').height(48)
      if (this.busy && !this.hasItems) {
        LoadingProgress().width(32).height(32).accessibilityText('正在读取收藏')
      } else if (this.failed) {
        EmptyList({ glyph: $r('sys.symbol.star'), label: '未能读取分享文件收藏' })
        Button('重试').attributeModifier(pressLight).onClick(() => { this.load() })
      } else if (!this.hasItems) {
        EmptyList({ glyph: $r('sys.symbol.star'),
          label: this.expired ? '账号状态已变化，请重新登录后刷新' : '暂无分享文件收藏' })
        if (this.expired) {
          Button('刷新').attributeModifier(pressLight).onClick(() => { this.load() })
        }
      } else {
        Search({ value: this.query, placeholder: '搜索名称、备注、网盘或路径' }).height(40).maxLength(120)
          .enabled(!this.busy).onChange((value: string) => { this.query = value; this.filter() })
        if (!this.total) {
          EmptyList({ glyph: $r('sys.symbol.star'), label: '未找到相关收藏' })
        } else {
          List() {
            LazyForEach(this.data, (item: SharedFavorite, index: number) => {
              ListItem() { this.entry(item) }
            }, (_item: SharedFavorite, index: number) => this.data.key(index))
          }.layoutWeight(1).width('100%').enabled(!this.busy)
          .divider({ strokeWidth: 0.5, startMargin: 52, endMargin: 8, color: $r('app.color.files_divider') })
        }
      }
    }.width('100%').height('100%').padding({ left: 20, right: 16, top: 8, bottom: 16 })
  }
}
