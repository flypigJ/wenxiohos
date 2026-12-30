import { longPressMenu, sheetMaterial } from '../core/SystemMaterial'
import { copySelection } from './copy/CopyPolicy'
import { shareCopySelection } from './copy/ShareCopy'
import { touchFeedback } from '../core/Feedback'
import { fixedLight, pressLight, rowPress, supportsPressLight } from '../core/TouchLight'
import { EmptyList } from '../core/Controls'
import { DirectoryGroup, DirectoryHistory, DirectoryHit, DirectoryIssue, DirectoryProgress, directorySelection, directoryTypes, matchesDirectory, restorableHit } from './DirectorySearchModel'
import { DirectoryCache, DirectorySearch } from './DirectorySearch'
import { DirectoryRows } from './DirectoryRows'
import { DriveFile, FileOrder, compareFiles } from './Files'
import { namePinyin } from './NameTransliterator'
import { kind } from '../core/Links'
import { ucVideo } from './UcContent'
import { canCopyDownload } from './DownloadLink'
import { ActionTile, FileAction, FILE_MENU_WIDTH, fileCommandIcon, fileMaterial, fileMenuOptions, fileSummary } from './FileControls'
import { canSelectFolder } from '../transfers/FolderWriter'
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
  partial: boolean = false
  recent: DirectoryHistory = new DirectoryHistory()
  downloadable: boolean = false
  canCopy: boolean = false
  canRestore: boolean = false
  canUcShare: boolean = false
  manageAction: (name: string, path: DriveFile[], file: DriveFile) => boolean = () => false
  favoriteAction: (path: DriveFile[], file: DriveFile) => string = () => ''
  close: () => void = () => {}
  @Prop adding: boolean = false
  stopAdding: () => void = () => {}
  choose: (action: string, path: DriveFile[], file: DriveFile) => void = () => {}
  batch: (action: string, groups: DirectoryGroup[], accepted: () => void) => void = () => {}
  onBackReady: (handler: () => boolean) => void = () => {}
  onError: (error: Error) => void = () => {}
  @State order: FileOrder = '名称'
  @State reverse: boolean = false
  @State private issues: DirectoryIssue[] = []
  @State private issueCount: number = 0
  @State private issuesOpen: boolean = false
  @State private compactIssues: boolean = false
  private orders: FileOrder[] = ['名称', '时间', '大小', '类型']
  private localResult: boolean = false
  @State private everywhere: boolean = true
  @State private picking: boolean = false
  @State private chosen: number[] = []
  private selectable: number[] = []
  private downloads: number[] = []
  private restores: number[] = []
  private copies: number[] = []
  @State private word: string = ''
  @State private type: string = '全部'
  @State private total: number = 0
  @State private running: boolean = false
  @State private refreshLocal: boolean = false
  @State private status: string = ''
  @State private terms: string[] = []
  @State private historyMode: string = '关闭'
  @State private historyBusy: boolean = false
  @State private allowLocal: boolean = false
  private historyPending?: Promise<void>
  private historyRound: number = 0
  private data: DirectoryRows<DirectoryHit> = new DirectoryRows<DirectoryHit>()
  private task?: DirectorySearch
  private cache?: DirectoryCache
  private previews?: ThumbnailSession
  private closed: boolean = false
  private scroller: ListScroller = new ListScroller()

  aboutToAppear(): void {
    // All views need the same account and expiry checks. Share grants and
    // reader-local IDs stay with their reader and never enter a cached page.
    const storePages = !!this.owner && !this.session && !['weiyun', 'wopan', 'baidu', 'pan115'].includes(this.platform)
    this.cache = new DirectoryCache(this.platform, storePages)
    if (this.partial) this.cache.retireViewport()
    if (this.platform === 'quark' || this.platform === 'uc') {
      this.previews = new ThumbnailSession(this.platform, !!this.session && !this.owner)
    }
    this.onBackReady(() => {
      if (this.issuesOpen) { this.issuesOpen = false; return true }
      if (this.running || this.adding) { this.cancelAction(); return true }
      return this.endSelection()
    })
    this.readHistory()
    this.filter()
  }

  aboutToDisappear(): void {
    this.closed = true
    this.historyRound++
    this.terms = []
    this.issuesOpen = false
    this.issues = []
    this.previews?.close()
    this.stop()
    this.cache?.clear()
    this.cache = undefined
  }

  private stop(): void {
    this.task?.cancel()
    this.task = undefined
    if (this.running && !this.closed) this.status = '已停止 · ' + this.total + ' 项'
    this.running = false
  }

  private cancelAction(): void {
    if (this.closed) return
    if (this.adding) this.stopAdding()
    else if (this.running) this.stop()
    else if (!this.endSelection()) this.close()
  }

  private showIssues(): void {
    if (this.closed || this.running || this.adding || !this.issues.length || !this.cache?.valid() ||
      (this.task && !this.task.valid())) return
    // Keep the chosen height through dismissal, even if a retry clears the rows.
    this.compactIssues = this.issueCount <= 2
    this.issuesOpen = true
  }

  private filter(readCurrent: boolean = false): void {
    if (this.closed) return
    this.stop()
    this.endSelection()
    this.status = ''
    this.issuesOpen = false
    this.issues = []
    this.issueCount = 0
    this.localResult = true
    const rows: DirectoryHit[] = []
    const parent = this.path.length ? this.path[this.path.length - 1].id : '0'
    const local = this.cache?.read(parent) ?? (this.cache?.useViewport() ? this.rows : undefined)
    this.refreshLocal = !local && this.cache?.valid() === true
    for (const file of local ?? []) {
      if (matchesDirectory(file, this.word, this.type)) rows.push({ file, path: this.path, location: '' })
    }
    this.showRows(rows)
    this.total = rows.length
    if (readCurrent && this.refreshLocal) this.submit(false, true)
  }

  private showRows(rows: DirectoryHit[]): void {
    rows.sort((a: DirectoryHit, b: DirectoryHit) => compareFiles(a.file, b.file, this.order, this.reverse, namePinyin))
    this.data.replace(rows)
  }

  private sortBy(order: FileOrder): void {
    if (this.adding || this.running || this.picking || this.closed || !this.cache?.valid() || this.task && !this.task.valid()) return
    this.reverse = this.order === order ? !this.reverse : order === '时间' || order === '大小'
    this.order = order
    const rows: DirectoryHit[] = []
    for (let i = 0; i < this.data.totalCount(); i++) rows.push(this.data.getData(i))
    this.showRows(rows)
    this.scroller.scrollToIndex(0, false)
  }

  private display(progress: DirectoryProgress, localOnly: boolean = false, finished: boolean = false): void {
    const rows: DirectoryHit[] = []
    for (const group of progress.groups) {
      for (const file of group.files) rows.push({ file, path: group.path, location: localOnly ? '' : group.relative })
    }
    // Keep the streaming snapshot append-only. Re-sort once on completion
    // and renew list keys, so a bound action cannot refer to the old index.
    if (finished) this.showRows(rows)
    else this.data.replace(rows, true)
    this.issues = progress.issues
    this.issueCount = progress.issueCount
    this.total = rows.length
    this.status = localOnly && !progress.partial ? '' :
      (progress.partial ? '部分结果 · ' : '') + rows.length + ' 项 · ' + progress.directories + ' 个目录'
  }

  private async submit(refresh: boolean = false, localOnly: boolean = false): Promise<void> {
    if (this.adding || this.running || this.closed || this.picking || (!localOnly && !this.word.trim() && this.type === '全部')) return
    this.stop()
    if (refresh) this.cache?.clear()
    this.refreshLocal = false
    if (!localOnly && this.word.trim()) this.rememberTerm(this.word)
    const task = new DirectorySearch(this.platform, this.owner, this.session, this.cache)
    this.task = task
    this.running = true
    this.localResult = localOnly
    this.issuesOpen = false
    this.issues = []
    this.issueCount = 0
    this.data.replace([])
    this.total = 0
    this.status = ''
    this.getUIContext().getFocusController().clearFocus()
    try {
      const result = await task.start(this.path, this.rows, this.word, this.type, (progress: DirectoryProgress) => {
        if (!localOnly && this.task === task && task.valid()) this.display(progress)
      }, this.everywhere, localOnly)
      if (this.task === task && task.valid()) this.display(result, localOnly, true)
    } catch (err) {
      if (this.closed || this.task !== task) return
      this.filter()
      this.onError(err as Error)
    } finally {
      if (this.task === task) this.running = false
    }
  }

  private identified(hit: DirectoryHit): boolean {
    return this.platform !== 'baidu' || ((!this.owner && !hit.file.folder || !!hit.file.grant) &&
      hit.path.every((dir: DriveFile) => !!dir.grant))
  }

  private eligible(hit: DirectoryHit): boolean {
    const file = hit.file
    return this.identified(hit) && !file.space && !file.downloadBlocked && !hit.path.some((dir: DriveFile) => !!dir.downloadBlocked) &&
      (this.downloadable || !!file.download || this.platform === 'ilanzou' && file.folder)
  }

  private restorable(hit: DirectoryHit): boolean {
    return this.canRestore && !this.owner && !!this.session && this.identified(hit) && restorableHit(hit.path, [hit.file])
  }

  private copyable(hit: DirectoryHit): boolean {
    return this.canCopy && this.eligible(hit) && !hit.path.some((dir: DriveFile) => !!dir.restoreBlocked) &&
      (this.owner ? copySelection(hit.file, this.platform, hit.path) :
        !!this.session && shareCopySelection(hit.file, this.platform))
  }

  private allowed(name: string, hit: DirectoryHit): boolean {
    if (name === '转存') return this.restorable(hit)
    if (name === '复制到') return this.copyable(hit)
    return (name === '下载' || name === '下载到…') && this.eligible(hit)
  }

  private splitSelection(): boolean {
    const count = this.selectable.length
    return [this.downloads.length, this.restores.length, this.copies.length].some((n: number) => n > 0 && n < count)
  }

  private selectFor(name: string): void {
    if (this.adding || !this.picking || this.closed || !this.cache?.valid()) return
    if (name === '全选') this.chosen = this.chosen.length === this.selectable.length ? [] : this.selectable.slice()
    else if (name === '清空') this.chosen = []
    else if (name === '下载') this.chosen = this.downloads.slice()
    else if (name === '转存') this.chosen = this.restores.slice()
    else if (name === '复制到') this.chosen = this.copies.slice()
  }

  private endSelection(): boolean {
    if (!this.picking || this.closed) return false
    this.picking = false
    this.chosen = []
    this.selectable = []
    this.downloads = []
    this.restores = []
    this.copies = []
    return true
  }

  private begin(index: number = -1, selected?: DirectoryHit): void {
    if (this.adding || this.picking || this.closed || !this.cache?.valid() || (this.task && !this.task.valid())) return
    const available: number[] = []
    const downloads: number[] = []
    const restores: number[] = []
    const copies: number[] = []
    // A context menu may outlive the streaming order. A result belongs
    // to the exact row and breadcrumb used by that search, never its index.
    let chosen = selected ? -1 : index
    for (let i = 0; i < this.data.totalCount(); i++) {
      const hit = this.data.getData(i)
      if (selected && hit.file === selected.file && hit.path === selected.path) {
        if (chosen !== -1) { this.onError(new Error('搜索结果已变化，请重新选择')); return }
        chosen = i
      }
      const download = this.eligible(hit)
      const restore = this.restorable(hit)
      if (download || restore) available.push(i)
      if (download) downloads.push(i)
      if (restore) restores.push(i)
      if (download && this.copyable(hit)) copies.push(i)
    }
    if (selected && chosen < 0) { this.onError(new Error('搜索结果已变化，请重新选择')); return }
    if (!available.length || chosen >= 0 && !available.includes(chosen)) {
      this.onError(new Error('没有可操作的文件'))
      return
    }
    this.stop()
    touchFeedback()
    this.getUIContext().getFocusController().clearFocus()
    this.selectable = available
    this.downloads = downloads
    this.restores = restores
    this.copies = copies
    this.chosen = chosen >= 0 ? [chosen] : []
    this.picking = true
  }

  private toggle(index: number, hit: DirectoryHit): void {
    if (this.adding || this.closed || !this.picking || !this.selectable.includes(index)) return
    // Streamed appends keep the ListItem but rebuild its DirectoryHit wrapper.
    const current = this.data.getData(index)
    if (!current || current.file !== hit.file || current.path !== hit.path) return
    this.chosen = this.chosen.includes(index) ?
      this.chosen.filter((value: number) => value !== index) : this.chosen.concat([index])
  }

  private apply(name: string): void {
    if (this.adding || !this.picking || !this.chosen.length || this.closed) return
    try {
      if (!this.cache?.valid()) throw new Error('账号已变更，请重新搜索')
      const hits = this.chosen.map((i: number) => this.data.getData(i))
      // The menu selects a snapshot. Recheck every row at dispatch and
      // leave the complete selection intact if any item is no longer eligible.
      if (!hits.every((hit: DirectoryHit) => !!hit && this.allowed(name, hit))) {
        const verb = name === '转存' ? '转存' : name === '复制到' ? '复制' : '下载'
        throw new Error('部分项目不支持' + verb + '，请重新选择')
      }
      const selected = this.chosen
      this.batch(name, directorySelection(hits), () => {
        if (!this.closed && this.picking && this.chosen === selected && this.cache?.valid()) this.endSelection()
      })
    } catch (err) { this.onError(err as Error) }
  }

  private open(name: string, hit: DirectoryHit): void {
    if (this.adding || this.closed || this.picking || !this.cache?.valid() || (this.task && !this.task.valid())) return
    if (['下载', '下载到…', '转存', '复制到'].includes(name) && !this.allowed(name, hit)) return
    if (['移动', '分享', '重命名', '删除'].includes(name) &&
      (!this.owner || !this.manageAction(name, hit.path, hit.file))) return
    if (['播放', '预览', '下载可播放版本', '复制下载链接'].includes(name) &&
      (hit.file.folder || !this.eligible(hit))) return
    if (name === '复制名称') { this.choose(name, hit.path, hit.file); return }
    if (!this.identified(hit)) {
      this.onError(new Error('百度网盘未返回文件编号，请刷新原目录'))
      return
    }
    this.stop()
    this.choose(name, hit.path, hit.file)
  }

  private showHistory(): void {
    this.terms = this.recent.list()
    this.historyMode = this.recent.mode()
    this.allowLocal = !!this.owner && !this.session && this.recent.canSave()
  }

  private async changeHistory(task: Promise<void>, failure: string): Promise<void> {
    const round = ++this.historyRound
    this.historyBusy = true
    this.historyPending = task
    this.terms = []
    try { await task }
    catch {
      if (!this.closed && round === this.historyRound) this.getUIContext().getPromptAction().showToast({ message: failure })
    } finally {
      if (!this.closed && round === this.historyRound) {
        this.historyPending = undefined
        this.historyBusy = false
        this.showHistory()
      }
    }
  }

  private readHistory(): void {
    this.changeHistory(this.recent.open(this.path, this.everywhere), '未能读取本机搜索记录')
  }

  private chooseHistory(mode: string): void {
    if (this.closed || this.picking || this.historyBusy || (mode === '保存在本机' && !this.allowLocal)) return
    this.changeHistory(this.recent.choose(mode), '本机保存设置未确认，已暂停记录，请重新打开搜索')
  }

  private saveHistory(): void {
    this.showHistory()
    const round = this.historyRound
    this.recent.save().catch(() => {
      if (this.closed || this.historyRound !== round) return
      this.getUIContext().getPromptAction().showToast({ message: '未能更新本机搜索记录' })
      this.readHistory()
    })
  }

  private async rememberTerm(word: string): Promise<void> {
    const round = this.historyRound
    if (this.historyPending) {
      try { await this.historyPending } catch { return }
    }
    if (this.closed || round !== this.historyRound || !this.recent.isEnabled()) return
    this.recent.add(word)
    this.saveHistory()
  }

  private useTerm(term: string): void {
    if (this.closed || this.picking || this.historyBusy) return
    this.showHistory()
    if (!this.terms.includes(term)) return
    this.word = term
    this.filter()
    this.submit()
  }

  private removeTerm(term: string = ''): void {
    if (this.closed || this.picking || this.historyBusy) return
    if (term) this.recent.remove(term)
    else this.recent.clear()
    this.saveHistory()
  }

  @Builder
  private termMenu(term: string) {
    Menu() {
      MenuItem({ content: '删除此条记录', symbolEndIcon: fileCommandIcon('删除', $r('sys.symbol.trash')) })
        .contentFontColor($r('app.color.danger')).onClick(() => this.removeTerm(term))
    }
  }

  @Builder
  private historyMenu() {
    Menu() {
      MenuItem({ content: '关闭' }).selected(this.historyMode === '关闭').selectIcon(true)
        .onClick(() => this.chooseHistory('关闭'))
      MenuItem({ content: '仅本次' }).selected(this.historyMode === '仅本次').selectIcon(true)
        .onClick(() => this.chooseHistory('仅本次'))
      if (this.allowLocal) {
        MenuItem({ content: '保存在本机' }).selected(this.historyMode === '保存在本机').selectIcon(true)
          .onClick(() => this.chooseHistory('保存在本机'))
      }
      if (this.terms.length) {
        MenuItemGroup() {
          MenuItem({ content: '清空记录', symbolEndIcon: fileCommandIcon('删除', $r('sys.symbol.trash')) })
            .contentFontColor($r('app.color.danger')).onClick(() => this.removeTerm())
        }
      }
    }
  }

  @Builder
  private command(name: string, icon: Resource, hit: DirectoryHit) {
    MenuItem({ content: name === '定位' ? '打开所在目录' : name, symbolEndIcon: fileCommandIcon(name, icon) })
      .contentFontColor(name === '删除' ? $r('app.color.danger') : $r('app.color.ink'))
      .onClick(() => this.open(name, hit))
  }

  private locationBelowShortcuts(hit: DirectoryHit): boolean {
    if (this.owner) return this.manageAction('移动', hit.path, hit.file)
    return this.copyable(hit) && this.restorable(hit)
  }

  @Builder
  private shortcut(name: string, icon: Resource, hit: DirectoryHit) {
    ActionTile({ title: name, icon, menu: true, action: () => this.open(name, hit) }).layoutWeight(1)
  }

  @Builder
  private shortcuts(hit: DirectoryHit) {
    Row() {
      if (this.owner) {
        if (this.manageAction('分享', hit.path, hit.file)) { this.shortcut('分享', $r('sys.symbol.share'), hit) }
        if (this.copyable(hit)) { this.shortcut('复制到', $r('sys.symbol.plus_square_on_square'), hit) }
        else if (this.eligible(hit)) { this.shortcut('下载', $r('sys.symbol.arrow_down_circle'), hit) }
        if (this.manageAction('移动', hit.path, hit.file)) { this.shortcut('移动', $r('sys.symbol.arrow_right_folder_circle'), hit) }
      } else {
        if (this.eligible(hit)) { this.shortcut('下载', $r('sys.symbol.arrow_down_circle'), hit) }
        if (this.restorable(hit)) { this.shortcut('转存', $r('sys.symbol.folder_badge_plus'), hit) }
        if (this.copyable(hit)) { this.shortcut('复制到', $r('sys.symbol.plus_square_on_square'), hit) }
      }
      if (!this.locationBelowShortcuts(hit)) { this.shortcut('定位', $r('sys.symbol.folder'), hit) }
    }.width('100%').height(54)
  }

  @Builder
  private menu(hit: DirectoryHit, index: number) {
    Menu() {
      if (this.identified(hit)) { MenuItem(this.shortcuts(hit)) }
      MenuItemGroup() {
        if (this.eligible(hit)) {
          if (this.owner && this.copyable(hit)) { this.command('下载', $r('sys.symbol.arrow_down_circle'), hit) }
          if (canSelectFolder()) { this.command('下载到…', $r('sys.symbol.folder'), hit) }
          if (canCopyDownload(this.platform, !!this.owner, hit.file)) {
            this.command('复制下载链接', $r('sys.symbol.link'), hit)
          }
          if (this.platform === 'uc' && (this.owner || (this.canUcShare && !hit.file.restoreBlocked)) && ucVideo(hit.file)) {
            this.command('下载可播放版本', $r('sys.symbol.film'), hit)
          }
          if (!hit.file.folder && kind(hit.file.name) !== 'file') {
            this.command(kind(hit.file.name) === 'media' ? '播放' : '预览', $r('sys.symbol.eye'), hit)
          }
        }
        if (this.locationBelowShortcuts(hit)) { this.command('定位', $r('sys.symbol.folder'), hit) }
        if (this.favoriteAction(hit.path, hit.file) === '收藏') {
          this.command('收藏', $r('sys.symbol.star'), hit)
        } else if (this.favoriteAction(hit.path, hit.file) === '取消收藏') {
          this.command('取消收藏', $r('sys.symbol.star_fill'), hit)
        }
        if (this.eligible(hit) || this.restorable(hit)) {
          MenuItem({ content: '多选', symbolEndIcon: fileCommandIcon('多选', $r('sys.symbol.checkmark_circle')) })
            .onClick(() => this.begin(index, hit))
        }
        this.command('复制名称', $r('sys.symbol.doc_text_on_doc_text'), hit)
        if (this.manageAction('重命名', hit.path, hit.file)) { this.command('重命名', $r('sys.symbol.rename'), hit) }
      }
      if (this.identified(hit)) {
        MenuItemGroup() {
          this.command('详情', $r('sys.symbol.doc_text'), hit)
          if (this.manageAction('删除', hit.path, hit.file)) { this.command('删除', $r('sys.symbol.trash'), hit) }
        }
      }
    }.width(FILE_MENU_WIDTH)
  }

  @Builder
  private downloadMenu() {
    Menu() {
      MenuItem({ content: '下载到…', symbolEndIcon: fileCommandIcon('下载到…', $r('sys.symbol.folder')) })
        .enabled(!!this.chosen.length && !!this.downloads.length).onClick(() => this.apply('下载到…'))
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
            .onClick(() => this.picking ? this.toggle(index, hit) : this.open('定位', hit))
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (this.picking) {
        Checkbox().width(20).height(20).margin({ left: 8, right: 8 }).select(this.chosen.includes(index))
          .enabled(this.eligible(hit) || this.restorable(hit)).hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
      } else if (hit.file.folder) {
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('app.color.files_chevron')])
      }
    }.padding({ top: 9, bottom: 9, left: 16, right: 16 }).width('100%').constraintSize({ minHeight: 60 })
      .attributeModifier(rowPress).accessibilityChecked(this.picking ? this.chosen.includes(index) : undefined)
      .onClick(() => this.picking ? this.toggle(index, hit) : this.open('打开', hit))
  }

  @Builder
  private scopeMenu() {
    Menu() {
      MenuItem({ content: '全部文件' }).onClick(() => this.scope(true))
      MenuItem({ content: '当前文件夹' }).onClick(() => this.scope(false))
    }
  }

  private scope(all: boolean): void {
    if (this.closed || this.everywhere === all) return
    this.cache?.clear()
    this.everywhere = all
    this.readHistory()
    this.filter()
    this.submit()
  }

  @Builder
  private selectionMenu() {
    Menu() {
      if (this.downloads.length) {
        MenuItem({ content: '全选可下载项（' + this.downloads.length + '）' }).onClick(() => this.selectFor('下载'))
      }
      if (this.restores.length) {
        MenuItem({ content: '全选可转存项（' + this.restores.length + '）' }).onClick(() => this.selectFor('转存'))
      }
      if (this.copies.length) {
        MenuItem({ content: '全选可复制项（' + this.copies.length + '）' }).onClick(() => this.selectFor('复制到'))
      }
      if (this.chosen.length) {
        MenuItem({ content: '清空选择' }).onClick(() => this.selectFor('清空'))
      }
    }
  }

  @Builder
  private selectionHeader() {
    Row({ space: 10 }) {
      FileAction({ title: this.adding ? '停止添加' : '取消多选', stopping: this.adding,
        icon: $r('sys.symbol.xmark'), action: () => this.cancelAction() })
      Text('已选择 ' + this.chosen.length + ' 项').layoutWeight(1).fontSize(18).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.ink')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.splitSelection()) {
        Button({ stateEffect: !supportsPressLight(), type: ButtonType.Capsule }) {
          Row({ space: 4 }) {
            Text('全选').fontSize(14).fontWeight(FontWeight.Medium).maxFontScale(1.25).fontColor($r('app.color.ink'))
            SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('app.color.ink')])
          }
        }.attributeModifier(fixedLight).height(40).padding({ left: 16, right: 16 })
          .backgroundColor(Color.Transparent).backgroundEffect(fileMaterial())
          .borderRadius(20).shadow(ShadowStyle.OUTER_DEFAULT_XS)
          .enabled(!this.adding).accessibilityText('按操作全选').bindMenu(this.selectionMenu())
      } else {
        FileAction({ title: this.chosen.length === this.selectable.length ? '取消全选' : '全选', pill: true,
          active: !this.adding, action: () => this.selectFor('全选') })
      }
    }.height(56).padding({ left: 16, right: 16 }).width('100%')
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
  private issueCard(issue: DirectoryIssue) {
    Column({ space: 6 }) {
      Text(issue.location).fontSize(16).fontColor($r('app.color.ink'))
      Text(issue.reason).fontSize(14).fontColor($r('app.color.muted'))
    }.alignItems(HorizontalAlign.Start).padding(16).width('100%').borderRadius(16)
      .backgroundColor($r('app.color.surface'))
  }

  @Builder
  private retrySearch() {
    Button('重新搜索').attributeModifier(pressLight).width('100%').height(44).enabled(!this.running)
      .onClick(() => {
        this.issuesOpen = false
        if (this.cache?.valid()) this.submit(true, this.localResult)
      })
  }

  @Builder
  private issueList() {
    if (this.compactIssues) {
      Column({ space: 12 }) {
        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.issues, (issue: DirectoryIssue) => {
              this.issueCard(issue)
            }, (issue: DirectoryIssue, index: number) => index + ':' + issue.location + issue.reason)
          }.width('100%')
        }.width('100%').constraintSize({ maxHeight: 320 })
          .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
        this.retrySearch()
      }.padding({ top: 8, left: 16, right: 16, bottom: 24 }).width('100%')
    } else {
      Column({ space: 12 }) {
        List({ space: 8 }) {
          ForEach(this.issues, (issue: DirectoryIssue) => {
            ListItem() { this.issueCard(issue) }
          }, (issue: DirectoryIssue, index: number) => index + ':' + issue.location + issue.reason)
          if (this.issueCount > this.issues.length) {
            ListItem() {
              Text('共 ' + this.issueCount + ' 个问题，仅显示前 ' + this.issues.length + ' 个')
                .fontSize(13).fontColor($r('app.color.muted')).width('100%').textAlign(TextAlign.Center)
            }
          }
        }.layoutWeight(1).width('100%')
        this.retrySearch()
      }.padding({ top: 8, left: 16, right: 16, bottom: 24 }).width('100%').height('100%')
    }
  }

  @Builder
  private searchHeader() {
    Row({ space: 8 }) {
      FileAction({ title: this.adding ? '停止添加' : this.running ? '停止搜索' : '取消',
        icon: $r('sys.symbol.xmark'), stopping: this.adding || this.running, action: () => this.cancelAction() })
      Search({ placeholder: this.everywhere ? '搜索全部文件' : '搜索当前文件夹', value: this.word }).height(40).layoutWeight(1).defaultFocus(true)
        .maxLength(120).backgroundColor($r('app.color.files_glass')).enabled(!this.adding)
        .onChange((v: string) => { this.word = v; this.filter() }).onSubmit(() => { this.submit() })
      if (!this.running && this.total > 1) {
        Button({ stateEffect: !supportsPressLight(), type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.sort')).fontSize(22).fontColor([$r('app.color.ink')])
            .rotate({ angle: this.reverse ? 0 : 180 })
        }.attributeModifier(fixedLight).width(40).height(40)
          .backgroundColor(Color.Transparent).backgroundEffect(fileMaterial()).borderRadius(20).shadow(ShadowStyle.OUTER_DEFAULT_XS)
          .enabled(!this.adding).accessibilityText('排序，' + this.order + (this.reverse ? '降序' : '升序')).bindMenu(this.orderMenu())
      }
      Button({ stateEffect: !supportsPressLight(), type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.clock')).fontSize(22).fontColor([$r('app.color.ink')])
      }.attributeModifier(fixedLight).width(40).height(40)
        .backgroundColor(Color.Transparent).backgroundEffect(fileMaterial()).borderRadius(20).shadow(ShadowStyle.OUTER_DEFAULT_XS)
        .enabled(!this.adding && !this.historyBusy).accessibilityText('搜索记录，' + this.historyMode).bindMenu(this.historyMenu())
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
      .enabled(!this.adding)
    if (!this.running && !this.word && this.terms.length && !this.status) {
      Scroll() {
        Row({ space: 8 }) {
          ForEach(this.terms, (term: string) => {
            Button(term).fontSize(14).height(36).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft'))
              .constraintSize({ maxWidth: 200 }).attributeModifier(pressLight)
              .accessibilityDescription('长按删除此条搜索记录').onClick(() => this.useTerm(term))
              .bindContextMenu(this.termMenu(term), ResponseType.LongPress, longPressMenu())
          })
        }.padding({ left: 16, right: 16 })
      }.height(44).scrollable(ScrollDirection.Horizontal).width('100%').align(Alignment.Start).scrollBar(BarState.Off)
        .enabled(!this.adding)
    }
    if (!this.running && (this.word.trim() || this.type !== '全部' || this.refreshLocal || this.status)) {
      Row({ space: 8 }) {
        if (this.issueCount) {
          Button() {
            Row({ space: 4 }) {
              Text(this.total + ' 项 · ' + this.issueCount + ' 个问题').fontSize(13).fontColor($r('app.color.link'))
                .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(13).fontColor([$r('app.color.link')])
            }
          }.layoutWeight(1).height(40).padding(0).backgroundColor(Color.Transparent).attributeModifier(pressLight)
            .accessibilityText('查看搜索问题，共 ' + this.issueCount + ' 个').onClick(() => this.showIssues())
        } else {
          Text(this.status || (this.refreshLocal ? (this.partial ? '搜索将读取完整目录' : '当前目录需刷新') : '本目录 ' + this.total + ' 项'))
            .fontColor($r('app.color.muted')).fontSize(13).layoutWeight(1).maxLines(2)
        }
        if (this.refreshLocal) {
          FileAction({ title: '刷新本目录', icon: $r('sys.symbol.arrow_clockwise'), action: () => this.filter(true) })
        } else if (this.status) {
          FileAction({ title: '刷新搜索结果', icon: $r('sys.symbol.arrow_clockwise'), action: () => this.submit(true, this.localResult) })
        }
        if (this.total) {
          FileAction({ title: '多选', icon: $r('sys.symbol.checkmark_circle'), action: () => this.begin() })
        }
        if (this.word.trim() || this.type !== '全部') {
          Button(this.status ? '仅看本目录' : this.everywhere ? '搜索全部' : '搜索子目录')
            .attributeModifier(pressLight).height(36).fontSize(14).fontColor($r('app.color.link'))
            .backgroundColor(Color.Transparent).onClick(() => {
              if (this.status) this.filter(true)
              else this.submit()
            })
        }
      }.width('100%').padding({ left: 16, right: 8 }).height(44).enabled(!this.adding)
    }
  }

  build() {
    Column() {
      if (this.picking) { this.selectionHeader() }
      else { this.searchHeader() }
      List({ scroller: this.scroller }) {
        if (!this.running && !this.total) {
          ListItem() {
            EmptyList({ label: this.refreshLocal ? '刷新后可查看当前目录' :
              !this.word.trim() && this.type === '全部' && !this.status ? '目录为空' : '没有匹配的文件' })
          }
        }
        LazyForEach(this.data, (hit: DirectoryHit, index: number) => {
          ListItem() {
            if (this.picking) { this.result(hit, index) }
            else {
              Column() { this.result(hit, index) }.width('100%')
                .bindContextMenu(this.menu(hit, index), ResponseType.LongPress,
                  fileMenuOptions())
            }
          }
        }, (_hit: DirectoryHit, index: number) => this.data.key(index))
      }.width('100%').layoutWeight(1).divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'),
        startMargin: 66, endMargin: 16 }).contentEndOffset(16).enabled(!this.adding)
      if (this.picking) {
        Row({ space: 32 }) {
          if (canSelectFolder()) {
            FileAction({ title: '下载', icon: $r('sys.symbol.arrow_down_circle'), active: !!this.chosen.length && !!this.downloads.length,
              action: () => this.apply('下载') })
              .accessibilityDescription('长按选择下载位置')
              .bindContextMenu(this.downloadMenu(), ResponseType.LongPress, longPressMenu(Placement.Top))
          } else {
            FileAction({ title: '下载', icon: $r('sys.symbol.arrow_down_circle'), active: !!this.chosen.length && !!this.downloads.length,
              action: () => this.apply('下载') })
          }
          if (this.canRestore) {
            FileAction({ title: '转存', icon: $r('sys.symbol.folder_badge_plus'), active: !!this.chosen.length && !!this.restores.length,
              action: () => this.apply('转存') })
          }
          if (this.canCopy) {
            FileAction({ title: '复制到', icon: $r('sys.symbol.plus_square_on_square'), active: !!this.chosen.length && !!this.copies.length,
              action: () => this.apply('复制到') })
          }
        }.width('100%').height(64).justifyContent(FlexAlign.Center).enabled(!this.adding)
      }
    }.width('100%').height('100%')
      .bindSheet($$this.issuesOpen, this.issueList(), { systemMaterial: sheetMaterial(),
        height: this.compactIssues ? SheetSize.FIT_CONTENT : '65%',
        detents: this.compactIssues ? [SheetSize.FIT_CONTENT] : ['65%', SheetSize.LARGE],
        title: { title: '搜索问题' }, showClose: true })
  }
}
