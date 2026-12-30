import { pressLight, rowPress } from '../core/TouchLight'
import { EmptyList } from '../core/Controls'
import { FileAction, FILE_MENU_WIDTH, fileCommandIcon, fileMenuOptions } from './FileControls'
import { DriveFile } from './Files'
import { FavoriteChange, FavoriteFolder, FavoriteSort, FileFavorite, moveFavorite, visibleFavorites } from './FileFavorites'
import { FileGlyph } from './FileIcons'

@Component
export struct SavedFiles {
  @Link rows: FileFavorite[]
  @Link folders: FavoriteFolder[]
  @Link order: FavoriteSort
  drive: string = ''
  adding: string = ''
  close: () => void = () => {}
  onBrowse: (large: boolean) => void = () => {}
  onBackReady: (back: () => boolean) => void = () => {}
  locate: (id: string) => void = () => {}
  copyName: (id: string) => void = () => {}
  change: (operation: FavoriteChange) => Promise<boolean> = async () => false
  @State private page: string = 'list'
  @State private filter: string = '*'
  @State private organizing: boolean = false
  @State private moving: FileFavorite[] = []
  @State private editing: string = ''
  @State private draft: string = ''
  @State private destination: string = ''
  @State private folderId: string = ''
  @State private folderDraft: string = ''
  private previousPage: string = ''
  @State private busy: boolean = false
  @State private query: string = ''
  private disposed: boolean = false

  aboutToAppear(): void {
    if (this.adding) this.page = 'edit'
    this.onBackReady(() => this.back())
  }

  aboutToDisappear(): void { this.disposed = true }

  private showPage(page: string): void {
    if (this.disposed || this.busy) return
    this.page = page
    this.onBrowse(page === 'list')
  }

  private back(): boolean {
    if (this.disposed) return false
    if (this.busy) return true
    if (this.page === 'folder') this.showPage(this.previousPage)
    else if (this.page === 'choose') this.showPage('edit')
    else if (this.page === 'edit' && this.adding) return false
    else if (this.page !== 'list') this.showPage('list')
    else if (this.organizing) this.organizing = false
    else return false
    return true
  }

  private title(): string {
    if (this.page === 'folder') return this.folderId ? '重命名分类' : '新建分类'
    if (this.page === 'folders') return '收藏分类'
    if (this.page === 'move') return '移动到分类'
    if (this.page === 'choose') return '选择分类'
    if (this.page === 'edit') return this.adding ? '添加收藏' : '编辑收藏'
    return this.organizing ? '拖动排序' : '文件收藏'
  }

  private category(id: string): string {
    if (id === '*') return '全部'
    if (!id) return '未分类'
    return this.folders.find((folder: FavoriteFolder) => folder.id === id)?.name ?? '分类已删除'
  }

  private sortLabel(sort: FavoriteSort): string {
    if (sort === 'recent') return '最近使用'
    if (sort === 'newest') return '最近收藏'
    return sort === 'name' ? '名称排序' : '手动排序'
  }

  private path(item: FileFavorite): string {
    const prefix = item.folderId && this.filter === '*' ? this.category(item.folderId) + '  ' : ''
    return prefix + this.drive + item.path.map((f: DriveFile) => ' / ' + f.name).join('')
  }

  private matches(): FileFavorite[] {
    return this.moving.length ? this.moving : visibleFavorites(this.rows, this.folders, this.filter, this.query, this.drive)
  }

  private async update(operation: FavoriteChange): Promise<boolean> {
    if (this.busy || this.disposed) return false
    this.busy = true
    try {
      return await this.change(operation) && !this.disposed
    } finally {
      if (!this.disposed) this.busy = false
    }
  }

  private async reorder(from: number, to: number): Promise<void> {
    if (!this.organizing || this.busy || this.disposed || this.page !== 'list') return
    const rows = this.matches()
    const next = moveFavorite(rows, from, to)
    // ForEach expects the new order synchronously. Release the projection
    // after the account-scoped write to show either its result or the old order.
    this.moving = next
    try {
      if (next.some((row: FileFavorite, index: number) => rows[index].id !== row.id)) {
        await this.update({ kind: 'reorder', ids: next.map((row: FileFavorite) => row.id) })
      }
    } finally { if (!this.disposed) this.moving = [] }
  }

  private edit(item: FileFavorite, move: boolean = false): void {
    this.draft = item.note
    this.editing = item.id
    this.destination = item.folderId ?? ''
    this.showPage(move ? 'move' : 'edit')
  }

  private editFolder(folder?: FavoriteFolder): void {
    this.folderDraft = folder?.name ?? ''
    this.folderId = folder?.id ?? ''
    this.previousPage = this.page
    this.showPage('folder')
  }

  private async selectFolder(id: string): Promise<void> {
    if (this.busy || this.disposed) return
    if (this.page === 'choose') {
      this.destination = id
      this.showPage('edit')
    } else if (this.page === 'move') {
      if (await this.update({ kind: 'edit', id: this.editing, folderId: id })) this.showPage('list')
    } else if (this.page === 'folders') {
      this.filter = id
      this.showPage('list')
    }
  }

  private async confirm(): Promise<void> {
    if (this.page === 'folder') {
      const name = this.folderDraft.trim()
      if (!name || !await this.update({ kind: this.folderId ? 'rename' : 'create', id: this.folderId, name })) return
      this.showPage(this.previousPage)
      if (!this.folderId && this.previousPage === 'choose') {
        const folder = this.folders.find((entry: FavoriteFolder) => entry.name === name)
        if (folder) await this.selectFolder(folder.id)
      }
    } else if (this.page === 'edit') {
      if (!await this.update({ kind: this.adding ? 'add' : 'edit', id: this.editing, name: this.draft,
        folderId: this.destination })) return
      if (this.adding) this.close()
      else this.showPage('list')
    }
  }

  private removeFolder(folder: FavoriteFolder): void {
    this.getUIContext().showAlertDialog({
      title: '删除分类“' + folder.name + '”？',
      message: '其中的收藏将移到未分类，网盘文件不受影响。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', fontColor: $r('app.color.danger'), action: () => {
        this.update({ kind: 'delete', id: folder.id }).then((ok: boolean) => {
          if (ok && this.filter === folder.id) this.filter = ''
        })
      } }
    })
  }

  private remove(item: FileFavorite): void {
    this.getUIContext().showAlertDialog({
      title: '取消收藏“' + item.file.name + '”？',
      message: '仅移除这条收藏，网盘文件将保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移除', fontColor: $r('app.color.danger'),
        action: () => { this.update({ kind: 'remove', id: item.id }) } }
    })
  }

  @Builder
  private entryMenu(item: FileFavorite) {
    Menu() {
      MenuItem({ content: '编辑收藏', symbolEndIcon: fileCommandIcon('编辑', $r('sys.symbol.square_and_pencil')) })
        .onClick(() => this.edit(item))
      MenuItem({ content: '移动到分类', symbolEndIcon: fileCommandIcon('移动', $r('sys.symbol.arrow_right_folder_circle')) })
        .onClick(() => this.edit(item, true))
      MenuItem({ content: item.pinned ? '取消置顶' : '置顶',
        symbolEndIcon: fileCommandIcon('置顶', item.pinned ? $r('sys.symbol.pin_slash') : $r('sys.symbol.pin')) })
        .onClick(() => { this.update({ kind: 'pin', id: item.id, pinned: !item.pinned }) })
      MenuItem({ content: '复制名称', symbolEndIcon: fileCommandIcon('复制名称', $r('sys.symbol.doc_text_on_doc_text')) })
        .onClick(() => this.copyName(item.id))
      MenuItem({ content: '取消收藏', symbolEndIcon: fileCommandIcon('取消收藏', $r('sys.symbol.star')) })
        .onClick(() => this.remove(item))
    }.width(FILE_MENU_WIDTH)
  }

  @Builder
  private entry(item: FileFavorite) {
    Row({ space: 12 }) {
      FileGlyph({ name: item.file.name, folder: item.file.folder, extent: 40 })
      Column({ space: 3 }) {
        Row({ space: 5 }) {
          if (item.pinned) {
            SymbolGlyph($r('sys.symbol.pin_fill')).fontSize(14).fontColor([$r('app.color.link')])
          }
          Text(item.note || item.file.name).fontSize(16).fontColor($r('app.color.ink')).fontWeight(FontWeight.Medium)
            .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
        }
        Text((item.note ? item.file.name + '  ' : '') + this.path(item)).fontSize(13).fontColor($r('app.color.muted'))
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
    }.layoutWeight(1).constraintSize({ minHeight: 68 }).borderRadius(14)
      .accessibilityGroup(true).accessibilityText((item.pinned ? '已置顶，' : '') +
        (item.note || item.file.name) + '，' + this.path(item))
  }

  @Builder
  private fileRow(item: FileFavorite) {
    Row({ space: 6 }) {
      Row() { this.entry(item) }.layoutWeight(1).borderRadius(14).attributeModifier(rowPress)
        .onClick(() => this.locate(item.id))
        .bindContextMenu(this.entryMenu(item), ResponseType.LongPress,
          fileMenuOptions())
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(21).fontColor([$r('app.color.muted')])
      }.attributeModifier(pressLight).width(40).height(40).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText((item.note || item.file.name) + '的收藏操作').bindMenu(this.entryMenu(item))
    }.width('100%')
  }

  @Builder
  private sortItem(sort: FavoriteSort) {
    Row() {
      Text(this.sortLabel(sort)).layoutWeight(1).fontSize(16).fontColor($r('app.color.ink'))
      if (this.order === sort) {
        SymbolGlyph($r('sys.symbol.checkmark')).fontSize(20).fontColor([$r('app.color.link')])
      }
    }.width('100%').height(48).padding({ left: 12, right: 12 })
  }

  @Builder
  private sortMenu() {
    Menu() {
      MenuItem(this.sortItem('manual')).onClick(() => { this.update({ kind: 'sort', sort: 'manual' }) })
      MenuItem(this.sortItem('newest')).onClick(() => { this.update({ kind: 'sort', sort: 'newest' }) })
      MenuItem(this.sortItem('recent')).onClick(() => { this.update({ kind: 'sort', sort: 'recent' }) })
      MenuItem(this.sortItem('name')).onClick(() => { this.update({ kind: 'sort', sort: 'name' }) })
    }
  }

  @Builder
  private tools() {
    Search({ value: this.query, placeholder: '搜索名称、路径或分类' }).height(40)
      .onChange((value: string) => { this.query = value })
    Row({ space: 8 }) {
      Button() {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.folder')).fontSize(18).fontColor([$r('app.color.link')])
          Text(this.category(this.filter)).fontSize(14).fontColor($r('app.color.link'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('app.color.link')])
        }
      }.attributeModifier(pressLight).backgroundColor($r('app.color.surface')).height(40).flexShrink(1)
        .accessibilityText('筛选分类 ' + this.category(this.filter)).onClick(() => this.showPage('folders'))
      Blank()
      Button() {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.sort')).fontSize(18).fontColor([$r('app.color.ink')])
          Text(this.sortLabel(this.order)).fontSize(14).fontColor($r('app.color.ink'))
        }
      }.attributeModifier(pressLight).height(40).backgroundColor(Color.Transparent)
        .accessibilityText('收藏排序 ' + this.sortLabel(this.order)).bindMenu(this.sortMenu())
    }.width('100%')
  }

  @Builder
  private files() {
    if (!this.organizing) { this.tools() }
    if (!this.matches().length) {
      EmptyList({ glyph: $r('sys.symbol.star'), label: !this.rows.length ? '长按文件或文件夹即可收藏' : '未找到相关收藏' })
    } else {
      List() {
        if (this.organizing) {
          ForEach(this.matches(), (row: FileFavorite) => {
            ListItem() {
              Row({ space: 12 }) {
                this.entry(row)
                SymbolGlyph($r('sys.symbol.line_3_horizontal')).fontSize(21).fontColor([$r('app.color.muted')])
                  .accessibilityText('长按拖动排序').width(40)
              }.width('100%')
            }
          }, (row: FileFavorite) => row.id).onMove((from: number, to: number) => { this.reorder(from, to) })
        } else {
          ForEach(this.matches(), (row: FileFavorite) => {
            ListItem() { this.fileRow(row) }
          }, (row: FileFavorite) => row.id + ':' + row.pinned + ':' + row.note + ':' + this.path(row))
        }
      }.layoutWeight(1).width('100%')
        .divider({ strokeWidth: 0.5, startMargin: 52, endMargin: 8, color: $r('app.color.files_divider') })
    }
  }

  @Builder
  private folderMenu(folder: FavoriteFolder) {
    Menu() {
      MenuItem({ content: '重命名分类' }).onClick(() => this.editFolder(folder))
      MenuItem({ content: '删除分类' }).contentFontColor($r('app.color.danger')).onClick(() => this.removeFolder(folder))
    }
  }

  @Builder
  private folderOption(id: string, folder?: FavoriteFolder) {
    Row({ space: 8 }) {
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.folder')).fontSize(22).fontColor([$r('app.color.link')])
        Text(this.category(id)).fontSize(16).fontColor($r('app.color.ink')).layoutWeight(1)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (id === (this.page === 'folders' ? this.filter : this.destination)) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(18).fontColor([$r('app.color.link')])
        }
      }.layoutWeight(1).constraintSize({ minHeight: 52 }).borderRadius(12).attributeModifier(rowPress)
        .accessibilityGroup(true).onClick(() => { this.selectFolder(id) })
      if (folder && this.page === 'folders') {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(21).fontColor([$r('app.color.muted')])
        }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
          .accessibilityText(this.category(id) + '的分类操作').bindMenu(this.folderMenu(folder))
      }
    }.width('100%')
  }

  @Builder
  private categories() {
    List() {
      if (this.page === 'folders') { ListItem() { this.folderOption('*') } }
      ListItem() { this.folderOption('') }
      ForEach(this.folders, (folder: FavoriteFolder) => {
        ListItem() { this.folderOption(folder.id, folder) }
      }, (folder: FavoriteFolder) => folder.id + ':' + folder.name)
    }.width('100%').height(Math.min(6, this.folders.length + (this.page === 'folders' ? 2 : 1)) * 52)
      .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
      .divider({ strokeWidth: 0.5, startMargin: 34, endMargin: 8, color: $r('app.color.files_divider') })
  }

  @Builder
  private editor() {
    if (this.page === 'folder') {
      TextInput({ text: this.folderDraft, placeholder: '分类名称' }).maxLength(80).defaultFocus(true)
        .onChange((value: string) => { this.folderDraft = value }).enterKeyType(EnterKeyType.Done)
        .onSubmit(() => { this.confirm() })
    } else {
      Text(this.adding || this.rows.find((row: FileFavorite) => row.id === this.editing)?.file.name || '')
        .width('100%').fontColor($r('app.color.muted')).fontSize(14).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).padding({ top: 8, left: 8, right: 8 })
      TextInput({ text: this.draft, placeholder: '收藏名称，留空使用原名' }).maxLength(80)
        .onChange((value: string) => { this.draft = value }).enterKeyType(EnterKeyType.Done)
        .onSubmit(() => { this.confirm() })
      Row({ space: 12 }) {
        Text('分类').fontSize(16).fontColor($r('app.color.ink'))
        Text(this.category(this.destination)).layoutWeight(1).textAlign(TextAlign.End).fontSize(15)
          .fontColor($r('app.color.muted')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(15).fontColor([$r('app.color.muted')])
      }.width('100%').height(52).padding({ left: 14, right: 14 }).backgroundColor($r('app.color.surface'))
        .borderRadius(16).attributeModifier(rowPress).accessibilityGroup(true).onClick(() => this.showPage('choose'))
    }
  }

  @Builder
  private header() {
    Row({ space: 8 }) {
      if (this.page !== 'list') {
        FileAction({ title: '返回', icon: $r('sys.symbol.chevron_left'), action: () => { if (!this.back()) this.close() } })
      }
      Text(this.title()).fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
      if (this.page === 'edit' || this.page === 'folder') {
        FileAction({ title: '保存', icon: $r('sys.symbol.checkmark'), active: this.page === 'edit' || !!this.folderDraft.trim(),
          action: () => { this.confirm() } })
      } else if (this.page !== 'list') {
        FileAction({ title: '新建分类', icon: $r('sys.symbol.folder_badge_plus'), action: () => this.editFolder() })
      } else {
        if (this.organizing || this.matches().length > 1) {
          FileAction({ title: this.organizing ? '完成' : '整理', pill: true, action: () => { this.organizing = !this.organizing } })
        }
        if (!this.organizing) {
          FileAction({ title: '关闭', icon: $r('sys.symbol.xmark'), action: () => this.close() })
        }
      }
    }.width('100%')
  }

  build() {
    if (this.page === 'list') {
      Column({ space: 8 }) {
        this.header()
        this.files()
      }.width('100%').height('100%').padding({ left: 20, right: 16, top: 8, bottom: 16 }).enabled(!this.busy)
    } else {
      Column({ space: 8 }) {
        this.header()
        if (this.page === 'edit' || this.page === 'folder') {
          this.editor()
        } else {
          this.categories()
        }
      }.width('100%').padding({ left: 20, right: 16, top: 8, bottom: 16 }).enabled(!this.busy)
    }
  }
}
