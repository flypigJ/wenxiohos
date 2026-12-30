import { pressLight } from '../core/TouchLight'
import { driveIcon } from '../core/DriveIcons'
import { touchFeedback } from '../core/Feedback'
import { DriveFile, destinationIssue, fileDate, filterFiles, sameFile } from './Files'
import { namePinyin } from './NameTransliterator'
import { FileAction, NameDialog, fileMaterial, selectionSize } from './FileControls'
import { FileGlyph } from './FileIcons'
import { Personal } from './Personal'
import { AccountRow, AccountStore } from './AccountStore'
import { ManualDestination } from './ManualDestination'

interface Line {
  item: DriveFile
  stamp: number
  depth: number
  expanded: boolean
  disabled: boolean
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
  private failedSwitch: boolean = false
  private levels: DriveFile[][] = []
  private current: DriveFile[] = []
  private disposed: boolean = false
  private readStamp: number = 0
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

  private flatten(level: number, result: Line[]): void {
    const selected = this.path[level]
    for (const item of this.levels[level] ?? []) {
      const expanded = !!selected && sameFile(item, selected)
      const disabled = item.readOnly === true || (!!this.source && this.selection.some((f: DriveFile) =>
        sameFile(f, item) && (!this.movingAcrossSpaces() || f.spaceId === item.spaceId)))
      result.push({ item, stamp: this.readStamp, depth: level + 1, expanded, disabled })
      if (expanded) this.flatten(level + 1, result)
    }
  }

  private showTree(): void {
    const result: Line[] = []
    this.flatten(0, result)
    this.rows = result
  }

  private async open(path: DriveFile[], recall: boolean = false): Promise<void> {
    const returning = path.length < this.path.length
    const owner = this.manual?.owner ?? this.owner
    if ((this.busy && !returning) || this.saving || this.disposed || !owner || !this.commit || this.failedSwitch) return
    // Collapse cached levels immediately, but never commit against an unverified parent.
    const stamp = ++this.readStamp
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
          this.levels = saved.levels.map((folders: DriveFile[]) => filterFiles(folders, '', '名称', false, namePinyin))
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
      // The first level selects a workspace, not a folder. IDs are local to that workspace.
      const origin = scoped && path[0]?.spaceId !== this.selection[0]?.spaceId ? '' : this.source
      this.issue = scoped && !path.length ? '请选择要存放的网盘空间' :
        destinationIssue(this.selection, origin, scoped ? path.slice(1) : path, entries, this.wholePackage, this.copying)
      const children = entries.filter((f: DriveFile) => f.folder)
      this.levels = this.levels.slice(0, path.length).concat([filterFiles(children, '', '名称', false, namePinyin)])
      this.showTree()
      if (path.length) {
        const index = this.rows.findIndex((line: Line) => line.item.id === path[path.length - 1].id)
        if (index >= 0) this.scroller.scrollToIndex(index, true, ScrollAlign.AUTO)
      } else this.scroller.scrollEdge(Edge.Top)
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

  private async accept(): Promise<void> {
    if (this.busy || this.saving || this.error || this.disposed || !this.owner || !this.commit) return
    if (this.issue) {
      this.getUIContext().getPromptAction().showToast({ message: this.issue })
      return
    }
    this.saving = true
    try { await this.commit(this.parent(), this.path[this.path.length - 1], this.path.slice()) }
    finally { this.saving = false }
  }

  private choose(line: Line): void {
    if (line.stamp !== this.readStamp || line.disabled || this.busy || this.saving || line.depth > 64) return
    const base = this.path.slice(0, line.depth - 1)
    this.open(line.expanded ? base : base.concat([line.item]))
  }

  @Builder
  private folder(line: Line) {
    Row({ space: 12 }) {
      FileGlyph({ name: line.item.name, folder: true, extent: 24 })
      Column({ space: 3 }) {
        Text(line.item.name).fontSize(14).fontWeight(FontWeight.Medium).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.ink'))
        if (this.movingAcrossSpaces() && line.item.space) {
          Text(line.item.spaceId === this.selection[0]?.spaceId ? '当前空间' : '空间编号 ' + line.item.spaceId)
            .fontSize(12).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.muted'))
        } else if (line.item.modified) {
          Text(fileDate(line.item.modified)).fontSize(12).maxLines(1).fontColor($r('app.color.muted'))
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      SymbolGlyph(line.expanded ? $r('sys.symbol.chevron_down') : $r('sys.symbol.chevron_right'))
        .fontColor([$r('app.color.files_chevron')]).fontSize(16)
    }.padding({ left: 12 + Math.min(line.depth, 6) * 12, right: 12 }).height(56).width('100%')
      .borderRadius(16).backgroundColor(line.item.id === this.path[this.path.length - 1]?.id ?
        $r('app.color.files_target') : Color.Transparent)
      .attributeModifier(pressLight).opacity(line.disabled ? 0.38 : 1).enabled(!line.disabled).accessibilityGroup(true)
      .onClick(() => this.choose(line))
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
            .enabled(!this.busy && !this.saving && !this.error && !this.spaces).onClick(() => this.accept())
        } else {
          FileAction({ title: this.source ? '确认移动' : this.wholePackage ? '确认整包转存' : '确认转存', icon: $r('sys.symbol.checkmark'),
            active: !this.busy && !this.saving && !this.error, action: () => { this.accept() } })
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
      Row({ space: 12 }) {
        Image(driveIcon(this.platform)).width(24).height(24).objectFit(ImageFit.Contain).borderRadius(6)
          .accessibilityLevel('no')
        Text(this.title).fontSize(16).fontWeight(FontWeight.Medium).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.ink')).layoutWeight(1)
        if (this.busy || this.saving) {
          LoadingProgress().width(20).height(20)
        } else {
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(16).fontColor([$r('app.color.files_chevron')])
        }
      }.padding({ left: 12, right: 12 }).width('100%').height(56).borderRadius(16)
        .backgroundColor(!this.path.length ? $r('app.color.files_target') : Color.Transparent)
        .attributeModifier(pressLight).onClick(() => { this.open([]) })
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
          }, (line: Line) => line.stamp + ':' + line.depth + ':' + line.item.id + ':' + line.item.name + ':' + line.expanded)
        }.width('100%').layoutWeight(1).enabled(!this.saving && !this.busy)
          .divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 60, endMargin: 12 })
      }
      if (this.selection.length) {
        Row({ space: 14 }) {
          if (this.wholePackage) {
            Image(driveIcon(this.platform)).width(36).height(36).borderRadius(9).accessibilityLevel('no')
          } else {
            FileGlyph({ name: this.selection[0].name, folder: this.selection[0].folder, extent: 36 })
          }
          Column({ space: 1 }) {
            Text(this.selection[0].name).fontSize(14).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor($r('app.color.ink'))
            Text(this.wholePackage ? '阿里云盘快传' : this.selection.length + ' 项  ' + selectionSize(this.selection)).fontSize(12)
              .fontColor($r('app.color.muted')).maxLines(1)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        }.height(60).padding({ left: 16, right: 16 }).width('100%').borderRadius(30)
          .backgroundColor($r('app.color.files_glass')).backgroundEffect(fileMaterial())
          .border({ width: 0.5, radius: 30, color: $r('app.color.files_edge') })
          .margin({ top: 8, bottom: 16 })
      }
    }.width('100%').height('100%').padding({ left: 16, right: 16 })
      .backgroundColor($r('app.color.files_sheet'))
  }
}
