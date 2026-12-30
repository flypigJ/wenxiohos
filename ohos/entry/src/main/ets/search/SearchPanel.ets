import { longPressMenu } from '../core/SystemMaterial'
import { driveIcon } from '../core/DriveIcons'
import { classify, hostOf } from '../core/Links'
import { offlineCatalog } from './BuiltIn'
import { touchFeedback } from '../core/Feedback'
import { SearchFlow, SearchJob, SearchRow, searchTerm, sourcesFor } from './SearchFlow'
import { pressLight, rowPress } from '../core/TouchLight'
import { IconAction, Sections } from '../core/Controls'
import { preferences } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { pasteboard } from '@kit.BasicServicesKit'
import { SearchClient } from './SearchClient'
import { SEARCH_BATCH, SearchHealth } from './SearchProbe'
import { filterHits, readSources, searchSharePass, SearchHit, Source } from './Lookup'

type SourceMode = 'saved' | 'first' | 'available' | 'switches'

interface SourceGroup {
  title: string
  rows: Source[]
  mode: SourceMode
}

@Component
struct SearchChip {
  @Prop label: string = ''
  @Prop target: string = ''
  @Prop selected: boolean = false
  tap: () => void = () => {}

  build() {
    Button(this.label, { type: ButtonType.Capsule }).attributeModifier(pressLight).height(40).fontSize(14).fontWeight(FontWeight.Medium)
      .backgroundColor(this.selected ? '#0A59F7' : $r('app.color.soft'))
      .fontColor(this.selected ? Color.White : $r('app.color.link'))
      .padding({ left: 14, right: 14 }).accessibilityText(this.target ? this.label + '，' + this.target : this.label)
      .onClick(() => this.tap())
  }
}

@Component
export struct SearchPanel {
  @Prop initialTerm: string = ''
  onClose: () => void = () => {}
  onBackReady: (handler: (() => boolean) | undefined) => void = () => {}
  onLink: (url: string) => void = () => {}
  @State private term: string = ''
  @State private wide: boolean = false
  @State private channel: number = 0
  @State private found: SearchRow[] = []
  @State private canLoad: boolean = false
  @State private saving: boolean = false
  private readonly builtInRules: Source[] = offlineCatalog()
  private flow: SearchFlow = new SearchFlow()
  private scroller: Scroller = new Scroller()
  private disposed: boolean = false
  @State private rules: Source[] = []
  @State private disabled: string[] = []
  @State private remember: boolean = false
  @State private recent: string[] = []
  @State private pending: Source[] = []
  @State private catalog: boolean = false
  @State private loading: boolean = false
  @State private advanced: boolean = false
  @State private pasting: boolean = false
  private editorFromCatalog: boolean = false
  @State private positive: string = ''
  @State private negative: string = ''
  @State private domain: string = ''
  @State private preferNative: boolean = true
  @State private checks: boolean = false
  @State private checking: boolean = false
  @State private healthFilter: number = SearchHealth.Unchecked
  private healthLabels: string[] = ['全部', '有效', '无法检测', '失效']
  @State private custom: string = ''
  @State private status: string = ''
  @State private note: string = ''
  @State private current: string = ''
  @State private failed: string[] = []
  private client: SearchClient = new SearchClient()
  private store?: preferences.Preferences
  private serial: number = 0

  private back(): boolean {
    if (!this.catalog && this.saving) this.stop()
    if (this.catalog) {
      if (this.pasting && this.editorFromCatalog) this.catalogFor()
      else this.leaveCatalog()
      return true
    }
    if (this.advanced) { this.advanced = false; return true }
    return false
  }

  private leaveCatalog(): void {
    this.stop()
    this.catalog = false
    this.pasting = false
    this.editorFromCatalog = false
  }

  aboutToAppear(): void {
    this.disposed = false
    this.term = searchTerm(this.initialTerm)
    this.onBackReady(() => this.back())
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
      this.store = preferences.getPreferencesSync(ctx, { name: 'wenxi_public_sources' })
      const value = this.store.getSync('rules', '') as string
      if (value) this.rules = readSources(value)
      const disabled = this.store.getSync('disabled', []) as string[]
      if (Array.isArray(disabled)) this.disabled = disabled
      this.remember = this.store.getSync('remember', false) as boolean
      const recent = this.store.getSync('recent', []) as string[]
      if (this.remember && Array.isArray(recent)) this.recent = recent.slice(0, 12)
    } catch (_) {
      this.note = '无法读取本机规则，可重新选择来源'
    }
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.onBackReady(undefined)
    this.stop()
  }

  private stop(): void {
    this.serial++
    this.client.cancel()
    if (this.loading && !this.catalog) {
      this.flow.stop()
      this.failed = this.flow.failures()
      this.canLoad = this.flow.canLoad()
      this.found = this.flow.ordered(this.preferNative)
      this.status = this.checking ? '已停止检测' : '已停止搜索'
    }
    this.checking = false
    this.loading = false
  }

  private reset(): void {
    this.stop()
    this.flow.clear()
    this.canLoad = false
    this.found = []
    this.status = ''
    this.current = ''
    this.domain = ''
    this.healthFilter = SearchHealth.Unchecked
    this.failed = []
  }

  private editTerm(next: string): void {
    if (this.saving && next !== this.term) this.stop()
    if (this.current && next.trim() !== this.current) {
      this.checks = false
      this.reset()
      this.toTop()
    }
    this.term = next
    if (!this.current) this.status = ''
  }

  private toTop(): void {
    try { this.scroller.scrollEdge(Edge.Top) } catch {}
  }

  private hasFilter(): boolean {
    return !!(this.positive.trim() || this.negative.trim() || this.domain || this.healthFilter)
  }

  private clearFilters(): void {
    this.positive = ''
    this.negative = ''
    this.domain = ''
    this.healthFilter = SearchHealth.Unchecked
    this.toTop()
  }

  private setHistory(on: boolean, next: string[]): void {
    this.remember = on
    this.recent = on ? next.slice(0, 12) : []
    try {
      this.store?.putSync('remember', on)
      this.store?.putSync('recent', this.recent)
      this.store?.flush().catch(() => { this.status = '未能保存搜索历史' })
    } catch { this.status = '未能保存搜索历史' }
  }

  private toggle(key: string, on: boolean): void {
    if (this.saving || this.disposed || this.disabled.includes(key) === !on) return
    if (!this.catalog && (this.loading || this.current || !this.selected().length)) return
    if (!sourcesFor(this.rules, this.channel).some((s: Source) => s.key === key)) return
    const first = on && !this.selected().length
    this.reset()
    this.disabled = on ? this.disabled.filter((s: string) => s !== key) : this.disabled.concat([key])
    if (first) this.leaveCatalog()
    try {
      this.store?.putSync('disabled', this.disabled)
      this.store?.flush().catch(() => { this.note = '未能保存来源状态' })
    } catch { this.note = '未能保存来源状态' }
  }

  private selected(): Source[] {
    return this.rules.filter((s: Source) => !this.disabled.includes(s.key) && s.kind === (this.channel === 0 ? 'disk' : 'magnet'))
  }

  private available(): Source[] {
    return sourcesFor(this.pending, this.channel).filter((row: Source) =>
      !this.rules.some((saved: Source) => JSON.stringify(saved) === JSON.stringify(row)))
  }

  private catalogFor(paste: boolean = false): void {
    this.stop()
    this.editorFromCatalog = paste && this.catalog
    this.catalog = true
    this.pasting = paste
    this.note = ''
    if (!paste && !this.pending.length) this.pending = this.builtInRules.slice()
  }

  private filtered(): SearchRow[] {
    const rows = filterHits(this.found, this.positive, this.negative, this.domain)
    return this.healthFilter ? rows.filter((row: SearchRow) => row.health === this.healthFilter) : rows
  }

  private setPreferred(value: boolean): void {
    this.preferNative = value
    this.found = this.flow.ordered(value, this.found.length)
  }

  private setChecks(value: boolean): void {
    if (this.channel !== 0 || this.catalog || this.disposed) return
    if (!value && this.checking) this.stop()
    if (this.loading) return
    this.checks = value
    if (value && this.found.length) this.run([])
  }

  private unchecked(): boolean {
    return this.found.some((row: SearchRow) => row.health === SearchHealth.Unchecked)
  }

  private hasChecks(): boolean {
    return this.found.some((row: SearchRow) => row.health !== SearchHealth.Unchecked)
  }

  private async inspect(client: SearchClient, id: number, offset: number, end: number): Promise<void> {
    if (id !== this.serial) return
    const pinned = this.found.length
    const rows = this.flow.rows.slice(offset, end)
    this.checking = true
    this.status = '正在检测公开链接'
    await client.inspect(rows, (row: SearchRow, health: SearchHealth) => {
      if (id === this.serial) this.flow.settle(row, health, pinned)
    }, (count: number) => {
      if (id !== this.serial) return
      this.found = this.flow.ordered(this.preferNative, Math.max(pinned, offset + count))
      this.status = '正在检测 ' + (offset + count) + ' / ' + this.flow.rows.length
    })
  }

  private domains(): string[] {
    const unique: Set<string> = new Set<string>()
    for (const row of this.found) {
      const host = row.link.split('/')[2]
      if (host) unique.add(host)
    }
    return Array.from(unique)
  }

  private quickSearch(rule: Source): boolean {
    return !!searchTerm(this.term) && !this.selected().length && !this.rules.some((s: Source) => s.key === rule.key)
  }

  private firstChoices(): Source[] {
    return sourcesFor(this.builtInRules, this.channel).filter((rule: Source) =>
      !this.rules.some((saved: Source) => saved.key === rule.key))
  }

  private async pickFirst(rule: Source, andSearch: boolean): Promise<void> {
    if (this.catalog || this.disposed || this.saving || this.selected().length || (andSearch && !searchTerm(this.term))) return
    // A locally configured endpoint can share a key with a built-in rule.
    // Activate only the exact rule the user saw, never replace it by key.
    const rows = sourcesFor(this.rules, this.channel).concat(this.firstChoices())
    const fingerprint = JSON.stringify(rule)
    if (!rows.some((item: Source) => JSON.stringify(item) === fingerprint)) return
    await this.persistSource(rule, false, andSearch)
  }

  private async save(rule: Source, remove: boolean, andSearch: boolean = false): Promise<void> {
    if (this.saving || this.disposed || !this.catalog) return
    const fingerprint = JSON.stringify(rule)
    const rows = remove ? sourcesFor(this.rules, this.channel) : this.available()
    if (!rows.some((s: Source) => JSON.stringify(s) === fingerprint)) return
    if (andSearch && (remove || !this.quickSearch(rule))) return
    await this.persistSource(rule, remove, andSearch)
  }

  private async persistSource(rule: Source, remove: boolean, andSearch: boolean): Promise<void> {
    const catalog = this.catalog
    const fingerprint = JSON.stringify(rule)
    const term = searchTerm(this.term)
    const first = !remove && !this.selected().length
    const next = this.rules.slice()
    const index = next.findIndex((saved: Source) => saved.key === rule.key)
    if (remove) {
      if (index < 0) return
      next.splice(index, 1)
    } else if (index >= 0) next[index] = rule
    else next.push(rule)
    const text = JSON.stringify({ rules: next })
    if (text.length > 24000 || next.length > 32) {
      if (catalog) this.note = '本机规则已达上限，请先移除部分来源'
      else this.status = '本机规则已达上限，请先在来源管理中移除部分来源'
      return
    }
    this.reset()
    const id = this.serial
    this.saving = true
    this.rules = next
    this.disabled = this.disabled.filter((key: string) => key !== rule.key)
    try {
      if (!this.store) throw new Error('存储不可用')
      this.store.putSync('rules', text)
      this.store.putSync('disabled', this.disabled)
      await this.store.flush()
      if (this.disposed || id !== this.serial || this.catalog !== catalog) return
      this.note = remove ? '已移除 ' + rule.name : '已启用 ' + rule.name
      const selected = this.selected()
      if (first && selected.length === 1 && JSON.stringify(selected[0]) === fingerprint) {
        if (catalog) this.leaveCatalog()
        if (andSearch && term === searchTerm(this.term)) this.submit(term)
      }
    } catch (_) {
      if (id !== this.serial || this.disposed) return
      if (catalog) this.note = '更改仅本次生效，未能保存到本机'
      else this.status = '仅本次启用，未能保存到本机'
    } finally { this.saving = false }
  }

  private preview(value: string): void {
    try {
      this.pending = readSources(value)
      const count = this.available().length
      this.note = count ? '可添加 ' + count + ' 个来源' : this.pending.length ?
        '此分类没有可新增的来源' : '未找到可用规则，请检查格式和域名'
      if (count) this.pasting = false
    } catch (_) {
      this.note = '未能读取规则，请检查 JSON 格式'
      this.pending = []
    }
  }

  private async pasteRules(): Promise<void> {
    if (this.disposed || this.saving) return
    const fromCatalog = this.catalog
    this.catalogFor()
    const id = this.serial
    this.pending = []
    this.custom = ''
    try {
      const data = await pasteboard.getSystemPasteboard().getData()
      if (this.disposed || id !== this.serial || !this.catalog) return
      this.preview(data.getPrimaryText() || '')
    } catch (_) {
      if (this.disposed || id !== this.serial || !this.catalog) return
      this.note = '请在输入框中长按粘贴规则'
      this.editorFromCatalog = fromCatalog
      this.pasting = true
    }
  }

  private builtIns(): void {
    this.stop()
    this.catalog = true
    this.pasting = false
    this.pending = this.builtInRules.slice()
    this.note = this.available().length ? '' : '此分类的内置来源均已添加'
  }

  private submit(value: string): void {
    if (this.disposed || this.catalog || this.loading && this.current === value.trim()) return
    this.editTerm(value)
    const term = searchTerm(value)
    if (!term) {
      this.status = '请输入 1 至 120 个字符的关键词'
      return
    }
    const sources = this.selected()
    // First-use choices are already visible below the search field.
    if (!sources.length) return
    this.reset()
    this.toTop()
    if (this.remember) this.setHistory(true, [term].concat(this.recent.filter((word: string) => word !== term)))
    this.current = term
    this.run(this.flow.start(term, sources))
  }

  private more(retry: boolean): void {
    if (this.loading || this.disposed || this.catalog || !this.current || this.current !== this.term.trim()) return
    this.run(this.flow.take(retry))
  }

  private async run(jobs: SearchJob[]): Promise<void> {
    const inspect = this.channel === 0 && this.checks
    if (!jobs.length && (!inspect || !this.unchecked())) return
    const id = ++this.serial
    const client = new SearchClient()
    this.client = client
    this.loading = true
    this.canLoad = false
    this.failed = this.flow.failures()
    let completed = 0
    this.status = '正在搜索'
    try {
      // Serialize the check batches, not the source requests. Earlier rows
      // become visible while a slower source is still searching.
      let queued: Promise<void> = Promise.resolve()
      await client.run(jobs, this.current, (job: SearchJob, rows: SearchHit[], ok: boolean) => {
        const offset = this.flow.rows.length
        const previousCodes = this.flow.codeUpdates
        if (id !== this.serial || !this.flow.receive(job, rows, ok)) return
        completed++
        const end = this.flow.rows.length
        if (inspect && end > offset) queued = queued.then(() => this.inspect(client, id, offset, end))
        if (previousCodes !== this.flow.codeUpdates || (!inspect && end > offset)) {
          this.found = this.flow.ordered(this.preferNative, inspect ? this.found.length : end)
        }
        this.status = '正在搜索 ' + completed + ' / ' + jobs.length
      })
      if (!jobs.length) await this.inspect(client, id, 0, this.flow.rows.length)
      else await queued
    } catch {
      client.cancel()
      if (id === this.serial) this.flow.stop()
    } finally {
      if (id === this.serial) {
        this.loading = false
        this.checking = false
        if (this.found.length !== this.flow.rows.length) this.found = this.flow.ordered(this.preferNative)
        this.failed = this.flow.failures()
        this.canLoad = this.flow.canLoad()
        this.status = this.found.length ? '共 ' + this.found.length + ' 条' :
          (this.failed.length ? '搜索未完成' : '没有找到相关资源')
      }
    }
  }

  private active(row: SearchRow): boolean {
    return !this.disposed && !this.catalog && this.flow.canOpen(row, this.term) &&
      (!this.healthFilter || row.health === this.healthFilter) &&
      filterHits([row], this.positive, this.negative, this.domain).length === 1
  }

  private choose(row: SearchRow): void {
    if (this.active(row)) this.onLink(this.raw(row))
  }

  private raw(row: SearchHit): string {
    if (!row.pass || searchSharePass(row.link, '') === row.pass) return row.link
    return row.link + ' 提取码: ' + row.pass
  }

  private async copy(row: SearchRow): Promise<void> {
    if (!this.active(row)) return
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.raw(row)))
      touchFeedback()
      this.getUIContext().getPromptAction().showToast({ message: '已复制' })
    } catch (_) {
      this.status = '无法写入剪贴板'
    }
  }

  private async open(row: SearchRow): Promise<void> {
    if (!this.active(row)) return
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
      await ctx.startAbility({ action: 'ohos.want.action.viewData', uri: row.link })
    } catch (_) {
      this.status = '未找到可以打开该链接的应用'
    }
  }

  private confirmRemoval(rule: Source): void {
    this.getUIContext().showAlertDialog({
      title: '移除“' + rule.name + '”？',
      message: '移除后可重新添加。仅想暂停使用，请关闭这个来源。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移除', fontColor: $r('app.color.warning'), action: () => { this.save(rule, true) } }
    })
  }

  @Builder
  ruleActions() {
    Row({ space: 8 }) {
      if (this.catalog) {
        SearchChip({ label: '内置来源', tap: () => this.builtIns() })
      } else {
        Text('导入来源').fontSize(15).fontColor($r('app.color.ink')).layoutWeight(1)
      }
      PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
        .height(40).fontSize(14).backgroundColor('#0A59F7')
        .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
          if (result === PasteButtonOnClickResult.SUCCESS) this.pasteRules()
          else this.catalogFor(true)
        })
      IconAction({ glyph: $r('sys.symbol.square_and_pencil'), label: this.pasting ? '收起输入框' : '手动输入规则',
        action: () => this.catalogFor(!this.pasting) })
    }.enabled(!this.saving)
  }

  @Builder
  private sourceHeading(title: string) {
    Text(title).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.muted'))
      .padding({ left: 12, right: 12, top: 6, bottom: 8 }).width('100%')
  }

  @Builder
  private activation(rule: Source) {
    Row({ space: 8 }) {
      SearchChip({ label: '仅启用', target: rule.name, tap: () => { this.save(rule, false) } })
      SearchChip({ label: '启用并搜索', target: rule.name, selected: true, tap: () => { this.save(rule, false, true) } })
    }
  }

  @Builder
  private sourceRow(rule: Source, mode: SourceMode) {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        Column({ space: 3 }) {
          Text(rule.name).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(rule.baseUrl.slice(8)).fontSize(13).fontColor($r('app.color.muted')).wordBreak(WordBreak.BREAK_ALL)
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (mode === 'saved' || mode === 'switches') {
          Toggle({ type: ToggleType.Switch, isOn: !this.disabled.includes(rule.key) })
            .accessibilityText('启用' + rule.name)
            .onChange((on: boolean) => this.toggle(rule.key, on))
          if (mode === 'saved') {
            IconAction({ glyph: $r('sys.symbol.trash'), label: '移除' + rule.name, action: () => this.confirmRemoval(rule) })
          }
        } else if (mode === 'first') {
          if (searchTerm(this.term)) {
            SearchChip({ label: '启用并搜索', target: rule.name, tap: () => { this.pickFirst(rule, true) } })
          } else {
            SearchChip({ label: '启用', target: rule.name, tap: () => { this.pickFirst(rule, false) } })
          }
        } else if (!this.quickSearch(rule)) {
          SearchChip({ label: this.rules.some((s: Source) => s.key === rule.key) ? '更新并启用' : '启用',
            target: rule.name, tap: () => { this.save(rule, false) } })
        } else if (this.wide) {
          this.activation(rule)
        }
      }.width('100%')
      if (!this.wide && mode === 'available' && this.quickSearch(rule)) {
        Row() { this.activation(rule) }.width('100%').justifyContent(FlexAlign.End)
      }
    }.enabled(!this.saving).padding({ left: 16, right: 12, top: 10, bottom: 10 }).constraintSize({ minHeight: 68 })
      .backgroundColor($r('app.color.surface')).width('100%')
  }

  @Builder
  private sourceGroup($$: SourceGroup) {
    if ($$.rows.length) {
      ListItemGroup({ header: this.sourceHeading($$.title) }) {
        ForEach($$.rows, (rule: Source, index: number) => {
          ListItem() { this.sourceRow(rule, $$.mode) }
            .borderRadius({ topLeft: index ? 0 : 18, topRight: index ? 0 : 18,
              bottomLeft: index + 1 === $$.rows.length ? 18 : 0, bottomRight: index + 1 === $$.rows.length ? 18 : 0 }).clip(true)
        }, (rule: Source, index: number) => $$.mode + ':' + index + ':' + $$.rows.length + ':' + JSON.stringify(rule))
      }.divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 16, endMargin: 16 })
    }
  }

  @Builder
  private sourceSummary() {
    Column({ space: 4 }) {
      if (!this.selected().length && searchTerm(this.term)) {
        Text('搜索“' + searchTerm(this.term) + '”').fontSize(16).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.ink')).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      Text('搜索词只会发送给已启用的来源。').fontSize(14).fontColor($r('app.color.muted'))
    }.alignItems(HorizontalAlign.Start)
  }

  @Builder
  catalogBody() {
    List({ space: 10 }) {
      ListItem() {
        Column({ space: 10 }) {
          if (this.wide) {
            Row({ space: 16 }) {
              Column() { this.sourceSummary() }.layoutWeight(1).alignItems(HorizontalAlign.Start)
              this.ruleActions()
            }.width('100%')
          } else {
            this.sourceSummary()
            this.ruleActions()
          }
          if (this.pasting) {
            TextArea({ text: this.custom, placeholder: '粘贴不含账号或密钥的公开 JSON 规则' })
              .height(108).maxLength(120000).fontSize(14).fontColor($r('app.color.ink'))
              .backgroundColor($r('app.color.start_window_background')).onChange((value: string) => this.custom = value)
            SearchChip({ label: '检查规则', tap: () => { this.stop(); this.preview(this.custom) } })
          }
          if (this.note) {
            Text(this.note).fontSize(13).fontColor($r('app.color.link'))
          }
        }.alignItems(HorizontalAlign.Start).width('100%').padding(16).borderRadius(18).backgroundColor($r('app.color.surface'))
      }
      this.sourceGroup({ title: '本机来源', rows: sourcesFor(this.rules, this.channel), mode: 'saved' })
      this.sourceGroup({ title: '可添加的来源', rows: this.available(), mode: 'available' })
    }.layoutWeight(1).width('100%').scrollBar(BarState.Off)
  }

  @Builder
  resultRow(hit: SearchRow) {
    Row({ space: 8 }) {
      Row({ space: 10 }) {
        if (hit.native) {
          Image(driveIcon(classify(hostOf(hit.link)))).width(34).height(34).borderRadius(9)
            .objectFit(ImageFit.Contain).draggable(false).accessibilityLevel('no')
        } else {
          SymbolGlyph($r('sys.symbol.link')).fontSize(24).fontColor([$r('app.color.link')]).width(34)
        }
        Column({ space: 4 }) {
          Text(hit.title).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink')).fontSize(16)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Row({ space: 8 }) {
            if (hit.health !== SearchHealth.Unchecked) {
              Text(this.healthLabels[hit.health]).fontSize(12).fontWeight(FontWeight.Medium)
                .fontColor(hit.health === SearchHealth.Invalid ? $r('app.color.warning') :
                  hit.health === SearchHealth.Valid ? $r('app.color.link') : $r('app.color.muted'))
            }
            Text(hit.origin + '  ' + (hit.link.startsWith('magnet:') ? '磁力链接' : hit.link.split('/')[2]) +
              (hit.pass ? '  提取码 ' + hit.pass : '')).fontSize(12).fontColor($r('app.color.muted'))
              .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.width('100%')
          if (hit.info) {
            Text(hit.info).fontSize(13).fontColor($r('app.color.muted')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.layoutWeight(1).attributeModifier(rowPress)
        .onClick(() => this.choose(hit)).bindContextMenu(this.resultActions(hit), ResponseType.LongPress, longPressMenu())
      IconAction({ glyph: $r('sys.symbol.doc_text_on_doc_text'), label: '复制链接', action: () => { this.copy(hit) } })
    }.padding({ left: 16, right: 8, top: 12, bottom: 12 }).borderRadius(18)
      .backgroundColor($r('app.color.surface')).width('100%')
  }

  @Builder
  resultActions(hit: SearchRow) {
    Menu() {
      MenuItem({ content: '复制链接' }).onClick(() => this.copy(hit))
      if (hit.link.startsWith('https://')) {
        MenuItem({ content: '在浏览器中打开' }).onClick(() => this.open(hit))
      }
    }
  }

  @Builder
  filterControls() {
    Column({ space: 10 }) {
      if (this.channel === 0) {
        Column() {
          Row({ space: 10 }) {
            Text('优先可解析').fontSize(16).fontColor($r('app.color.ink')).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.preferNative }).accessibilityText('优先可解析')
              .onChange((value: boolean) => this.setPreferred(value))
          }.width('100%').constraintSize({ minHeight: 48 })
          Divider().color($r('app.color.files_edge'))
          Row({ space: 10 }) {
            Column({ space: 3 }) {
              Text('检测公开链接').fontSize(16).fontColor($r('app.color.ink'))
              Text('仅向网盘发送分享编号，每次最多 ' + SEARCH_BATCH + ' 条')
                .fontSize(12).fontColor($r('app.color.muted')).lineHeight(18)
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            Toggle({ type: ToggleType.Switch, isOn: this.checks }).accessibilityText('检测公开链接')
              .enabled(!this.loading || this.checking).onChange((value: boolean) => this.setChecks(value))
          }.width('100%').constraintSize({ minHeight: 64 }).padding({ top: 6, bottom: 6 })
        }.padding({ left: 16, right: 16 }).width('100%').backgroundColor($r('app.color.surface')).borderRadius(18)
        if (this.hasChecks()) {
          Sections({ labels: this.healthLabels, selected: this.healthFilter, choose: (index: number) => {
            this.healthFilter = index
          } })
        }
        if (this.checks && !this.loading && this.unchecked()) {
          Row() {
            SearchChip({ label: '继续检测', tap: () => this.setChecks(true) })
          }.width('100%').justifyContent(FlexAlign.End)
        }
      }
      Row({ space: 8 }) {
        Text('保留最近搜索').fontColor($r('app.color.ink')).fontSize(14).layoutWeight(1)
        if (this.recent.length) {
          IconAction({ glyph: $r('sys.symbol.trash'), label: '清除搜索历史', action: () => this.setHistory(true, []) })
        }
        Toggle({ type: ToggleType.Switch, isOn: this.remember }).accessibilityText('保留最近搜索')
          .onChange((value: boolean) => this.setHistory(value, []))
      }.width('100%')
      Row({ space: 8 }) {
        TextInput({ text: this.positive, placeholder: '包含词，空格分隔' })
          .layoutWeight(1).fontSize(13).fontColor($r('app.color.ink')).backgroundColor($r('app.color.surface'))
          .maxLength(120).onChange((s: string) => this.positive = s)
        TextInput({ text: this.negative, placeholder: '排除词，空格分隔' })
          .layoutWeight(1).fontSize(13).fontColor($r('app.color.ink')).backgroundColor($r('app.color.surface'))
          .maxLength(120).onChange((s: string) => this.negative = s)
      }.width('100%')
      if (this.domains().length > 1 && this.channel === 0) {
        Scroll() {
          Row({ space: 6 }) {
            SearchChip({ label: '全部域名', selected: !this.domain, tap: () => { this.domain = '' } })
            ForEach(this.domains(), (host: string) => {
              SearchChip({ label: host, selected: this.domain === host, tap: () => { this.domain = host } })
            }, (host: string) => host)
          }
        }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')
      }
    }.width('100%')
  }

  @Builder
  private firstUse() {
    List({ space: 6 }) {
      ListItem() {
        Text(this.status || '搜索词只会发送给已启用的来源。')
          .fontSize(13).fontColor(this.status ? $r('app.color.warning') : $r('app.color.muted'))
          .padding({ left: 12, right: 12, top: 2, bottom: 2 }).width('100%')
      }
      if (!this.wide) {
        ListItem() { this.ruleActions() }.padding({ left: 16, right: 8, top: 6, bottom: 6 })
          .backgroundColor($r('app.color.surface')).borderRadius(18)
      }
      this.sourceGroup({ title: '已停用的来源', rows: sourcesFor(this.rules, this.channel), mode: 'first' })
      this.sourceGroup({ title: '内置来源', rows: this.firstChoices(), mode: 'first' })
    }.layoutWeight(1).width('100%').contentEndOffset(16).scrollBar(BarState.Auto)
  }

  @Builder
  private channelSelector() {
    Sections({ labels: ['网盘', '磁力'], selected: this.channel, choose: (i: number) => {
      if (this.channel !== i) {
        this.reset()
        this.clearFilters()
        this.checks = false
        this.advanced = false
        this.channel = i
      }
    } })
  }

  @Builder
  searchBody() {
    if (!this.wide) {
      this.channelSelector()
    }
    Row({ space: 8 }) {
      Search({ value: this.term, placeholder: '输入关键词' })
        .layoutWeight(1).height(44).fontColor($r('app.color.ink')).backgroundColor($r('app.color.surface')).maxLength(120)
        .onChange((s: string) => this.editTerm(s))
        .onSubmit((value: string) => this.submit(value))
      if (this.selected().length) {
        SearchChip({ label: this.loading ? '停止' : '搜索', selected: true, tap: () => {
          if (this.loading) this.stop()
          else this.submit(this.term)
        } })
      } else if (this.wide) {
        Column() { this.ruleActions() }.width(248).backgroundColor($r('app.color.surface'))
          .padding({ left: 14, right: 4, top: 2, bottom: 2 }).borderRadius(22)
      }
    }.width('100%')
    if (!this.selected().length) {
      this.firstUse()
    } else {
      if (this.current || this.advanced) {
        Text('搜索来源  ' + this.selected().map((s: Source) => s.baseUrl.slice(8)).join('、'))
          .fontColor($r('app.color.muted')).fontSize(12).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      List({ space: 10, scroller: this.scroller }) {
        if (this.advanced) {
          ListItem() { this.filterControls() }
        }
        if (!this.loading && !this.current && this.remember && this.recent.length) {
          ListItem() {
            Scroll() {
              Row({ space: 6 }) {
                ForEach(this.recent, (word: string) => {
                  SearchChip({ label: word, tap: () => this.submit(word) })
                }, (word: string) => word)
              }
            }.scrollable(ScrollDirection.Horizontal).width('100%').scrollBar(BarState.Off)
          }
        }
        if (!this.current && !this.advanced && !this.loading) {
          this.sourceGroup({ title: '搜索来源', rows: sourcesFor(this.rules, this.channel), mode: 'switches' })
        }
        if (this.status || this.hasFilter()) {
          ListItem() {
            Row({ space: 8 }) {
              if (this.loading) { LoadingProgress().width(20).height(20) }
              if (this.hasFilter()) {
                Text(this.current ? '筛选后 ' + this.filtered().length + ' / ' + this.found.length + ' 条' : '已设置筛选')
                  .fontColor($r('app.color.muted')).fontSize(13).layoutWeight(1)
                SearchChip({ label: '清除筛选', tap: () => this.clearFilters() })
              } else {
                Text(this.status).fontColor($r('app.color.muted')).fontSize(13).layoutWeight(1)
              }
            }.width('100%')
          }
        }
        if (!this.loading && this.failed.length && this.found.length < 600) {
          ListItem() {
            Row({ space: 8 }) {
              Text('未完成  ' + this.failed.join('、')).fontColor($r('app.color.warning')).fontSize(13)
                .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              SearchChip({ label: '重试', tap: () => this.more(true) })
            }.width('100%')
          }
        }
        ForEach(this.filtered(), (result: SearchRow) => {
          ListItem() { this.resultRow(result) }
        }, (result: SearchRow) => result.stamp + '|' + result.position + '|' + result.health + (result.pass ? '|code' : ''))
        if (!this.loading && this.canLoad) {
          ListItem() {
            Row() {
              SearchChip({ label: '加载更多', tap: () => this.more(false) })
            }.width('100%').justifyContent(FlexAlign.Center).padding(8)
          }
        } else if (this.found.length >= 600) {
          ListItem() { Text('已显示前 600 条，请缩小搜索范围').fontColor($r('app.color.muted')).fontSize(13) }
        }
      }.layoutWeight(1).width('100%').scrollBar(BarState.Off)
        .onScrollStart(() => this.flow.scroll(true))
        .onScrollStop(() => this.flow.scroll(false))
    }
  }

  build() {
    Column({ space: this.wide ? 8 : 12 }) {
      Row({ space: 10 }) {
        IconAction({ action: () => {
          if (!this.back()) this.onClose()
        } })
        Text(this.catalog ? (this.channel === 0 ? '网盘来源' : '磁力来源') : '资源搜索')
          .fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.wide && !this.catalog) {
          Column() { this.channelSelector() }.width(196)
        }
        if (!this.catalog) {
          if (this.selected().length) {
            IconAction({ glyph: $r('sys.symbol.slider_horizontal_2'), label: '筛选和搜索历史', action: () => {
              this.advanced = !this.advanced
              this.toTop()
            } })
          }
          SearchChip({ label: this.selected().length ? '来源 ' + this.selected().length : '管理来源',
            tap: () => this.catalogFor() })
        }
      }.width('100%')
      if (this.catalog) {
        this.catalogBody()
      } else {
        this.searchBody()
      }
    }
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.start_window_background'))
    .width('100%').height('100%').padding({ top: this.wide ? 8 : 12, left: 16, right: 16, bottom: 6 })
    .onAreaChange((_old: Area, area: Area) => { this.wide = Number(area.width) >= 600 })
  }
}
