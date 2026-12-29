import { mobileCommand, ThunderCommand } from '../cloud/Commands'
import { canList } from '../cloud/ExtraShares'
import { SearchPanel } from '../search/SearchPanel'
import { LanPanel } from '../lan/LanPanel'
import { common } from '@kit.AbilityKit'
import { pasteboard } from '@kit.BasicServicesKit'
import { scanBarcode } from '@kit.ScanKit'
import { webview } from '@kit.ArkWeb'
import { Link, parseLinks, kind, publicHistory, displayUrl } from '../core/Links'
import { Provider, providers } from '../core/Providers'
import { Library, colors } from '../core/Library'
import { CloudPanel } from '../cloud/CloudPanel'
import { MediaPanel, MediaItem } from '../media/MediaPanel'
import { TransferPanel } from '../transfers/TransferPanel'
import { Queue } from '../transfers/Queue'
import { Phase } from '../transfers/TransferModel'
import { DavPanel } from '../dav/DavPanel'

const tabs: string[] = ['解析', '网盘', '传输', '我的']
const ink: string = '#17243A'
const sub: string = '#63738A'
const paper: string = '#F4F6FA'
const emptyLink: Link = { url: '', platform: '', code: '', name: '', label: '' }

@Entry
@Component
struct Index {
  @State private tab: number = 0
  @State private page: string = ''
  @State private raw: string = ''
  @State private links: Link[] = []
  @State private selected: Link = emptyLink
  @State private web: boolean = false
  @State private mediaUrl: string = ''
  @State private mediaTitle: string = ''
  @State private preview: boolean = false
  @State private playlist: MediaItem[] = []
  @State private revision: number = 0
  @State private accent: string = colors[0]
  @State private wide: boolean = false
  @State private compact: boolean = false
  @State private remember: boolean = true
  @State private ready: boolean = false
  @State private favorites: Link[] = []
  @State private history: Link[] = []
  @State private filter: string = ''
  @StorageLink('sharedText') @Watch('receive') received: string = ''
  private library?: Library
  private command?: ThunderCommand
  @State private resolving: boolean = false

  private stopCommand(): void {
    this.command?.cancel()
    this.command = undefined
    this.resolving = false
  }

  aboutToDisappear(): void { this.stopCommand() }

  private async resolveThunder(text: string): Promise<void> {
    if (this.raw !== text || this.resolving || this.tab !== 0) return
    const task = new ThunderCommand()
    this.command = task
    this.resolving = true
    try {
      const link = await task.resolve(text)
      if (task === this.command && this.raw === text) this.fill(link)
    } catch {
      if (task === this.command) this.toast('未找到有效的迅雷分享，请检查口令或粘贴完整链接')
    } finally {
      if (task === this.command) this.stopCommand()
    }
  }

  private chooseCommand(): void {
    const text = this.raw
    if (text.length > 2000) { this.toast('请只粘贴本次口令，最多 2000 字'); return }
    this.getUIContext().showActionSheet({
      title: '选择口令所属的网盘',
      message: '移动云盘口令在本地转换。选择迅雷会将输入框里的全部文字发送给迅雷。转换后需要手动打开分享。',
      sheets: [
        { title: '移动云盘', action: () => {
          if (this.raw !== text) return
          try { this.fill(mobileCommand(text)) } catch { this.toast('未能识别，请只粘贴一条移动云盘口令') }
        } },
        { title: '发送给迅雷解析', action: () => { this.resolveThunder(text) } }
      ],
      confirm: { value: '取消', action: () => {} }
    })
  }

  aboutToAppear(): void {
    this.start()
    this.receive()
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext
  }

  private async start(): Promise<void> {
    try {
      this.library = new Library(this.context())
      this.reload()
    } catch { this.toast('未能读取本地收藏和偏好') }
    try {
      await Queue.init(this.context())
      this.ready = true
    } catch { this.toast('传输服务启动失败，其他页面仍可使用') }
  }

  private reload(): void {
    if (!this.library) return
    this.favorites = this.library.read('favorites')
    this.history = this.library.read('history')
    this.remember = this.library.option('remember', true)
    this.compact = this.library.option('compact', false)
    this.accent = this.library.color()
  }

  private receive(): void {
    if (this.received) {
      this.mediaUrl = ''
      this.fill(this.received)
      this.received = ''
    }
  }

  onBackPress(): boolean {
    if (this.mediaUrl) { this.mediaUrl = ''; return true }
    if (this.page === 'cloud') {
      const back = AppStorage.get<() => boolean>('cloudBack')
      if (back) return back()
    }
    if (this.page) { this.page = ''; return true }
    if (this.tab !== 0) { this.tab = 0; return true }
    return false
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message, duration: 2300 })
  }

  private async copy(text: string): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text)
      await pasteboard.getSystemPasteboard().setData(data)
      this.toast('已复制')
    } catch { this.toast('复制失败') }
  }

  private fill(text: string): void {
    this.stopCommand()
    this.page = ''
    this.tab = 0
    this.raw = text.slice(0, 32768)
    this.links = parseLinks(this.raw)
  }

  private async paste(): Promise<void> {
    try {
      const data = await pasteboard.getSystemPasteboard().getData()
      const text = data.getPrimaryText()
      if (text) this.fill(text)
      else this.toast('剪贴板里没有文字')
    } catch { this.toast('请在输入框中长按粘贴') }
  }

  private async scan(): Promise<void> {
    if (!canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) { this.toast('当前设备不支持扫码'); return }
    const before = this.raw
    try {
      const result = await scanBarcode.startScanForResult(this.context(), { enableAlbum: true })
      if (result.originalValue && this.raw === before) this.fill(result.originalValue)
    } catch { this.toast('未取得扫码内容') }
  }

  private async add(url: string, name: string, headers: Record<string, string> = {}): Promise<void> {
    try {
      await Queue.add(url, name, headers)
      this.revision++
      this.toast('已加入传输')
    } catch (e) { this.toast((e as Error).message || '添加任务失败') }
  }

  private async batch(): Promise<void> {
    const direct = this.links.filter((link: Link) => link.platform === 'direct')
    let done = 0
    for (const item of direct) {
      try { await Queue.add(item.url, item.name); done++ } catch {}
    }
    this.revision++
    this.toast('已加入 ' + done + ' / ' + direct.length + ' 个下载任务')
  }

  private play(url: string, title: string, preview: boolean): void {
    const items: MediaItem[] = []
    if (!preview) {
      if (/^https?:/i.test(url)) {
        for (const v of this.links) {
          if (v.platform === 'direct' && kind(v.name) === 'media') items.push({ url: v.url, title: v.name })
        }
      } else {
        for (const task of Queue.all()) {
          if (task.phase === Phase.Done && kind(task.name) === 'media') {
            items.push({ url: Queue.path(task), title: task.name })
          }
        }
      }
    }
    this.playlist = items.some((v: MediaItem) => v.url === url) ? items : []
    this.mediaTitle = title
    this.preview = preview
    this.mediaUrl = url
  }

  private starred(link: Link): boolean {
    return this.favorites.some((item: Link) => item.url === link.url)
  }

  private star(link: Link): void {
    const remove = this.starred(link)
    if (!remove && this.favorites.length >= 100) { this.toast('收藏已满，请先移除不再使用的链接'); return }
    const next = remove ? this.favorites.filter((item: Link) => item.url !== link.url) : [link].concat(this.favorites)
    this.library?.persist('favorites', next)
    this.favorites = next
    this.toast(remove ? '已移除收藏' : '已收藏链接，不保存提取码')
  }

  private async open(link: Link): Promise<void> {
    if (link.platform === 'direct') {
      if (kind(link.name) === 'file') await this.add(link.url, link.name)
      else this.play(link.url, link.name, kind(link.name) === 'preview')
      return
    }
    if (link.platform === 'magnet' || link.platform === 'ed2k') {
      try {
        await this.context().startAbility({ action: 'ohos.want.action.viewData', uri: link.url })
      } catch { this.toast('未找到处理该链接的应用，可复制链接') }
      return
    }
    if (this.remember && publicHistory(link)) {
      this.history = [link].concat(this.history.filter((item: Link) => item.url !== link.url)).slice(0, 30)
      this.library?.persist('history', this.history)
    }
    this.selected = link
    this.web = !canList(link.platform) && !['aliyun', 'quark', 'uc', 'github'].includes(link.platform)
    this.page = 'cloud'
  }

  private drive(provider: Provider): void {
    const link: Link = { url: provider.home, name: provider.label, label: provider.label, platform: provider.id, code: '' }
    this.selected = link
    this.web = true
    this.page = 'cloud'
  }

  private async backup(save: boolean): Promise<void> {
    if (!this.library) return
    try {
      if (save) {
        if (await this.library.save()) this.toast('已导出收藏与外观偏好')
      } else {
        const added = await this.library.restore()
        if (added >= 0) {
          this.reload()
          this.toast('新增 ' + added + ' 个收藏')
        }
      }
    } catch { this.toast(save ? '未能写入文件' : '无法读取备份，请检查文件格式') }
  }

  private clearAccounts(): void {
    this.getUIContext().showAlertDialog({
      title: '清除网盘网页登录状态？', message: '所有网盘网页的 Cookie 和站点存储都将清除。已下载的文件会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '清除', action: () => {
        try {
          webview.WebCookieManager.clearAllCookiesSync()
          webview.WebStorage.deleteAllData()
          this.toast('已请求清除网页数据')
        } catch { this.toast('未能清除全部网页登录数据') }
      } }
    })
  }

  @Builder
  private title(text: string, note: string) {
    Column({ space: 5 }) {
      Text(text).fontSize(28).fontWeight(FontWeight.Bold).fontColor(ink)
      Text(note).fontSize(13).fontColor(sub)
    }.width('100%').alignItems(HorizontalAlign.Start).margin({ top: 10, bottom: 6 })
  }

  @Builder
  private action(text: string, run: () => void) {
    Button(text).height(34).fontSize(13).fontColor(this.accent).backgroundColor('#EFF3FB')
      .padding({ left: 14, right: 14 }).onClick(run)
  }

  @Builder
  private linkCard(item: Link) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text(item.label).fontWeight(FontWeight.Medium).fontColor(this.accent).fontSize(14)
        if (item.code) {
          Text('提取码  ' + item.code).fontColor(sub).fontSize(13).onClick(() => this.copy(item.code))
        }
        Blank()
        if (publicHistory(item)) {
          Text(this.starred(item) ? '已收藏' : '收藏').fontSize(13).fontColor(this.accent)
            .onClick(() => this.star(item))
        }
      }.width('100%')
      Text(displayUrl(item.url)).fontSize(15).fontColor(ink).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        .onClick(() => this.open(item))
      Row({ space: 8 }) {
        this.action('复制', () => { this.copy(item.url) })
        Blank()
        if (item.platform === 'direct' && kind(item.name) !== 'file') {
          this.action('下载', () => { this.add(item.url, item.name) })
        }
        Button(item.platform === 'direct' ? (kind(item.name) === 'file' ? '下载' : kind(item.name) === 'media' ? '播放' : '预览') :
          (item.platform === 'magnet' || item.platform === 'ed2k' ? '外部打开' : '打开'))
          .height(34).fontSize(13).backgroundColor(this.accent).onClick(() => this.open(item))
      }.width('100%')
    }.padding(this.compact ? 10 : 16).backgroundColor(Color.White).borderRadius(18)
    .width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private linkList(list: Link[]) {
    ForEach(list, (item: Link) => { this.linkCard(item) }, (item: Link) => item.url + '|' + item.code)
  }

  @Builder
  private parsePage() {
    Scroll() {
      Column({ space: 12 }) {
        this.title('解析', '文析助手  /  HarmonyOS')
        Column({ space: 12 }) {
          TextArea({ text: this.raw, placeholder: '粘贴网盘分享、提取码或下载链接，可一次粘贴多条' })
            .height(this.wide ? 165 : 145).backgroundColor(Color.Transparent).fontSize(16).fontColor(ink)
            .maxLength(32768).padding(4).onChange((v: string) => this.fill(v))
          Row({ space: 8 }) {
            PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
              .height(36).fontSize(14).backgroundColor(this.accent)
              .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
                if (result === PasteButtonOnClickResult.SUCCESS) this.paste()
              })
            this.action('扫码', () => { this.scan() })
            Blank()
            if (this.raw) { this.action('清空', () => this.fill('')) }
          }.width('100%')
        }.padding(18).width('100%').borderRadius(21).backgroundColor(Color.White)
        if (this.links.length > 0) {
          Row() {
            Text('已识别 ' + this.links.length + ' 条').fontColor(sub).fontSize(14)
            Blank()
            if (this.links.filter((l: Link) => l.platform === 'direct').length > 1) {
              this.action('下载全部直链', () => { this.batch() })
            }
          }.width('100%')
          this.linkList(this.links)
        } else if (this.raw.trim().length > 0) {
          Text('未识别到链接。如果收到的是网盘口令，可以选择对应平台。').fontColor(sub).fontSize(14)
          if (this.resolving) {
            this.action('取消解析', () => this.stopCommand())
          } else {
            this.action('解析口令', () => this.chooseCommand())
          }
        } else {
          Row({ space: 10 }) {
            Button('资源搜索').layoutWeight(1).height(46).backgroundColor(this.accent).onClick(() => { this.page = 'search' })
            Button('局域网互传').layoutWeight(1).height(46).backgroundColor(Color.White).fontColor(this.accent)
              .onClick(() => { this.page = 'lan' })
          }.width('100%')
          if (this.history.length > 0) {
            Row() {
              Text('最近打开').fontWeight(FontWeight.Bold).fontColor(ink).fontSize(18)
              Blank()
              this.action('清除记录', () => {
                this.history = []
                this.library?.persist('history', [])
              })
            }.width('100%').margin({ top: 10 })
            this.linkList(this.history)
          }
        }
      }.alignItems(HorizontalAlign.Start).padding({ top: 12, left: 18, right: 18, bottom: 28 })
      .width('100%').constraintSize({ maxWidth: 850 })
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  private drives() {
    Scroll() {
      Column({ space: 12 }) {
        this.title('网盘', '在各网盘的官方网页中登录和管理文件')
        TextInput({ text: this.filter, placeholder: '筛选网盘' }).backgroundColor(Color.White)
          .onChange((value: string) => { this.filter = value })
        if (!this.filter || 'webdav'.includes(this.filter.toLowerCase())) {
          Row({ space: 14 }) {
            Text('W').fontWeight(FontWeight.Bold).fontColor(Color.White).textAlign(TextAlign.Center)
              .backgroundColor('#147B75').width(40).height(40).borderRadius(13)
            Column({ space: 3 }) {
              Text('WebDAV').fontColor(ink).fontWeight(FontWeight.Medium)
              Text('连接服务器，浏览、上传和下载').fontSize(12).fontColor(sub)
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            Text('›').fontSize(23).fontColor(sub)
          }.width('100%').padding(16).borderRadius(17).backgroundColor(Color.White)
          .onClick(() => { this.page = 'dav' })
        }
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(providers.filter((p: Provider) => (p.id + p.label).toLowerCase().includes(this.filter.trim().toLowerCase())),
            (p: Provider, i: number) => {
              Column() {
                Row({ space: 10 }) {
                  Text(p.label.slice(0, 1)).fontSize(16).fontWeight(FontWeight.Bold).fontColor(colors[i % colors.length])
                    .backgroundColor('#EFF3FB').width(34).height(34).textAlign(TextAlign.Center).borderRadius(12)
                  Text(p.label).fontSize(14).fontColor(ink).maxLines(2).layoutWeight(1)
                }.padding(this.compact ? 9 : 14).backgroundColor(Color.White).width('100%').borderRadius(16)
                .onClick(() => this.drive(p))
              }.width(this.wide ? '33.3%' : '50%').padding(4)
            }, (p: Provider) => p.id)
        }.width('100%')
      }.padding({ left: 14, right: 14, top: 12, bottom: 24 }).width('100%').constraintSize({ maxWidth: 900 })
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  private setting(name: string, on: boolean, change: (state: boolean) => void) {
    Row() {
      Text(name).fontSize(15).fontColor(ink).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: on }).selectedColor(this.accent).onChange(change)
    }.width('100%').padding({ top: 6, bottom: 6 })
  }

  @Builder
  private mine() {
    Scroll() {
      Column({ space: 12 }) {
        this.title('我的', '文析鸿蒙  0.1.0')
        Column({ space: 8 }) {
          Row({ space: 14 }) {
            ForEach(colors, (color: string) => {
              Text(this.accent === color ? '✓' : '').width(36).height(36).fontColor(Color.White)
                .backgroundColor(color).textAlign(TextAlign.Center).borderRadius(18)
                .onClick(() => {
                  this.accent = color
                  this.library?.setOption('accent', color)
                })
            })
          }.width('100%')
          this.setting('紧凑列表', this.compact, (v: boolean) => {
            this.compact = v
            this.library?.setOption('compact', v)
          })
          this.setting('保留分享访问历史', this.remember, (v: boolean) => {
            this.remember = v
            this.library?.setOption('remember', v)
            if (!v) {
              this.library?.persist('history', [])
              this.history = []
            }
          })
          Text('仅保存不含查询参数的网盘与 GitHub 地址。备份包含收藏与外观设置，请妥善保存。')
            .fontSize(12).fontColor(sub).lineHeight(18)
          Flex({ wrap: FlexWrap.Wrap }) {
            this.action('导出备份', () => { this.backup(true) })
            this.action('导入收藏', () => { this.backup(false) })
            this.action('清除网页登录', () => this.clearAccounts())
          }.width('100%')
        }.width('100%').backgroundColor(Color.White).padding(16).borderRadius(18)
        Button('局域网互传').width('100%').fontColor(this.accent).backgroundColor(Color.White).onClick(() => { this.page = 'lan' })
        Text('我的收藏  ' + this.favorites.length).fontColor(ink).fontSize(18).fontWeight(FontWeight.Medium)
        if (this.favorites.length === 0) {
          Text('在解析结果中点“收藏”即可在这里打开链接。').fontColor(sub).fontSize(14)
        }
        this.linkList(this.favorites)
      }.alignItems(HorizontalAlign.Start).width('100%').padding(18).constraintSize({ maxWidth: 850 })
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  private navigation() {
    Flex({ direction: this.wide ? FlexDirection.Column : FlexDirection.Row, justifyContent: FlexAlign.SpaceEvenly,
      alignItems: ItemAlign.Center }) {
      ForEach(tabs, (name: string, index: number) => {
        Text(name).fontSize(16).fontColor(this.tab === index ? this.accent : sub)
          .fontWeight(this.tab === index ? FontWeight.Bold : FontWeight.Medium)
          .backgroundColor(this.tab === index ? '#EDF3FF' : Color.Transparent)
          .borderRadius(21).height(42).width(68).textAlign(TextAlign.Center)
          .accessibilityText(name + (this.tab === index ? '，已选中' : ''))
          .onClick(() => { this.stopCommand(); this.tab = index })
      }, (name: string) => name)
    }.width(this.wide ? 90 : '100%').height(this.wide ? '100%' : 64).flexShrink(0).backgroundColor(Color.White)
      .borderRadius(this.wide ? 0 : 32)
  }

  @Builder
  private mainPage() {
    if (this.tab === 0) { this.parsePage() }
    else if (this.tab === 1) { this.drives() }
    else if (this.tab === 2) {
      if (this.ready) {
        TransferPanel({ revision: this.revision,
          onPlay: (url: string, name: string) => this.play(url, name, false),
          onPreview: (path: string, title: string) => this.play(path, title, true) })
      } else {
        Button('重试初始化传输').onClick(() => this.start())
      }
    } else { this.mine() }
  }

  build() {
    Stack() {
      if (this.page === 'cloud') {
        CloudPanel({ link: this.selected, web: this.web, onClose: () => { this.page = '' },
          onCopy: (value: string) => { this.copy(value) },
          onDownload: (url: string, name: string) => { this.add(url, name) },
          onMedia: (url: string, name: string, preview: boolean) => this.play(url, name, preview) })
      } else if (this.page === 'search') {
        SearchPanel({ onClose: () => { this.page = '' }, onLink: (url: string) => this.fill(url) })
      } else if (this.page === 'lan') {
        LanPanel({ onClose: () => { this.page = '' },
          onPlay: (url: string, name: string) => this.play(url, name, false),
          onPreview: (url: string, name: string) => this.play(url, name, true) })
      } else if (this.page === 'dav') {
        DavPanel({ onClose: () => { this.page = '' },
          onDownload: (url: string, name: string, headers: Record<string, string>) => { this.add(url, name, headers) } })
      } else {
        Flex({ direction: this.wide ? FlexDirection.Row : FlexDirection.ColumnReverse }) {
          this.navigation()
          Column() { this.mainPage() }.flexGrow(1).flexShrink(1).flexBasis(0).width('100%').height('100%')
        }.height('100%').width('100%')
      }
      if (this.mediaUrl) {
        MediaPanel({ url: this.mediaUrl, title: this.mediaTitle, preview: this.preview, playlist: this.playlist,
          onClose: () => { this.mediaUrl = '' } })
      }
    }.width('100%').height('100%').backgroundColor(paper)
    .onAreaChange((_old: Area, area: Area) => { this.wide = Number(area.width) >= 720 })
  }
}
