import { fixedLight, pressLight, receiveLight, rowPress, supportsPressLight } from '../core/TouchLight'
import { driveIcon } from '../core/DriveIcons'
import { touchFeedback } from '../core/Feedback'
import { DriveFile, FileOrder, destinationIssue, fileDate, filterFiles, sameFile } from './Files'
import { namePinyin } from './NameTransliterator'
import { FileAction, NameDialog, fileMaterial, selectionSize } from './FileControls'
import { FileGlyph } from './FileIcons'
import { Personal } from './Personal'
import { AccountRow, AccountStore } from './AccountStore'
import { ManualDestination } from './ManualDestination'

interface Line {
  item: DriveFile
  label: string
  stamp: number
  depth: number
  expanded: boolean
  selected: boolean
  disabled: boolean
}

interface Level {
  folders: DriveFile[]
  labels: Map<string, string>
  ambiguous: Set<string>
}

@Component
export struct Destination {
  owner?: Personal
  manual?: ManualDestination
  platform: string = ''
  selection: DriveFile[] = []
  source: string = ''
  copying: boolean = false
  verifyTarget?: (owner: Personal) => Promise<void>
  title: string = ''
  wholePackage: boolean = false
  commit?: (parent: string, directory?: DriveFile, path?: DriveFile[]) => Promise<void>
  close: () => void = () => {}
  onError: (error: Error) => void = () => {}
  onBackReady: (handler: () => boolean) => void = () => {}
  @State private path: DriveFile[] = []
  @State private rows: Line[] = []
  @State private busy: boolean = false
  @State private saving: boolean = false
  @State private error: string = ''
  @State private spaces: boolean = false
  @State private issue: string = ''
  @State private accounts: AccountRow[] = []
  @State private choice: number = 0
  @State private notice: string = ''
  @State private query: string = ''
  @State private typing: boolean = false
  @State private location: string = ''
  @State private matchCount: number = 0
  @State private order: FileOrder = '名称'
  @State private reverse: boolean = false
  private orders: FileOrder[] = ['名称', '时间', '大小']
  private failedSwitch: boolean = false
  private levels: Level[] = []
  private current: DriveFile[] = []
  private disposed: boolean = false
  private readStamp: number = 0
  private viewStamp: number = 0
  private moveCurrent: () => boolean = () => true
  private scroller: ListScroller = new ListScroller()
  private nameDialog: CustomDialogController = new CustomDialogController({
    builder: NameDialog({ existing: this.current.map((f: DriveFile) => f.name),
      commit: (name: string) => { this.createFolder(name) } }),
    alignment: DialogAlignment.Center
  })

  aboutToAppear(): void {
    if (this.movingAcrossSpaces()) this.moveCurrent = AccountStore.watching(this.platform)
    this.onBackReady((): boolean => {
      if (this.saving) return true
      if (this.disposed) return false
      if (this.query && !this.busy && !this.error) {
        this.search('')
        return true
      }
      if (!this.path.length) {
        this.disposed = true
        return false
      }
      this.open(this.path.slice(0, -1))
      return true
    })
    if (this.manual) this.accounts = this.manual.choices()
    this.open([], !!this.manual)
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.nameDialog.close()
  }

  private cancel(): void {
    if (this.saving || this.disposed) return
    this.disposed = true
    this.close()
  }

  private parent(): string {
    if (this.movingAcrossSpaces() && this.path.length === 1) return '0'
    return this.path.length ? this.path[this.path.length - 1].id : '0'
  }

  private movingAcrossSpaces(): boolean {
    return this.platform === 'ctfile' && !!this.source && !this.copying
  }

  private async switchOwner(index: number): Promise<void> {
    const account = this.accounts[index]
    if (!this.manual || !account || this.disposed || this.saving || this.busy || (index === this.choice && !this.error)) return
    this.busy = true
    this.choice = index
    this.readStamp++
    this.viewStamp++
    this.query = ''
    this.location = ''
    this.matchCount = 0
    this.path = []
    this.current = []
    this.rows = []
    this.levels = []
    this.error = ''
    this.notice = ''
    try {
      await this.manual.select(account.id)
      this.failedSwitch = false
    } catch {
      this.failedSwitch = true
      if (!this.disposed) this.error = '无法切换转存账号，请重新选择'
      return
    } finally {
      if (!this.disposed) this.busy = false
    }
    await this.open([], true)
  }

  // Assign a stable suffix to equal names in the original listing, before
  // sorting. Equal folder IDs in one parent cannot identify a destination.
  private level(folders: DriveFile[]): Level {
    const names = new Map<string, number>()
    const labels = new Map<string, string>()
    const ambiguous = new Set<string>()
    const counts = new Map<string, number>()
    for (const item of folders) {
      const name = item.name.normalize('NFC').toLowerCase()
      counts.set(name, (counts.get(name) ?? 0) + 1)
    }
    for (const item of folders) {
      if (labels.has(item.id)) ambiguous.add(item.id)
      const name = item.name.normalize('NFC').toLowerCase()
      const total = counts.get(name) ?? 1
      const position = (names.get(name) ?? 0) + 1
      names.set(name, position)
      labels.set(item.id, total > 1 ? item.name + '（同名 ' + position + '）' : item.name)
    }
    return { folders: filterFiles(folders, '', this.order, this.reverse, namePinyin), labels, ambiguous }
  }

  private sameDirectory(a: DriveFile, b: DriveFile): boolean {
    return sameFile(a, b) && a.spaceId === b.spaceId && a.space === b.space && a.name === b.name && a.grant === b.grant
  }

  private flatten(level: number, result: Line[], query: string): void {
    const group = this.levels[level]
    if (!group) return
    const selected = this.path[level]
    for (const item of group.folders) {
      const expanded = !!selected && this.sameDirectory(item, selected) && !group.ambiguous.has(item.id)
      if (query && (selected ? !expanded : !item.name.toLowerCase().includes(query))) continue
      const disabled = !item.id || group.ambiguous.has(item.id) || item.readOnly === true || (!!this.source && this.selection.some((f: DriveFile) =>
        sameFile(f, item) && (!this.movingAcrossSpaces() || f.spaceId === item.spaceId)))
      result.push({ item, label: group.labels.get(item.id) ?? item.name, stamp: this.viewStamp,
        depth: level + 1, expanded, selected: expanded && level + 1 === this.path.length, disabled })
      if (expanded) this.flatten(level + 1, result, query)
    }
  }

  private showTree(): void {
    this.viewStamp++
    const result: Line[] = []
    this.flatten(0, result, this.query.trim().toLowerCase())
    this.rows = result
    this.matchCount = result.filter((line: Line) => line.depth === this.path.length + 1).length
    const trail = result.filter((line: Line) => line.expanded).map((line: Line) => line.label)
    this.location = ['全部文件'].concat(trail).join(' / ')
  }

  private scrollToTarget(animate: boolean): void {
    const index = this.path.length ? this.rows.findIndex((line: Line) => line.selected) : -1
    if (index >= 0) this.scroller.scrollToIndex(index, animate, ScrollAlign.START)
    else this.scroller.scrollEdge(Edge.Top)
  }

  private search(value: string): void {
    if (this.busy || this.saving || this.error || this.disposed || this.query === value) return
    this.query = value
    this.showTree()
    this.scrollToTarget(false)
  }

  private sortBy(field: FileOrder): void {
    if (this.busy || this.saving || this.error || this.disposed || !this.orders.includes(field)) return
    this.reverse = this.order === field ? !this.reverse : field === '时间' || field === '大小'
    this.order = field
    for (const level of this.levels) {
      level.folders = filterFiles(level.folders, '', field, this.reverse, namePinyin)
    }
    this.showTree()
    this.scrollToTarget(false)
  }

  private targetIssue(): string {
    const scoped = this.movingAcrossSpaces()
    if (scoped && !this.path.length) return '请选择要存放的网盘空间'
    const origin = scoped && this.path[0]?.spaceId !== this.selection[0]?.spaceId ? '' : this.source
    // Conflict checks always use the complete listing, including hidden files.
    return destinationIssue(this.selection, origin, scoped ? this.path.slice(1) : this.path,
      this.current, this.wholePackage, this.copying)
  }

  private targetVisible(): boolean {
    return this.levels.length === this.path.length + 1 &&
      this.path.every((folder: DriveFile, index: number) => this.rows.some((line: Line) =>
        line.stamp === this.viewStamp && line.depth === index + 1 && line.expanded && !line.disabled &&
        !folder.readOnly && this.sameDirectory(line.item, folder)))
  }

  private async open(path: DriveFile[], recall: boolean = false): Promise<void> {
    const returning = path.length < this.path.length
    const owner = this.manual?.owner ?? this.owner
    if ((this.busy && !returning) || this.saving || this.disposed || !owner || !this.commit || this.failedSwitch) return
    // Collapse cached levels immediately, but never commit against an unverified parent.
    const stamp = ++this.readStamp
    this.query = ''
    this.location = ''
    this.matchCount = 0
    const active = (): boolean => !this.disposed && this.readStamp === stamp
    this.busy = true
    this.error = ''
    this.issue = ''
    this.notice = ''
    this.path = path
    this.current = []
    if (returning) this.showTree()
    try {
      if (!this.levels.length && !this.source) await owner.connect()
      if (!active()) return
      const scoped = this.movingAcrossSpaces()
      let entries = scoped ? await owner.moveFolders(path, () => active() && this.moveCurrent()) :
        await owner.list(this.parent())
      if (!active()) return
      if (!this.levels.length && this.verifyTarget) await this.verifyTarget(owner)
      if (this.manual) {
        if (!this.levels.length) await this.manual.verify(owner)
        if (!active()) return
        if (recall) {
          const saved = await this.manual.recall(owner, entries, active)
          if (!active()) return
          this.levels = saved.levels.map((folders: DriveFile[]) => this.level(folders))
          this.path = saved.path
          path = saved.path
          entries = saved.rows
          if (saved.unavailable) this.notice = '上次转存目录不可用，已返回全部文件'
        }
        if (!this.manual.current(owner)) throw new Error('转存账号已变更')
      }
      if (!active()) return
      this.current = entries
      this.spaces = (scoped && !path.length) || path.some((f: DriveFile) => f.readOnly) ||
        entries.some((f: DriveFile) => f.space)
      this.issue = this.targetIssue()
      const children = entries.filter((f: DriveFile) => f.folder)
      this.levels = this.levels.slice(0, path.length).concat([this.level(children)])
      this.showTree()
      this.scrollToTarget(true)
    } catch (err) {
      if (active()) {
        this.error = '无法读取目标目录，请检查网络和网盘登录状态'
        this.onError(err as Error)
      }
    } finally { if (active()) this.busy = false }
  }

  private async createFolder(name: string): Promise<void> {
    const owner = this.manual?.owner ?? this.owner
    if (this.busy || this.saving || this.error || this.disposed || !owner || !this.commit || this.spaces) return
    if (!this.targetVisible()) return
    if (this.current.some((item: DriveFile) => item.name === name)) {
      this.getUIContext().getPromptAction().showToast({ message: '目标目录已有同名项目' })
      return
    }
    this.saving = true
    try {
      touchFeedback()
      if (this.verifyTarget) await this.verifyTarget(owner)
      if (this.manual) await this.manual.verify(owner)
      if (this.disposed) return
      if (this.movingAcrossSpaces()) {
        await owner.createMoveFolder(this.path, name, () => !this.disposed && this.moveCurrent())
      } else await owner.writeName(this.parent(), name, undefined, this.path[this.path.length - 1]?.grant)
    } catch (err) {
      if (!this.disposed) {
        this.onError(err as Error)
        this.getUIContext().getPromptAction().showToast({ message: '未确认创建结果，请刷新后核对' })
      }
    } finally {
      this.saving = false
      this.open(this.path)
    }
  }

  private canConfirm(): boolean {
    return !this.busy && !this.saving && !this.error && !this.disposed &&
      !this.spaces && !this.issue && !this.query.trim()
  }

  private async accept(): Promise<void> {
    if (this.busy || this.saving || this.error || this.disposed || !this.owner || !this.commit) return
    this.issue = this.targetVisible() ? this.targetIssue() : '目标目录已变化，请重新选择'
    if (this.issue) {
      this.getUIContext().getPromptAction().showToast({ message: this.issue })
      return
    }
    if (this.query.trim()) return
    this.saving = true
    try { await this.commit(this.parent(), this.path[this.path.length - 1], this.path.slice()) }
    finally { this.saving = false }
  }

  private choose(line: Line): void {
    if (line.stamp !== this.viewStamp || line.disabled || this.busy || this.saving || this.error || this.disposed || line.depth > 64) return
    const visible = this.rows.find((row: Line) => row.depth === line.depth && row.stamp === line.stamp &&
      row.expanded === line.expanded && !row.disabled && this.sameDirectory(row.item, line.item))
    if (!visible) return
    const base = this.path.slice(0, line.depth - 1)
    this.open(visible.expanded ? base : base.concat([visible.item]))
  }

  @Builder
  private sortLine(field: FileOrder) {
    Row({ space: 8 }) {
      Text(field).fontSize(16).fontColor($r('app.color.ink')).fontWeight(FontWeight.Medium)
      if (this.order === field) {
        SymbolGlyph($r('sys.symbol.sort')).fontSize(22).fontColor([$r('app.color.ink')])
          .rotate({ angle: this.reverse ? 0 : 180 })
        Blank()
        SymbolGlyph($r('sys.symbol.checkmark')).fontSize(22).fontColor([$r('app.color.ink')])
      }
    }.width('100%').height(48).padding({ left: 12, right: 12 })
  }

  @Builder
  private orderMenu() {
    Menu() {
      ForEach(this.orders, (field: FileOrder) => {
        MenuItem(this.sortLine(field)).accessibilityText(field + (this.order === field ? this.reverse ? '降序' : '升序' : ''))
          .onClick(() => this.sortBy(field))
      })
    }.width(224)
  }

  @Builder
  private searchBar() {
    Row({ space: 8 }) {
      Search({ placeholder: this.spaces && !this.path.length ? '搜索网盘空间' : '搜索当前文件夹', value: this.query })
        .height(40).layoutWeight(1).maxLength(120).backgroundColor($r('app.color.files_glass'))
        .onChange((value: string) => this.search(value))
        .onFocus(() => { this.typing = true }).onBlur(() => { this.typing = false })
        .onSubmit(() => { this.getUIContext().getFocusController().clearFocus() })
      Button({ stateEffect: !supportsPressLight() }) {
        Row({ space: 4 }) {
          Text('按' + this.order + '排序').fontSize(14).maxFontScale(1.2).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.ink')).maxLines(1)
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('app.color.ink')])
        }
      }.attributeModifier(fixedLight).height(40).padding({ left: 14, right: 14 })
        .backgroundColor(Color.Transparent).backgroundEffect(fileMaterial())
        .borderRadius(20).shadow(ShadowStyle.OUTER_DEFAULT_XS)
        .accessibilityText('按' + this.order + (this.reverse ? '降序' : '升序') + '排序')
        .bindMenu(this.orderMenu(), { placement: Placement.Bottom })
    }.width('100%').height(52).enabled(!this.busy && !this.saving && !this.error)
  }

  @Builder
  private folder(line: Line) {
    Row({ space: 12 }) {
      FileGlyph({ name: line.item.name, folder: true, extent: 24 })
      Column({ space: 3 }) {
        Text(line.label).fontSize(14).fontWeight(FontWeight.Medium).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER).fontColor($r('app.color.ink'))
        if (this.movingAcrossSpaces() && line.item.space) {
          Text(line.item.spaceId === this.selection[0]?.spaceId ? '当前空间' : '空间编号 ' + line.item.spaceId)
            .fontSize(12).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.muted'))
        } else if (line.item.modified) {
          Text(fileDate(line.item.modified)).fontSize(12).maxLines(1).fontColor($r('app.color.muted'))
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      SymbolGlyph(line.selected ? $r('sys.symbol.checkmark') :
        line.expanded ? $r('sys.symbol.chevron_down') : $r('sys.symbol.chevron_right'))
        .fontColor([line.selected ? $r('app.color.link') : $r('app.color.files_chevron')]).fontSize(16)
    }.padding({ left: 12 + Math.min(line.depth, 6) * 12, right: 12 }).height(56).width('100%')
      .borderRadius(16).backgroundColor(line.selected ? $r('app.color.files_target') : Color.Transparent)
      .attributeModifier(rowPress).opacity(line.disabled ? 0.38 : 1).enabled(!line.disabled).accessibilityGroup(true)
      .accessibilityDescription(line.selected ? '当前目标目录' : line.expanded ? '折叠目录' : '进入目录')
      .onClick(() => {
        if (this.typing) this.getUIContext().getFocusController().clearFocus()
        this.choose(line)
      })
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        FileAction({ title: this.copying ? '选择其他网盘' : '取消',
          icon: this.copying ? $r('sys.symbol.chevron_left') : $r('sys.symbol.xmark'),
        active: !this.saving, action: () => this.cancel() })
        Text(this.copying ? '复制到' : this.source ? '移动到' : this.wholePackage ? '整包转存到' : '转存到').fontSize(20).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.ink')).layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        FileAction({ title: '新建文件夹', icon: $r('sys.symbol.folder_badge_plus'),
          active: !this.busy && !this.saving && !this.error && !this.spaces, action: () => { this.nameDialog.open() } })
        if (this.copying) {
          Button('复制到此处').fontSize(14).height(40).attributeModifier(pressLight)
            .enabled(this.canConfirm())
            .onClick(() => this.accept())
        } else {
          FileAction({ title: this.source ? '确认移动' : this.wholePackage ? '确认整包转存' : '确认转存', icon: $r('sys.symbol.checkmark'),
            active: this.canConfirm(), action: () => { this.accept() } })
        }
      }.width('100%').height(68)
      if (this.accounts.length > 1) {
        Row({ space: 12 }) {
          Text('转存账号').fontSize(15).fontColor($r('app.color.muted'))
          Select(this.accounts.map((account: AccountRow): SelectOption => { return { value: account.title } }))
            .value(this.accounts[this.choice].title).selected(this.choice).layoutWeight(1).font({ size: 15 })
            .accessibilityText('切换转存账号').enabled(!this.busy && !this.saving)
            .onSelect((index: number) => { this.switchOwner(index) })
        }.padding({ left: 12, right: 12 }).height(52).width('100%')
      }
      if (this.notice) {
        Text(this.notice).fontSize(14).fontColor($r('app.color.muted')).width('100%').padding(12)
      }
      this.searchBar()
      Row({ space: 12 }) {
        Image(driveIcon(this.platform)).width(24).height(24).objectFit(ImageFit.Contain).borderRadius(6)
          .accessibilityLevel('no')
        Column({ space: 2 }) {
          Text(this.title).fontSize(16).fontWeight(FontWeight.Medium).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.ink'))
          if (this.location && !this.error && !this.busy) {
            Text(this.location).fontSize(13).maxLines(1).fontColor($r('app.color.muted'))
              .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.START)
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (this.busy || this.saving) {
          LoadingProgress().width(20).height(20)
        } else {
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(16).fontColor([$r('app.color.files_chevron')])
        }
      }.padding({ left: 12, right: 12, top: 6, bottom: 6 }).width('100%').constraintSize({ minHeight: 56 }).borderRadius(16)
        .backgroundColor(!this.path.length ? $r('app.color.files_target') : Color.Transparent)
        .accessibilityGroup(true).accessibilityDescription('返回全部文件')
        .attributeModifier(rowPress).onClick(() => { this.open([]) })
      if (this.error) {
        Text(this.error).fontSize(14).fontColor($r('app.color.muted')).margin(16)
        Button('重新加载').attributeModifier(pressLight).onClick(() => {
          if (this.failedSwitch) this.switchOwner(this.choice)
          else this.open(this.path)
        })
        Blank()
      } else {
        List({ scroller: this.scroller }) {
          ForEach(this.rows, (line: Line) => {
            ListItem() { this.folder(line) }
          }, (line: Line, index: number) => line.stamp + ':' + index)
          if (this.query.trim() && !this.matchCount) {
            ListItem() {
              Text(this.spaces ? '没有匹配的空间' : '没有匹配的文件夹').fontSize(14).fontColor($r('app.color.muted'))
                .textAlign(TextAlign.Center).width('100%').padding(16)
            }
          }
        }.width('100%').layoutWeight(1).enabled(!this.saving && !this.busy)
          .divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 60, endMargin: 12 })
      }
      if (this.selection.length && !this.typing) {
        Row({ space: 14 }) {
          if (this.wholePackage) {
            Image(driveIcon(this.platform)).width(36).height(36).borderRadius(9).accessibilityLevel('no')
          } else {
            FileGlyph({ name: this.selection[0].name, folder: this.selection[0].folder, extent: 36 })
          }
          Column({ space: 1 }) {
            Text(this.selection[0].name).fontSize(14).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor($r('app.color.ink'))
            Text(this.issue || (this.wholePackage ? '阿里云盘快传' : this.selection.length + ' 项  ' + selectionSize(this.selection)))
              .fontSize(12).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor($r('app.color.muted')).maxLines(1)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        }.height(60).padding({ left: 16, right: 16 }).width('100%').borderRadius(30)
          .backgroundColor(Color.Transparent).backgroundEffect(fileMaterial())
          .shadow(ShadowStyle.OUTER_DEFAULT_XS).attributeModifier(receiveLight)
          .margin({ top: 8, bottom: 16 })
      }
    }.width('100%').height('100%').padding({ left: 16, right: 16 })
      .backgroundColor($r('app.color.files_sheet'))
  }
}
