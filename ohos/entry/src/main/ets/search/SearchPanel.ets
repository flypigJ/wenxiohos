import { pressLight } from '../core/TouchLight'
import { IconAction, Sections } from '../core/Controls'
import { preferences } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { pasteboard } from '@kit.BasicServicesKit'
import { SearchClient } from './SearchClient'
import { filterHits, githubSource, readSources, SearchHit, Source } from './Lookup'

@Component
export struct SearchPanel {
  onClose: () => void = () => {}
  onBackReady: (handler: (() => boolean) | undefined) => void = () => {}
  onLink: (url: string) => void = () => {}
  @State private term: string = ''
  @State private channel: number = 0
  @State private found: SearchHit[] = []
  @State private rules: Source[] = []
  @State private disabled: string[] = []
  @State private remember: boolean = false
  @State private recent: string[] = []
  @State private pending: Source[] = []
  @State private catalog: boolean = false
  @State private loading: boolean = false
  @State private advanced: boolean = false
  @State private pasting: boolean = false
  @State private positive: string = ''
  @State private negative: string = ''
  @State private domain: string = ''
  @State private custom: string = ''
  @State private status: string = ''
  @State private note: string = ''
  @State private page: number = 0
  @State private current: string = ''
  @State private failed: string[] = []
  private client: SearchClient = new SearchClient()
  private store?: preferences.Preferences
  private serial: number = 0

  private back(): boolean {
    if (this.catalog) { this.stop(); this.catalog = false; return true }
    if (this.advanced) { this.advanced = false; return true }
    return false
  }

  aboutToAppear(): void {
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
    this.onBackReady(undefined)
    this.stop()
  }

  private stop(): void {
    this.serial++
    this.client.cancel()
    this.loading = false
  }

  private reset(): void {
    this.stop()
    this.page = 0
    this.found = []
    this.status = ''
    this.current = ''
    this.domain = ''
    this.failed = []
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

  private toggle(key: string): void {
    this.reset()
    this.disabled = this.disabled.includes(key) ? this.disabled.filter((s: string) => s !== key) : this.disabled.concat([key])
    try {
      this.store?.putSync('disabled', this.disabled)
      this.store?.flush().catch(() => { this.note = '未能保存来源状态' })
    } catch { this.note = '未能保存来源状态' }
  }

  private selected(): Source[] {
    if (this.channel === 2) return [githubSource()]
    return this.rules.filter((s: Source) => !this.disabled.includes(s.key) && s.kind === (this.channel === 0 ? 'disk' : 'magnet'))
  }

  private filtered(): SearchHit[] {
    return filterHits(this.found, this.positive, this.negative, this.domain)
  }

  private domains(): string[] {
    const unique: Set<string> = new Set<string>()
    for (const row of this.found) {
      const host = row.link.split('/')[2]
      if (host) unique.add(host)
    }
    return Array.from(unique)
  }

  private async save(rule: Source, remove: boolean): Promise<void> {
    const next = this.rules.filter((s: Source) => s.key !== rule.key)
    if (!remove) next.push(rule)
    const text = JSON.stringify({ rules: next })
    if (text.length > 24000 || next.length > 32) {
      this.note = '本机规则已达上限，请先移除部分来源'
      return
    }
    this.rules = next
    this.disabled = this.disabled.filter((key: string) => key !== rule.key)
    this.page = 0
    this.found = []
    this.failed = []
    this.status = ''
    this.domain = ''
    try {
      if (!this.store) throw new Error('存储不可用')
      this.store.putSync('rules', text)
      this.store.putSync('disabled', this.disabled)
      await this.store.flush()
      this.note = remove ? '已移除 ' + rule.name : '已启用 ' + rule.name
    } catch (_) {
      this.note = '更改仅本次生效，未能保存到本机'
    }
  }

  private preview(value: string): void {
    try {
      this.pending = readSources(value)
      this.note = this.pending.length ? '可用规则 ' + this.pending.length + ' 条，点击启用后参与搜索' :
        '未找到可用规则，请检查格式和域名'
    } catch (_) {
      this.note = '未能读取规则，请检查 JSON 格式'
      this.pending = []
    }
  }

  private async fetchGroup(): Promise<void> {
    this.stop()
    const id = this.serial
    this.client = new SearchClient()
    this.note = '正在读取 GitHub 上的规则列表'
    this.loading = true
    try {
      const value = await this.client.group()
      if (id === this.serial) this.preview(value)
    } catch (_) {
      if (id === this.serial) this.note = '读取失败，可稍后重试或手动粘贴规则'
    } finally {
      if (id === this.serial) this.loading = false
    }
  }

  private async run(next: boolean): Promise<void> {
    const keyword = this.term.trim()
    if (!keyword) {
      this.status = '请输入关键词'
      return
    }
    const sources = this.selected()
    if (!sources.length) {
      this.catalog = true
      return
    }
    if (!next && this.remember) {
      this.setHistory(true, [keyword].concat(this.recent.filter((word: string) => word !== keyword)))
    }
    if (!next) this.reset()
    else this.stop()
    const id = this.serial
    this.current = keyword
    this.page++
    this.failed = []
    this.loading = true
    this.client = new SearchClient()
    let completed = 0
    this.status = '正在查询 ' + sources.length + ' 个来源'
    await this.client.run(sources, keyword, this.page, (source: Source, rows: SearchHit[], ok: boolean) => {
      if (this.serial !== id) return
      completed++
      if (!ok) this.failed = this.failed.concat([source.name])
      const newHits = rows.filter((row: SearchHit) => !this.found.some((old: SearchHit) => old.link === row.link))
      this.found = this.found.concat(newHits).slice(0, 600)
      this.status = '已查询 ' + completed + ' / ' + sources.length + ' 个来源'
    })
    if (this.serial === id) {
      this.loading = false
      this.status = this.current + '  ·  第 ' + this.page + ' 页，共 ' + this.found.length + ' 条'
    }
  }

  private raw(row: SearchHit): string {
    return row.link + (row.pass ? ' 提取码: ' + row.pass : '')
  }

  private async copy(row: SearchHit): Promise<void> {
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.raw(row)))
      this.getUIContext().getPromptAction().showToast({ message: '已复制' })
    } catch (_) {
      this.status = '无法写入剪贴板'
    }
  }

  private async open(row: SearchHit): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
      await ctx.startAbility({ action: 'ohos.want.action.viewData', uri: row.link })
    } catch (_) {
      this.status = '未找到可以打开该链接的应用'
    }
  }

  @Builder
  chip(label: string, selected: boolean, tap: () => void) {
    Button(label).attributeModifier(pressLight).height(34).fontSize(13).fontWeight(FontWeight.Medium)
      .backgroundColor(selected ? '#0A59F7' : $r('app.color.soft'))
      .fontColor(selected ? Color.White : $r('app.color.link'))
      .padding({ left: 12, right: 12 })
      .onClick(tap)
  }

  @Builder
  sourceRow(rule: Source, selected: boolean) {
    Row({ space: 10 }) {
      Column({ space: 5 }) {
        Text(rule.name + (rule.kind === 'magnet' ? '  ·  磁力' : '  ·  网盘'))
          .fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
        Text(rule.baseUrl).fontSize(13).fontColor($r('app.color.muted')).wordBreak(WordBreak.BREAK_ALL)
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      if (selected) {
        this.chip(this.disabled.includes(rule.key) ? '启用' : '停用', false, () => this.toggle(rule.key))
        this.chip('移除', false, () => this.save(rule, true))
      } else {
        this.chip(this.rules.some((s: Source) => s.key === rule.key) ? '更新并启用' : '启用', true, () => this.save(rule, false))
      }
    }.padding(14).borderRadius(16).backgroundColor($r('app.color.surface')).width('100%')
  }

  @Builder
  catalogBody() {
    List({ space: 12 }) {
      ListItem() {
        Column({ space: 12 }) {
          Text('只启用你信任的公开搜索站。点击搜索时，关键词会发送到所选分类下已启用的网站。')
            .fontSize(14).lineHeight(22).fontColor($r('app.color.muted'))
          Text('可读取 GitHub 上 gudianxingkongmeng/wenxi-OH 的公开搜索规则，也可以手动粘贴。规则只保存在本机。')
            .fontSize(13).lineHeight(19).fontColor($r('app.color.muted'))
          Row({ space: 8 }) {
            this.chip(this.loading ? '停止' : '读取 GitHub 规则', true, () => {
              if (this.loading) {
                this.stop()
                this.note = '已停止'
              } else this.fetchGroup()
            })
            this.chip(this.pasting ? '收起' : '粘贴 JSON', false, () => this.pasting = !this.pasting)
          }
          if (this.pasting) {
            TextArea({ text: this.custom, placeholder: '粘贴公开规则或规则组，勿包含账号、密钥和 Cookie' })
              .height(125).maxLength(120000).fontSize(14).fontColor($r('app.color.ink')).backgroundColor($r('app.color.start_window_background'))
              .onChange((value: string) => this.custom = value)
            this.chip('检查规则', false, () => {
              this.stop()
              this.preview(this.custom)
            })
          }
          if (this.note) {
            Text(this.note).fontSize(13).fontColor($r('app.color.link'))
          }
        }.alignItems(HorizontalAlign.Start).width('100%').padding(16).borderRadius(18).backgroundColor($r('app.color.surface'))
      }
      if (this.rules.length) {
        ListItem() { Text('本机来源').fontSize(17).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')) }
        ForEach(this.rules, (rule: Source) => {
          ListItem() { this.sourceRow(rule, true) }
        }, (rule: Source) => 'on-' + JSON.stringify(rule))
      }
      if (this.pending.length) {
        ListItem() { Text('可添加的来源').fontSize(17).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')) }
        ForEach(this.pending.filter((row: Source) => !this.rules.some((r: Source) => JSON.stringify(r) === JSON.stringify(row))), (rule: Source) => {
          ListItem() { this.sourceRow(rule, false) }
        }, (rule: Source) => 'off-' + JSON.stringify(rule))
      }
    }.layoutWeight(1).width('100%').scrollBar(BarState.Off)
  }

  @Builder
  resultRow(hit: SearchHit) {
    Row({ space: 8 }) {
      Column({ space: 4 }) {
        Text(hit.title).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink')).fontSize(16)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(hit.origin + '  ' + (hit.link.startsWith('magnet:') ? '磁力链接' : hit.link.split('/')[2]) +
          (hit.pass ? '  提取码 ' + hit.pass : '')).fontSize(12).fontColor($r('app.color.link'))
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (hit.info) {
          Text(hit.info).fontSize(13).fontColor($r('app.color.muted')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      IconAction({ glyph: $r('sys.symbol.doc_text_on_doc_text'), label: '复制链接', action: () => { this.copy(hit) } })
    }.padding({ left: 16, right: 8, top: 12, bottom: 12 }).borderRadius(18)
      .backgroundColor($r('app.color.surface')).width('100%').attributeModifier(pressLight)
      .onClick(() => this.onLink(this.raw(hit)))
      .bindContextMenu(this.resultActions(hit), ResponseType.LongPress)
  }

  @Builder
  resultActions(hit: SearchHit) {
    Menu() {
      MenuItem({ content: '复制链接' }).onClick(() => this.copy(hit))
      if (hit.link.startsWith('https://')) {
        MenuItem({ content: '在浏览器中打开' }).onClick(() => this.open(hit))
      }
    }
  }

  @Builder
  searchBody() {
    Sections({ labels: ['网盘', '磁力', 'GitHub'], selected: this.channel, choose: (i: number) => {
      this.reset()
      this.channel = i
    } })
    if (!this.selected().length) {
      Column({ space: 13 }) {
        Text(this.channel === 0 ? '添加网盘搜索来源' : '添加磁力搜索来源')
          .fontSize(18).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
        Text('选择公开站点后再搜索。部分结果需要在来源网站打开详情页。')
          .fontSize(14).fontColor($r('app.color.muted')).textAlign(TextAlign.Center).lineHeight(22)
        this.chip('选择来源', true, () => { this.catalog = true; if (!this.rules.length && !this.pending.length) this.fetchGroup() })
      }.padding(24).backgroundColor($r('app.color.surface')).width('100%').borderRadius(18)
    } else {
      Row({ space: 8 }) {
        Search({ value: this.term, placeholder: this.channel === 2 ? '搜索 GitHub 公开仓库' : '输入关键词' })
          .layoutWeight(1).height(44).fontColor($r('app.color.ink')).backgroundColor($r('app.color.surface')).maxLength(128)
          .onChange((s: string) => this.term = s)
          .onSubmit(() => this.run(false))
        this.chip(this.loading ? '停止' : '搜索', true, () => {
          if (this.loading) {
            this.stop()
            this.status = '已停止搜索'
          } else this.run(false)
        })
      }.width('100%')
      Text('关键词将发送给 ' + this.selected().map((s: Source) => s.baseUrl.slice(8)).join('、'))
        .fontColor($r('app.color.muted')).fontSize(12).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (!this.loading && !this.found.length && this.remember && this.recent.length) {
        Scroll() {
          Row({ space: 6 }) {
            ForEach(this.recent, (word: string) => {
              this.chip(word, false, () => { this.term = word; this.run(false) })
            }, (word: string) => word)
          }
        }.scrollable(ScrollDirection.Horizontal).width('100%').scrollBar(BarState.Off)
      }
      if (this.advanced) {
        Row({ space: 8 }) {
          Text('保留最近搜索').fontColor($r('app.color.ink')).fontSize(14).layoutWeight(1)
          if (this.recent.length) { this.chip('清除', false, () => this.setHistory(true, [])) }
          Toggle({ type: ToggleType.Switch, isOn: this.remember })
            .onChange((value: boolean) => this.setHistory(value, []))
        }.width('100%')
        Row({ space: 8 }) {
          TextInput({ text: this.positive, placeholder: '包含词，以空格分隔' })
            .layoutWeight(1).fontSize(13).fontColor($r('app.color.ink')).backgroundColor($r('app.color.surface'))
            .maxLength(120).onChange((s: string) => this.positive = s)
          TextInput({ text: this.negative, placeholder: '排除词，以空格分隔' })
            .layoutWeight(1).fontSize(13).fontColor($r('app.color.ink')).backgroundColor($r('app.color.surface'))
            .maxLength(120).onChange((s: string) => this.negative = s)
        }.width('100%')
        if (this.domains().length > 1 && this.channel === 0) {
          Scroll() {
            Row({ space: 6 }) {
              this.chip('全部域名', !this.domain, () => this.domain = '')
              ForEach(this.domains(), (host: string) => {
                this.chip(host, this.domain === host, () => this.domain = host)
              })
            }
          }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')
        }
      }
      List({ space: 10 }) {
        if (this.status) {
          ListItem() {
            Text(this.status + '，已显示 ' + this.filtered().length + ' 条').fontColor($r('app.color.muted')).fontSize(13)
          }
        }
        if (this.failed.length) {
          ListItem() {
            Text('查询失败  ' + this.failed.join('、')).fontColor($r('app.color.warning')).fontSize(13)
          }
        }
        ForEach(this.filtered(), (result: SearchHit) => {
          ListItem() { this.resultRow(result) }
        }, (result: SearchHit) => this.current + '|' + result.link + '|' + result.title)
        if (!this.loading && this.page > 0 && this.page < 10 && this.found.length < 600 && this.current === this.term.trim()) {
          ListItem() {
            Row() {
              this.chip('下一页', false, () => this.run(true))
            }.width('100%').justifyContent(FlexAlign.Center).padding(12)
          }
        }
      }.layoutWeight(1).width('100%').scrollBar(BarState.Off)
    }
  }

  build() {
    Column({ space: 13 }) {
      Row({ space: 12 }) {
        IconAction({ action: () => {
          if (!this.back()) this.onClose()
        } })
        Text(this.catalog ? '搜索来源' : '资源搜索')
          .fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
        if (!this.catalog) {
          if (this.selected().length) {
            IconAction({ glyph: $r('sys.symbol.slider_horizontal_2'), label: '筛选', action: () => { this.advanced = !this.advanced } })
          }
          this.chip('来源 ' + this.rules.length, false, () => {
            this.stop()
            this.catalog = true
          })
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
    .width('100%').height('100%').padding({ top: 16, left: 16, right: 16, bottom: 6 })
  }
}
