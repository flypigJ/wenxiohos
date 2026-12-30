import { longPressMenu, sheetMaterial } from '../core/SystemMaterial'
import { pressLight, rowPress } from '../core/TouchLight'
import { Backdrop, backdropOf, CardSurface, cardSurface, WallAsset, wallAssets } from '../core/Backdrop'
import { BackdropLayer, cardEffect, cardLight } from '../core/BackdropLayer'
import { BackdropEditor } from '../core/BackdropEditor'
import { WallpaperFile } from '../core/WallpaperFile'
import { IconAction, Sections, EmptyList, FavoriteNameDialog, ShareCodeDialog } from '../core/Controls'
import { mobileCommand, ThunderCommand } from '../cloud/Commands'
import { localCloudCommand } from '../cloud/QuarkCommand'
import { CommandHistory, CommandRecord, ParsedCommand } from '../core/CommandHistory'
import { CommandHistoryPanel } from '../core/CommandHistoryPanel'
import { FavoriteEntry, FileFavorite } from '../cloud/FileFavorites'
import { SharedFavoritesPanel } from '../cloud/SharedFavoritesPanel'
import { arrangedDrives, DriveLayout, readLayout } from '../cloud/DriveLayout'
import { DriveLayoutEditor } from '../cloud/DriveLayoutEditor'
import { canList } from '../cloud/ExtraShares'
import { SearchPanel } from '../search/SearchPanel'
import { SymbolGlyphModifier } from '@kit.ArkUI'
import { HdsTabs, hdsMaterial } from '@kit.UIDesignKit'
import { driveIcon } from '../core/DriveIcons'
import { touchFeedback } from '../core/Feedback'
import { AccountRow, AccountStore } from '../cloud/AccountStore'
import { AccountPicker } from '../cloud/AccountPicker'
import { DriveOverview, profileCaption } from '../cloud/DriveOverview'
import { Capacity } from '../cloud/drives/Protocol'
import { DriveLogin } from '../cloud/DriveLogin'
import { DriveGroup, DriveStatus, Presence } from '../cloud/AccountGroups'
import { nativeManagement } from '../cloud/Capabilities'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { common, ConfigurationConstant } from '@kit.AbilityKit'
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit'
import { scanBarcode } from '@kit.ScanKit'
import { webview } from '@kit.ArkWeb'
import { Link, parseLinks, kind, libraryLink, displayUrl, correctShareCode, retainShareCodes } from '../core/Links'
import { Provider, providers } from '../core/Providers'
import { Library, colors, tabForeground } from '../core/Library'
import { CloudPanel } from '../cloud/CloudPanel'
import { DocumentReceipt, DownloadPlayback, FolderPlaylist, MediaOpening, MediaRefresh, PrepareMedia, SaveOriginal } from '../media/MediaFormat'
import { MediaNotice } from '../media/PlayerControls'
import { MediaPanel, MediaItem } from '../media/MediaPanel'
import { VideoControls } from '../media/purapily/components/VideoControls'
import { windowAppearance } from '../core/WindowAppearance'
import { TransferPanel } from '../transfers/TransferPanel'
import { Queue } from '../transfers/Queue'
import { TemporaryCopies } from '../cloud/TemporaryCopies'
import { OriginalRecovery } from '../cloud/OriginalRecovery'
import { UploadQueue } from '../cloud/uploads/UploadQueue'
import { DriveCopy } from '../cloud/copy/DriveCopy'
import { Download, Phase, displaySize } from '../transfers/TransferModel'

const tabs: string[] = ['解析', '网盘', '传输', '我的']
const symbols: Resource[] = [$r('sys.symbol.doc_text_badge_magnifyingglass'), $r('sys.symbol.icloud'),
  $r('sys.symbol.arrow_down_circle'), $r('sys.symbol.person')]
const ink: Resource = $r('app.color.ink')
const sub: Resource = $r('app.color.muted')
const paper: Resource = $r('app.color.start_window_background')
const emptyLink: Link = { url: '', platform: '', code: '', name: '', label: '' }

@Entry
@Component
struct Index {
  private routes: NavPathStack = new NavPathStack()
  @StorageProp('edgeTop') private edgeTop: number = 0
  @StorageProp('edgeBottom') private edgeBottom: number = 0
  @StorageProp('edgeLeft') private edgeLeft: number = 0
  @StorageProp('edgeRight') private edgeRight: number = 0
  @StorageProp('nightMode') private nightMode: boolean = false
  @State private backdrop: Backdrop = backdropOf()
  @State private dayImage: string = ''
  @State private nightImage: string = ''
  @State private screenWidth: number = 360
  @State private screenHeight: number = 780
  @State private tab: number = 0
  @State private page: string = ''
  @State private foreground: boolean = true
  @State private raw: string = ''
  @State private links: Link[] = []
  private parsedUrls: string[] = []
  private codeDialog?: CustomDialogController
  private parseRevision: number = 0
  @State private selected: Link = emptyLink
  @State private personal: boolean = false
  private temporaryId: string = ''
  private uploadId: string = ''
  private sharedTarget: string = ''
  private personalTarget: string = ''
  private favoriteValid?: () => boolean
  private favoriteMatches?: (row: FileFavorite) => boolean
  private sharedSelection?: FavoriteEntry
  private sharedRound: number = 0
  private sharedBack?: () => boolean
  @State private sharedSheet: boolean = false
  @State private web: boolean = false
  @State private preparingMedia: boolean = false
  @State private openProblem: string = ''
  private mediaLoad?: PrepareMedia
  private openAttempt?: MediaOpening
  @State private mediaUrl: string = ''
  private mediaHeaders: Record<string, string> = {}
  private mediaSize: number = 0
  private mediaCloud: boolean = false
  private mediaValid: () => boolean = () => true
  private releaseMedia?: () => void
  private renewMedia?: MediaRefresh
  private downloading?: DownloadPlayback
  private mediaFolder?: FolderPlaylist
  private downloadOriginal?: SaveOriginal
  private mediaDocument?: DocumentReceipt
  @State private mediaTitle: string = ''
  @State private preview: boolean = false
  @State private playlist: MediaItem[] = []
  @State private revision: number = 0
  @State private accent: string = colors[0]
  @State private wide: boolean = false
  @State private appearance: string = '跟随系统'
  @State private compact: boolean = false
  @State private remember: boolean = false
  @State private ready: boolean = false
  @State private favorites: Link[] = []
  private savingFavorite: boolean = false
  private favoriteRevision: number = 0
  private favoriteDialog?: CustomDialogController
  private openRevision: number = 0
  private shareScroller: Scroller = new Scroller()
  @State private history: Link[] = []
  @State @Watch('makeGroups') private filter: string = ''
  @State private driveGroups: DriveGroup[] = []
  @State @Watch('makeGroups') private managing: boolean = false
  @State private layoutSheet: boolean = false
  private layout: DriveLayout = readLayout(providers, '')
  @State private accountSheet: boolean = false
  @State private accountRound: number = 0
  @State private accountProvider: Provider = providers[0]
  @State private quotas: Map<string, Capacity> = new Map()
  @State private profiles: Map<string, AccountRow[]> = new Map()
  @State private quotaStates: Map<string, string> = new Map()
  private overview?: DriveOverview
  @State private adding: boolean = false
  @State private reloginId: string = ''
  private afterSheet?: () => void
  private loginState: DriveStatus = new DriveStatus()
  @State private pullingAccounts: boolean = false
  @StorageLink('sharedText') @Watch('receive') received: string = ''
  private cloudBack?: () => boolean
  private shownCloud?: () => boolean
  private waitingCloud?: (shown: boolean) => void
  private transferBack?: () => boolean
  private searchBack?: () => boolean
  private mediaBack?: () => boolean
  private library?: Library
  private command?: ThunderCommand
  private parsedCommand?: ParsedCommand
  private openingCommand?: ParsedCommand
  @State private commandSheet: boolean = false
  @State private reusedPlatform: string = ''
  @State private resolving: boolean = false

  private stopCommand(): void {
    this.command?.cancel()
    this.command = undefined
    this.resolving = false
  }

  aboutToDisappear(): void {
    this.openRevision++
    this.sharedSelection = undefined
    this.sharedBack = undefined
    this.sharedSheet = false
    this.favoriteValid = undefined
    this.favoriteMatches = undefined
    this.overview?.reset()
    this.overview = undefined
    this.stopCommand()
    this.openingCommand = undefined
    this.parsedCommand = undefined
    this.commandSheet = false
    this.favoriteDialog?.close()
    this.codeDialog?.close()
    this.openAttempt?.cancel?.()
    this.openAttempt = undefined
    this.mediaLoad = undefined
    this.releaseMedia?.()
    this.releaseMedia = undefined
  }

  private resolvedCommand(platform: string, text: string, target: string, revision: number, local?: Link): void {
    const results = local ? [local] : parseLinks(target)
    if (results.length !== 1 || results[0].platform !== platform) throw new Error('请核对口令所属网盘')
    const parsed = new ParsedCommand(platform, this.remember ? text : '', results[0], revision)
    if (!parsed.matches(results[0])) throw new Error('未找到有效的分享地址')
    this.fill(target)
    this.links = results
    this.parsedUrls = [results[0].url]
    this.parsedCommand = parsed
  }

  private shareOpened(link: Link, count: number): void {
    const parsed = this.openingCommand
    if (!parsed || this.personal || this.page !== 'cloud' || !parsed.matches(this.selected) || !parsed.matches(link)) return
    this.openingCommand = undefined
    if (!this.remember || !this.library || !parsed.text) return
    CommandHistory.record(this.context(), parsed, link, count).catch(() => this.toast('未能保存口令历史'))
  }

  private async eraseCommands(): Promise<boolean> {
    this.stopCommand()
    this.openingCommand = undefined
    this.commandSheet = false
    try {
      await CommandHistory.clear(this.context())
      return true
    } catch { return false }
  }

  private changeHistory(value: boolean): void {
    try {
      if (!this.library) throw new Error('preferences')
      this.library.setRemember(value)
    } catch { this.toast('未能更改历史记录设置'); return }
    this.remember = value
    if (!value) {
      this.history = []
      this.eraseCommands().then((ok: boolean) => { if (!ok) this.toast('口令历史未能清除') })
    }
  }

  private reuseCommand(item: CommandRecord): void {
    if (!this.commandSheet || !this.remember || this.page || this.tab !== 0) return
    this.fill(item.text)
    // Reuse only restores the original input and its provider. In particular,
    // it cannot send a command to a provider or to resource search on its own.
    this.links = []
    this.parsedUrls = []
    this.reusedPlatform = item.platform
  }

  private async resolveThunder(text: string): Promise<void> {
    if (this.raw !== text || this.resolving || this.tab !== 0 || this.page || this.commandSheet) return
    const revision = CommandHistory.revision()
    const task = new ThunderCommand()
    this.command = task
    this.resolving = true
    try {
      const link = await task.resolve(text)
      if (task === this.command && this.raw === text && this.tab === 0 && !this.page && !this.commandSheet) {
        this.resolvedCommand('xunlei', text, link, revision)
      }
    } catch {
      if (task === this.command) this.toast('未找到有效的迅雷分享，请检查口令或粘贴完整链接')
    } finally {
      if (task === this.command) this.stopCommand()
    }
  }

  private resolveLocal(platform: string, text: string): void {
    if (this.raw !== text || this.tab !== 0 || this.page || this.commandSheet || this.resolving) return
    try {
      if (platform === 'c139') {
        this.resolvedCommand(platform, text, mobileCommand(text), CommandHistory.revision())
      } else {
        const share = localCloudCommand(platform, text)
        this.resolvedCommand(platform, text, share.url, CommandHistory.revision(), share)
      }
    } catch (err) { this.toast((err as Error).message) }
  }

  private chooseCommand(): void {
    const text = this.raw
    if (text.length > 2000) { this.toast('请只粘贴本次口令，最多 2000 字'); return }
    this.getUIContext().showActionSheet({
      title: '选择口令所属的网盘',
      message: '夸克、UC 需要含链接的分享文案。仅选择迅雷时会将输入内容发送给迅雷。',
      sheets: [
        { title: '夸克网盘', action: () => { this.resolveLocal('quark', text) } },
        { title: 'UC网盘', action: () => { this.resolveLocal('uc', text) } },
        { title: '移动云盘', action: () => { this.resolveLocal('c139', text) } },
        { title: '发送给迅雷解析', action: () => { this.resolveThunder(text) } }
      ],
      confirm: { value: '取消', action: () => {} }
    })
  }

  aboutToAppear(): void {
    this.overview = new DriveOverview(
      (id: string, rows: AccountRow[]) => { this.profiles.set(id, rows) },
      (id: string, state: string) => { this.quotaStates.set(id, state) })
    this.start()
    this.receive()
  }

  onPageHide(): void {
    this.foreground = false
    this.shownCloud = undefined
  }

  onPageShow(): void {
    this.foreground = true
    this.resumeCloud()
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext
  }

  private async start(): Promise<void> {
    let seen: string[] = []
    try {
      const library = new Library(this.context())
      // The appearance editor can open before account discovery completes.
      this.showBackground(WallpaperFile.restore(this.context(), library.background()))
      this.library = library
      this.layout = readLayout(providers, this.library.driveLayout())
      seen = providers.filter((p: Provider) => library.option('signedIn.' + p.id, false)).map((p: Provider) => p.id)
      this.reload()
    } catch { this.toast('未能读取本地收藏和偏好') }
    try { await AccountStore.init(this.context()) } catch { this.toast('未能打开本机账号库，请稍后重试') }
    this.loginState.reset(seen)
    this.makeGroups()
    if (this.tab === 1) this.refreshAccounts()
    try {
      DriveCopy.cleanup(this.context()).catch(() => this.toast('复制缓存未能清理'))
      await Queue.init(this.context(), new OriginalRecovery())
      TemporaryCopies.init(this.context())
      UploadQueue.setConcurrency(Queue.options().crossTransferConcurrent)
      try { await UploadQueue.restore(this.context()) } catch { this.toast('未能读取中断的跨盘复制任务') }
      this.ready = true
    } catch { this.toast('传输服务启动失败，其他页面仍可使用') }
  }

  private reloadFavorites(): void {
    if (!this.library) return
    const revision = ++this.favoriteRevision
    this.favorites = this.library.read('favorites')
    this.library.favoriteCodes(this.favorites).then((items: Link[]) => {
      if (revision === this.favoriteRevision) {
        this.favoriteRevision++
        this.favorites = items
      }
    }).catch(() => { if (revision === this.favoriteRevision) this.toast('未能读取收藏的提取码') })
  }

  private reload(): void {
    if (!this.library) return
    this.reloadFavorites()
    this.remember = this.library.option('remember', true)
    this.history = this.remember ? this.library.read('history') : []
    if (!this.remember) this.eraseCommands().then((ok: boolean) => { if (!ok) this.toast('口令历史未能清除') })
    this.compact = this.library.option('compact', false)
    this.accent = this.library.color()
    this.changeMode(this.library.appearance(), false)
  }

  private showBackground(value: Backdrop): void {
    const context = this.context()
    this.dayImage = value.day.image ? WallpaperFile.uri(context, value.day.image) : ''
    this.nightImage = value.night.image ? WallpaperFile.uri(context, value.night.image) : ''
    this.backdrop = value
  }

  private saveBackground(value: Backdrop): boolean {
    if (!this.library || this.page !== 'background' || !this.routes.getAllPathName().includes('background')) return false
    const context = this.context()
    const assets = wallAssets(value)
    const previous = wallAssets(this.backdrop)
    if (assets.some((file: WallAsset) => !WallpaperFile.uri(context, file))) {
      this.toast('请更换或移除不可用的背景')
      return false
    }
    try { this.library.saveBackground(JSON.stringify(value)) } catch {
      this.toast('无法保存背景，请检查剩余空间')
      return false
    }
    this.showBackground(value)
    for (const file of previous) {
      if (!assets.some((asset: WallAsset) => file.name === asset.name)) WallpaperFile.remove(context, file)
    }
    return true
  }

  private night(): boolean {
    return this.appearance === '深色' || (this.appearance === '跟随系统' && this.nightMode)
  }

  private backgroundUri(): string { return this.night() ? this.nightImage : this.dayImage }

  private cards(nested: boolean = false): CardSurface {
    if (nested) return { tint: '', frosted: false, light: false, adjustable: false }
    return cardSurface(this.backdrop, this.night(), !!this.backgroundUri())
  }

  private headingColor(): Resource { return this.backgroundUri() ? ink : sub }

  private changeMode(label: string, save: boolean): void {
    try {
      const mode = label === '深色' ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK :
        label === '浅色' ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET
      this.context().getApplicationContext().setColorMode(mode)
      this.appearance = label
      if (save) this.library?.setOption('appearance', label)
    } catch { this.toast('无法切换外观') }
  }

  private async openLocal(): Promise<void> {
    const options = new picker.DocumentSelectOptions()
    options.maxSelectNumber = 1
    try {
      const files = await new picker.DocumentViewPicker(this.context()).select(options)
      if (!files.length) return
      const file = await fs.open(files[0], fs.OpenMode.READ_ONLY)
      const title = file.name
      await fs.close(file)
      this.play(files[0], title, kind(title) !== 'media')
    } catch { this.toast('无法读取文件，请检查访问权限') }
  }

  private receive(): void {
    if (this.received) {
      this.mediaUrl = ''
      this.fill(this.received)
      this.received = ''
    }
  }

  private go(name: string): void {
    const names = this.routes.getAllPathName()
    if (names.includes(name)) return
    this.shownCloud = undefined
    if (name === 'transfers') this.transferBack = undefined
    if (name === 'cloud') this.cloudBack = undefined
    this.openRevision++
    if (name !== 'media') this.page = name
    this.routes.pushPathByName(name, undefined)
  }

  private routeBack(name: string): void {
    const names = this.routes.getAllPathName()
    if (names[names.length - 1] !== name) return
    if (name === 'transfers') this.transferBack = undefined
    if (name === 'media' && this.openAttempt) {
      const attempt = this.openAttempt
      this.openAttempt = undefined
      attempt.cancel?.()
    }
    if (name === 'cloud') {
      this.cloudBack = undefined
      this.waitingCloud?.(false)
      this.waitingCloud = undefined
    }
    this.openRevision++
    this.routes.pop()
  }

  private bindCloudLogin(handler: (platform: string, owner: string) => boolean): () => void {
    return Queue.onExpiredOriginal((platform: string, owner: string): boolean => {
      const names = this.routes.getAllPathName()
      const top = names[names.length - 1]
      const transfer = top === 'media' ? names.length - 2 : names.length - 1
      // Revoke the matching account now. Its login UI waits for the original
      // destination to be visible again, even if a local video covers the list.
      const covered = this.page === 'transfers' && names[transfer] === 'transfers' && names[transfer - 1] === 'cloud'
      // pop() can uncover the cloud route before its onShown callback runs.
      const returning = this.page === 'transfers' && !!this.cloudBack
      const topCloud = top === 'cloud' && !this.mediaUrl && (this.page === 'cloud' || returning)
      return (topCloud || covered) && this.selected.platform === platform && handler(platform, owner)
    })
  }

  private cloudVisible(): boolean {
    const names = this.routes.getAllPathName()
    return this.foreground && !!this.cloudBack && this.shownCloud === this.cloudBack &&
      this.page === 'cloud' && !this.mediaUrl && names[names.length - 1] === 'cloud'
  }

  private whenCloudVisible(): Promise<boolean> {
    const panel = this.cloudBack
    if (!panel || !this.routes.getAllPathName().includes('cloud')) return Promise.resolve(false)
    if (this.cloudVisible()) return Promise.resolve(true)
    this.waitingCloud?.(false)
    return new Promise<boolean>((resolve) => {
      this.waitingCloud = (shown: boolean) => resolve(shown && panel === this.cloudBack && this.cloudVisible())
    })
  }

  private resumeCloud(): void {
    if (!this.waitingCloud || !this.cloudVisible()) return
    const complete = this.waitingCloud
    this.waitingCloud = undefined
    complete(true)
  }

  private shown(name: string): void {
    this.syncRoute()
    const names = this.routes.getAllPathName()
    if (name === 'media' && this.preparingMedia && !this.openProblem) {
      this.loadFile()
      return
    }
    if (name !== 'cloud' || names[names.length - 1] !== name) return
    this.shownCloud = this.cloudBack
    this.resumeCloud()
  }

  private retryDownloadLogin(item: Download): boolean {
    if (this.tab !== 2 || this.page || this.mediaUrl || !AccountStore.expiredOwner(item.platform, item.owner)) return false
    const provider = providers.find((p: Provider) => p.id === item.platform)
    if (!provider || Queue.all().filter((row: Download) => row.tid === item.tid && row.file === item.file &&
      row.platform === item.platform && row.owner === item.owner).length !== 1) return false
    this.drive(provider, true, true, item.owner)
    return true
  }

  private bindCloudBack(handler: () => boolean): () => void {
    this.waitingCloud?.(false)
    this.waitingCloud = undefined
    this.cloudBack = handler
    return (): void => {
      // The previous destination may finish its exit after a new one mounts.
      if (this.cloudBack === handler) {
        this.cloudBack = undefined
        this.waitingCloud?.(false)
        this.waitingCloud = undefined
      }
    }
  }

  private openTransfers(): void {
    if (!this.cloudVisible()) return
    if (!this.ready) { this.toast('传输尚未就绪，请稍后重试'); return }
    this.go('transfers')
  }

  private bindTransferBack(handler: () => boolean): () => void {
    this.transferBack = handler
    return (): void => {
      if (this.transferBack === handler) this.transferBack = undefined
    }
  }

  private systemTransferBack(): boolean {
    const names = this.routes.getAllPathName()
    if (names[names.length - 1] !== 'transfers') return false
    const handler = this.transferBack
    if (handler && !handler() && this.transferBack === handler) this.routeBack('transfers')
    return true
  }

  private systemCloudBack(): boolean {
    const names = this.routes.getAllPathName()
    if (names[names.length - 1] !== 'cloud') return false
    if (this.page === 'transfers') return true
    // During a transition, a missing handler is not proof of the root folder.
    // Pop exactly one route only when this panel reports it has no inner level.
    const handler = this.cloudBack
    if (handler && !handler() && this.cloudBack === handler) this.routeBack('cloud')
    return true
  }

  private syncRoute(): void {
    const names = this.routes.getAllPathName()
    if (!names.includes('transfers')) this.transferBack = undefined
    if (!names.includes('cloud')) {
      this.cloudBack = undefined
      this.shownCloud = undefined
      this.waitingCloud?.(false)
      this.waitingCloud = undefined
      this.openingCommand = undefined
      this.favoriteValid = undefined
      this.favoriteMatches = undefined
      this.personalTarget = ''
      this.sharedTarget = ''
    }
    if (!names.includes('media')) {
      const attempt = this.openAttempt
      this.openAttempt = undefined
      this.mediaLoad = undefined
      this.preparingMedia = false
      this.openProblem = ''
      this.mediaBack = undefined
      attempt?.cancel?.()
      this.releaseMedia?.()
      this.releaseMedia = undefined
      this.mediaUrl = ''
      this.mediaTitle = ''
      this.mediaHeaders = {}
      this.mediaSize = 0
      this.mediaCloud = false
      this.mediaValid = () => true
      this.renewMedia = undefined
      this.downloading = undefined
      this.mediaFolder = undefined
      this.downloadOriginal = undefined
      this.mediaDocument = undefined
      this.playlist = []
    }
    const page = names.includes('transfers') ? 'transfers' : names.includes('cloud') ? 'cloud' : names.includes('search') ? 'search' :
      names.includes('background') ? 'background' : ''
    if (page !== this.page) this.openRevision++
    this.page = page
    if (!this.page && !this.mediaUrl && this.tab === 1) this.refreshAccounts()
  }

  onBackPress(): boolean {
    if (this.page === 'transfers' && !this.mediaUrl) { this.systemTransferBack(); return true }
    if (this.routes.size()) return this.systemCloudBack()
    if (this.sharedSheet) {
      if (this.sharedBack?.()) return true
      this.sharedSelection = undefined
      this.sharedSheet = false
      return true
    }
    if (this.commandSheet) { this.commandSheet = false; return true }
    if (this.accountSheet) { this.accountSheet = false; return true }
    if (this.layoutSheet) { this.layoutSheet = false; return true }
    if (this.managing) { this.managing = false; return true }
    if (this.tab !== 0) { this.tab = 0; return true }
    return false
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message, duration: 2300 })
  }

  private async copy(text: string, local: boolean = false): Promise<boolean> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text)
      if (local) {
        const property = data.getProperty()
        property.shareOption = pasteboard.ShareOption.LOCALDEVICE
        data.setProperty(property)
      }
      await pasteboard.getSystemPasteboard().setData(data)
      this.toast('已复制')
      return true
    } catch { this.toast('复制失败'); return false }
  }

  private fill(text: string, typing: boolean = false): void {
    this.openRevision++
    this.sharedSelection = undefined
    this.sharedSheet = false
    this.stopCommand()
    this.commandSheet = false
    this.reusedPlatform = ''
    this.parsedCommand = undefined
    this.openingCommand = undefined
    this.codeDialog?.close()
    this.codeDialog = undefined
    if (this.routes.size()) this.routes.clear()
    this.page = ''
    this.tab = 0
    this.raw = text.slice(0, 32768)
    this.parseRevision++
    let parsed = parseLinks(this.raw)
    if (!parsed.length && this.raw.length <= 2000) {
      const app = /(quark|uc):\/\/share\/?\?/.exec(this.raw)
      if (app) {
        try { parsed = [localCloudCommand(app[1], this.raw)] } catch {}
      }
    }
    this.links = typing ? retainShareCodes(parsed, this.parsedUrls, this.links) : parsed
    this.parsedUrls = parsed.map((item: Link) => item.url)
  }

  private editCode(item: Link, index: number): void {
    if (!correctShareCode(item, '', true)) return
    const revision = ++this.openRevision
    const parsed = this.parseRevision
    this.codeDialog = new CustomDialogController({
      builder: ShareCodeDialog({ platform: item.platform, label: item.label, original: item.code,
        commit: (code: string) => {
          if (!this.inputCurrent(revision) || parsed !== this.parseRevision || this.links[index]?.url !== item.url) return
          const updated = correctShareCode(item, code, true)
          if (!updated) { this.toast('请核对分享提取码'); return }
          const next = this.links.slice()
          next[index] = updated
          this.parseRevision++
          this.links = next
          this.codeDialog = undefined
        } }),
      alignment: DialogAlignment.Center
    })
    this.codeDialog.open()
  }

  private inputCurrent(revision: number): boolean {
    return revision === this.openRevision && this.tab === 0 && !this.page && !this.mediaUrl && !this.routes.size()
  }

  private async paste(): Promise<void> {
    const revision = ++this.openRevision
    try {
      const data = await pasteboard.getSystemPasteboard().getData()
      if (!this.inputCurrent(revision)) return
      const text = data.getPrimaryText()
      if (text) this.fill(text)
      else this.toast('剪贴板里没有文字')
    } catch { if (this.inputCurrent(revision)) this.toast('请在输入框中长按粘贴') }
  }

  private async scan(): Promise<void> {
    if (!canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) { this.toast('当前设备不支持扫码'); return }
    const revision = ++this.openRevision
    try {
      const result = await scanBarcode.startScanForResult(this.context(), { enableAlbum: true })
      if (result.originalValue && this.inputCurrent(revision)) this.fill(result.originalValue)
    } catch { if (this.inputCurrent(revision)) this.toast('未取得扫码内容') }
  }

  private async add(url: string, name: string, headers: Record<string, string> = {}): Promise<void> {
    try {
      await Queue.add(url, name, headers)
      touchFeedback()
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
    if (done) touchFeedback()
    this.toast('已加入 ' + done + ' / ' + direct.length + ' 个下载任务')
  }

  private transferCurrent(nested: boolean): boolean {
    if (!this.foreground || this.mediaUrl || this.mediaDocument) return false
    if (!nested) return this.tab === 2 && !this.page && !this.routes.size()
    const names = this.routes.getAllPathName()
    return this.page === 'transfers' && !!this.transferBack && names[names.length - 1] === 'transfers' &&
      names[names.length - 2] === 'cloud'
  }

  private playDuringDownload(item: Download, nested: boolean = false): void {
    // Acquiring a new window retires the previous one. Reject a second tap
    // while Navigation is still presenting the player, before asking the queue.
    if (!this.transferCurrent(nested)) return
    const stream = Queue.playback(item)
    if (stream) this.play('wenxi://transfer/active', item.name, false, {}, stream.bytes, stream.valid, undefined, stream)
    else if (item.phase === Phase.Done && Queue.verify(item)) this.play(Queue.path(item), item.name, false)
    else this.toast('暂时无法播放，请稍后重试')
  }

  private prepareFile(title: string, preview: boolean, load: PrepareMedia): void {
    const names = this.routes.getAllPathName()
    if (this.page !== 'cloud' || names[names.length - 1] !== 'cloud' || this.preparingMedia ||
      this.mediaUrl || this.mediaDocument) return
    this.mediaTitle = title
    this.preview = preview
    this.mediaLoad = load
    this.openProblem = ''
    this.preparingMedia = true
    this.go('media')
  }

  // Starting here keeps the directory interactive until navigation. A quick
  // Back during the transition never needs to resolve a link or make a copy.
  private async loadFile(): Promise<void> {
    const load = this.mediaLoad
    if (!load || this.openAttempt || !this.preparingMedia) return
    const top = (): boolean => {
      const names = this.routes.getAllPathName()
      return names[names.length - 1] === 'media'
    }
    if (!top()) return
    const attempt: MediaOpening = {
      current: (): boolean => this.openAttempt === attempt && this.mediaLoad === load && top(),
      dismiss: (): void => {
        if (!attempt.current()) return
        this.openAttempt = undefined
        this.routeBack('media')
      }
    }
    this.openAttempt = attempt
    this.openProblem = ''
    try { await load(attempt) } catch {}
    if (!attempt.current()) return
    this.openAttempt = undefined
    this.openProblem = attempt.problem || '无法打开此文件，请重试或返回目录'
  }

  private play(url: string, title: string, preview: boolean, headers?: Record<string, string>, bytes: number = 0,
    valid: () => boolean = () => true, refresh?: MediaRefresh, download?: DownloadPlayback,
    folder?: FolderPlaylist, release?: () => void, original?: SaveOriginal,
    document?: DocumentReceipt): void {
    if (this.mediaUrl || this.mediaDocument || !valid()) { release?.(); return }
    this.releaseMedia = release
    this.mediaValid = valid
    this.renewMedia = refresh
    this.downloading = download
    this.downloadOriginal = original
    this.mediaDocument = document
    this.mediaHeaders = headers ?? {}
    this.mediaSize = bytes
    this.mediaCloud = headers !== undefined
    const items: MediaItem[] = []
    if (!preview && !this.mediaCloud) {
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
    this.mediaFolder = this.mediaCloud && !preview && !download ? folder : undefined
    this.playlist = this.mediaFolder ? this.mediaFolder.items : items.some((v: MediaItem) => v.url === url) ? items : []
    this.mediaTitle = title
    this.preview = preview
    this.mediaUrl = url
    this.openAttempt = undefined
    this.mediaLoad = undefined
    this.preparingMedia = false
    this.openProblem = ''
    this.go('media')
  }

  private saved(link: Link): Link | undefined {
    const entry = libraryLink(link)
    return entry ? this.favorites.find((item: Link) => item.url === entry.url) : undefined
  }

  private starred(link: Link): boolean {
    const stored = this.saved(link)
    return !!stored && (!link.code || link.code === stored.code)
  }

  private async star(link: Link): Promise<void> {
    const entry = libraryLink(link)
    if (!entry || !this.library || this.savingFavorite) return
    const remove = this.starred(link)
    const other = this.favorites.filter((item: Link) => item.url !== entry.url)
    if (!remove && other.length >= 100) { this.toast('收藏已满，请先移除不再使用的链接'); return }
    this.savingFavorite = true
    this.favoriteRevision++
    try {
      await this.library.favorite(entry, remove)
      this.reloadFavorites()
      touchFeedback()
      this.toast(remove ? '已移除收藏' : entry.code ? '已收藏链接和提取码' : '已收藏链接')
    } catch {
      this.toast('未能更新收藏，请解锁设备后重试')
    } finally { this.savingFavorite = false }
  }

  private nameFavorite(item: Link): void {
    if (this.savingFavorite || !this.saved(item)) return
    this.favoriteDialog = new CustomDialogController({
      builder: FavoriteNameDialog({ original: item.alias ?? '', fallback: item.label,
        commit: (alias: string) => { this.renameFavorite(item, alias) } }),
      alignment: DialogAlignment.Center
    })
    this.favoriteDialog.open()
  }

  private async renameFavorite(item: Link, alias: string): Promise<void> {
    const library = this.library
    if (!library || this.savingFavorite) return
    this.savingFavorite = true
    this.favoriteRevision++
    try {
      const next = await library.renameFavorite(this.favorites, item, alias)
      this.favoriteRevision++
      this.favorites = next
      touchFeedback()
    } catch {
      this.toast('未能修改收藏名称，请检查内容后重试')
    } finally { this.savingFavorite = false }
  }

  private clearRecent(item?: Link): void {
    const history = this.history
    const revision = ++this.openRevision
    this.getUIContext().showAlertDialog({
      title: item ? '删除这条打开记录？' : '清空最近打开？',
      message: item ? '仅删除这条记录，收藏和网盘文件会保留。' : '将移除全部打开记录和口令历史，收藏和网盘文件会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: item ? '删除' : '清空', fontColor: $r('app.color.danger'), action: () => {
        if (!this.inputCurrent(revision) || history !== this.history) return
        if (!item) this.eraseCommands().then((ok: boolean) => { if (!ok) this.toast('口令历史未能清除') })
        const next: Link[] = item ? history.filter((row: Link) => row.url !== item.url) : []
        try {
          if (!this.library) throw new Error('history')
          this.library.persist('history', next, true)
          this.history = next
          touchFeedback()
        } catch { this.toast('未能删除打开记录，请稍后重试') }
      } }
    })
  }

  private showFiles(): void {
    if (this.page || this.mediaUrl || this.sharedSheet || this.tab !== 0 && this.tab !== 3) return
    this.sharedRound = ++this.openRevision
    this.sharedSelection = undefined
    this.sharedBack = undefined
    this.sharedSheet = true
  }

  private async openShared(): Promise<void> {
    if (this.sharedSheet) return
    const item = this.sharedSelection
    this.sharedSelection = undefined
    this.sharedBack = undefined
    if (!item || this.sharedRound !== this.openRevision || this.page || this.mediaUrl ||
      this.tab !== 0 && this.tab !== 3) return
    const tab = this.tab
    const revision = ++this.openRevision
    try {
      const link = await item.open()
      if (this.openRevision !== revision || this.tab !== tab || this.mediaUrl || this.page || this.sharedSheet) return
      if (!item.valid()) throw new Error('收藏已变化')
      if (item.personal) {
        const provider = providers.find((entry: Provider) => entry.id === item.platform)
        if (!provider || link || !nativeManagement(provider.id)) throw new Error('网盘不可用')
        this.drive(provider, true, false, '', '', '', item)
      } else if (link && link.platform === item.platform) {
        await this.open(link, item.id)
      } else throw new Error('原分享已变化')
    } catch {
      if (this.openRevision === revision) this.toast('收藏或账号已变化，请重新选择')
    }
  }

  private async open(link: Link, sharedTarget: string = ''): Promise<void> {
    if (this.page === 'cloud' || this.page === 'transfers' || this.mediaUrl) return
    const revision = ++this.openRevision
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
    const entry = libraryLink(link)
    const stored = link.code || link.manualCode ? undefined : this.saved(link)
    const parsed = !sharedTarget && this.tab === 0 && !this.page && this.parsedCommand?.matches(link) ? this.parsedCommand : undefined
    let target = stored ?? link
    if (stored && !stored.code && this.library) {
      const previous = this.tab
      const page = this.page
      try {
        const fresh = (await this.library.favoriteCodes([stored]))[0]
        if (!fresh || fresh.url !== stored.url || revision !== this.openRevision || this.tab !== previous ||
          this.page !== page || this.mediaUrl || !this.saved(link)) return
        target = fresh
      } catch {
        if (revision === this.openRevision) this.toast('未能读取收藏的提取码')
        return
      }
    }
    const deepCommand = this.tab === 0 && !this.page && /(?:quark|uc):\/\/share\/?\?/.test(this.raw)
    if (!sharedTarget && this.remember && entry && !parsed && !deepCommand) {
      const recent: Link = { url: entry.url, name: entry.name, platform: entry.platform, label: entry.label, code: '' }
      this.history = [recent].concat(this.history.filter((item: Link) => item.url !== recent.url)).slice(0, 30)
      try { this.library?.persist('history', this.history) } catch { this.toast('未能保存打开记录') }
    }
    this.openingCommand = parsed
    this.selected = target
    this.sharedTarget = sharedTarget
    this.personalTarget = ''
    this.favoriteValid = undefined
    this.favoriteMatches = undefined
    this.temporaryId = ''
    this.uploadId = ''
    this.personal = false
    this.adding = false
    this.reloginId = ''
    this.web = !canList(link.platform) && !['aliyun', 'quark', 'uc', 'xunlei'].includes(link.platform)
    this.go('cloud')
  }

  private chooseDrive(p: Provider): void {
    if (this.page || this.mediaUrl) return
    if (!nativeManagement(p.id)) return
    if (this.managing) { this.accounts(p); return }
    const status = this.loginState.state(p.id)
    if (status === Presence.Active || AccountStore.expired(p.id)) { this.drive(p, true); return }
    if (p.id === 'lanzou') {
      const opened = ++this.openRevision
      const current = (): boolean => opened === this.openRevision && this.tab === 1 && !this.page &&
        !this.mediaUrl && !this.managing && !this.accountSheet && !this.routes.size()
      this.getUIContext().showAlertDialog({
        title: '登录' + p.label + '？',
        message: '登录后可管理网盘文件。解析分享链接无需登录。',
        buttons: [
          { value: '确认', action: () => { if (current()) this.drive(p, true) } },
          { value: '解析分享链接', action: () => { if (current()) this.openShareInput() } },
          { value: '取消', action: () => {} }
        ]
      })
      return
    }
    this.getUIContext().showAlertDialog({
      title: '登录' + p.label + '？',
      message: status === Presence.Check ? '将打开官网验证登录状态。' : '登录后可以浏览和管理网盘文件。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '确认', action: () => {
        if (!this.page && !this.mediaUrl && this.tab === 1) this.drive(p, true)
      } }
    })
  }

  private openShareInput(): void {
    this.switchTab(0)
    const revision = this.openRevision
    // Let the dialog close and the tab transition finish before requesting keyboard focus.
    this.getUIContext().postDelayedFrameCallback({ onIdle: () => {}, onFrame: () => {
      if (!this.inputCurrent(revision)) return
      try { this.shareScroller.scrollEdge(Edge.Top) } catch {}
      try { this.getUIContext().getFocusController().requestFocus('share-link-input') } catch {}
    } }, 240)
  }

  private accounts(provider: Provider): void {
    if (this.page || this.mediaUrl || this.accountSheet || !nativeManagement(provider.id)) return
    this.accountRound++
    this.afterSheet = undefined
    this.accountProvider = provider
    this.accountSheet = true
  }

  private chooseAccount(round: number, add: boolean, reloginId: string = ''): void {
    if (!this.accountSheet || this.accountRound !== round) return
    const provider = this.accountProvider
    this.managing = false
    this.afterSheet = () => {
      if (this.accountRound === round && !this.accountSheet) this.drive(provider, true, add, reloginId)
    }
    this.accountSheet = false
  }

  @Builder
  private accountChooser() {
    AccountPicker({ platform: this.accountProvider.id, label: this.accountProvider.label, round: this.accountRound,
      isOpen: (round: number) => this.accountSheet && this.accountRound === round,
      onAdd: (round: number) => this.chooseAccount(round, true),
      onRelogin: (round: number, id: string) => this.chooseAccount(round, true, id),
      onSelect: (round: number) => this.chooseAccount(round, false),
      onProfilesChanged: (id: string) => { this.overview?.read(id) },
      onChanged: (id: string, state: Presence) => this.noteLogin(id, state),
      onClose: (round: number) => { if (this.accountRound === round) this.accountSheet = false } })
  }

  private drive(provider: Provider, manage: boolean = false, adding: boolean = false, reloginId: string = '',
    temporaryId: string = '', uploadId: string = '', favorite?: FavoriteEntry): void {
    this.temporaryId = temporaryId
    this.uploadId = uploadId
    this.sharedTarget = ''
    this.personalTarget = favorite?.id ?? ''
    this.favoriteValid = favorite?.valid
    this.favoriteMatches = favorite?.matches
    this.adding = adding
    this.reloginId = reloginId
    const link: Link = { url: provider.home, name: provider.label, label: provider.label, platform: provider.id, code: '' }
    this.selected = link
    this.personal = manage
    this.web = !manage
    this.go('cloud')
  }

  private async backup(save: boolean): Promise<void> {
    if (!this.library || this.savingFavorite) return
    this.savingFavorite = true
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
    finally { this.savingFavorite = false }
  }

  private clearAccounts(): void {
    this.getUIContext().showAlertDialog({
      title: '退出所有网盘账号？', message: '将清除本机网盘账号、网页登录数据、口令历史、播放、复制与上传进度，以及所有账号和游客的文件收藏。收藏的分享链接和已下载文件会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '全部退出', fontColor: $r('app.color.danger'), action: async () => {
        const erased = this.eraseCommands()
        try {
          await AccountStore.clear()
          let copyCleared = true
          try { UploadQueue.forgetCopies() } catch { copyCleared = false }
          this.quotas.clear()
          if (this.overview) {
            this.overview.reset()
            this.profiles.clear()
            this.quotaStates.clear()
          }
          this.loginState.reset()
          this.makeGroups()
          for (const p of providers) this.library?.setOption('signedIn.' + p.id, false)
          webview.WebCookieManager.clearAllCookiesSync()
          webview.WebStorage.deleteAllData()
          webview.WebCookieManager.clearAllCookiesSync(true)
          webview.WebStorage.deleteAllData(true)
          const commandsCleared = await erased
          this.toast(!commandsCleared ? '已退出账号，部分本机历史未能清除' :
            copyCleared ? '已退出所有网盘账号' : '已退出账号，部分复制或上传记录未能清除')
        } catch { this.toast(await erased ? '未能清除全部网页登录数据' : '未能清除全部网页登录数据和口令历史') }
      } }
    })
  }

  @Builder
  private title(text: string) {
    Row() {
      Text(text === '网盘' && this.managing ? '账号管理' : text).fontSize(30).fontWeight(FontWeight.Bold).fontColor(ink).layoutWeight(1)
      if (text === '网盘') {
        if (this.managing) { this.action('完成', () => { this.managing = false }) }
        else {
          this.action('账号管理', () => {
            this.managing = true
            for (const p of providers) this.overview?.read(p.id)
          })
          IconAction({ glyph: $r('sys.symbol.slider_horizontal_2'), label: '网盘排序与隐藏',
            action: () => { this.layoutSheet = true } }).margin({ left: 8 })
            .bindSheet($$this.layoutSheet, this.layoutEditor(), {
              systemMaterial: sheetMaterial(),
              height: SheetSize.LARGE, showClose: false, dragBar: false })
        }
      }
      if (text === '解析') {
        if (this.remember) {
          IconAction({ glyph: $r('sys.symbol.clock'), label: '口令历史', action: () => {
            this.openRevision++
            this.stopCommand()
            this.commandSheet = true
          } }).margin({ right: 8 }).bindSheet($$this.commandSheet, this.commandHistory(), {
            systemMaterial: sheetMaterial(),
            height: SheetSize.FIT_CONTENT, showClose: false, dragBar: false })
        }
        IconAction({ glyph: $r('sys.symbol.barcode_viewfinder'), label: '扫码', action: () => { this.scan() } })
      }
    }.width('100%').height(48)
  }

  private librarySheetLimit(): number {
    return Math.max(180, Math.min(720, this.screenHeight - this.edgeTop - this.edgeBottom - 32))
  }

  @Builder
  private sharedFavorites() {
    SharedFavoritesPanel({ limit: this.librarySheetLimit(),
      close: () => { this.sharedSelection = undefined; this.sharedSheet = false },
      onBackReady: (back: () => boolean) => { this.sharedBack = back },
      copyName: (name: string) => { this.copy(name, true) },
      use: (item: FavoriteEntry) => {
        if (!this.sharedSheet || this.sharedRound !== this.openRevision || this.tab !== 0 && this.tab !== 3 ||
          this.page || this.mediaUrl || this.sharedSelection || !item.valid()) return
        this.sharedSelection = item
        this.sharedSheet = false
      } })
  }

  @Builder
  private commandHistory() {
    CommandHistoryPanel({ limit: this.librarySheetLimit(),
      close: () => { this.commandSheet = false },
      use: (item: CommandRecord) => this.reuseCommand(item),
      copyToClipboard: (text: string) => { if (this.commandSheet && this.remember) this.copy(text, true) } })
  }

  @Builder
  private action(text: string, run: () => void) {
    Button(text).attributeModifier(pressLight).height(40).fontSize(14).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft'))
      .padding({ left: 14, right: 14 }).onClick(run)
  }

  @Builder
  private favoriteMenu(item: Link) {
    Menu() {
      MenuItem({ content: '修改收藏名称' }).onClick(() => this.nameFavorite(item))
      MenuItem({ content: '复制链接' }).onClick(() => this.copy(item.url))
      if (item.code) {
        MenuItem({ content: '复制提取码' }).onClick(() => this.copy(item.code, true))
      }
      MenuItem({ content: '取消收藏' }).contentFontColor($r('app.color.danger')).onClick(() => { this.star(item) })
    }.width(208)
  }

  @Builder
  private linkCard(item: Link, index: number, recent: boolean) {
    Row({ space: 10 }) {
      if (nativeManagement(item.platform)) {
        Image(driveIcon(item.platform)).width(36).height(36).borderRadius(9).objectFit(ImageFit.Contain)
          .draggable(false).accessibilityLevel('no')
      } else {
        SymbolGlyph($r('sys.symbol.link')).fontSize(26).fontColor([$r('app.color.link')]).width(36)
      }
      Column({ space: 3 }) {
        Row({ space: 8 }) {
          Text(item.alias || item.label).fontWeight(FontWeight.Medium).fontColor(ink).fontSize(16)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          if (item.code) {
            Text('提取码 ' + item.code).fontColor(sub).fontSize(12).maxLines(1)
              .constraintSize({ maxWidth: '58%' }).textOverflow({ overflow: TextOverflow.Ellipsis })
              .onClick(() => this.copy(item.code, true)).accessibilityText('复制提取码')
          }
        }.width('100%')
        Text(displayUrl(item.url)).fontSize(13).fontColor(sub).width('100%').lineHeight(18)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Row() {
        if (index >= 0 && correctShareCode(item, '', true)) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.square_and_pencil')).fontSize(19).fontColor([ink])
          }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
            .accessibilityText(item.code ? '修改提取码' : '填写提取码').onClick(() => this.editCode(item, index))
        }
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.doc_text_on_doc_text')).fontSize(20).fontColor([ink])
        }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
          .accessibilityText('复制链接').onClick(() => this.copy(libraryLink(item)?.url ?? item.url,
            this.parsedCommand?.matches(item) === true || (item.platform === 'c139' && item.url.includes('?linkCode='))))
        if (libraryLink(item)) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph(this.starred(item) ? $r('sys.symbol.star_fill') : $r('sys.symbol.star')).fontSize(21)
              .fontColor([this.starred(item) ? '#ED9913' : sub])
          }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
            .accessibilityText(this.starred(item) ? '取消收藏' : '收藏').onClick(() => this.star(item))
        } else if (item.platform === 'direct' && kind(item.name) !== 'file') {
          IconAction({ glyph: $r('sys.symbol.arrow_down_circle'), label: '下载', action: () => { this.add(item.url, item.name) } })
        }
        if (recent) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.xmark')).fontSize(17).fontColor([sub])
          }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
            .accessibilityText('删除这条打开记录').onClick(() => this.clearRecent(item))
        }
      }
    }.padding({ left: 14, right: 6, top: this.compact ? 6 : 11, bottom: this.compact ? 6 : 11 })
      .cardStyle().borderRadius(18).width('100%')
      .attributeModifier(rowPress).onClick(() => this.open(item))
  }

  @Builder
  private shortcut(icon: Resource, label: string, action: () => void) {
    Column({ space: 8 }) {
      SymbolGlyph(icon).fontSize(26).fontColor([$r('app.color.link')])
      Text(label).fontSize(14).fontColor(ink).maxLines(1).minFontSize(12).maxFontSize(14)
    }.layoutWeight(1).padding({ top: 16, bottom: 16 }).accessibilityGroup(true).attributeModifier(rowPress).onClick(action)
  }

  @Builder
  private groupTitle(label: string) {
    Text(label).fontSize(15).fontWeight(FontWeight.Medium).fontColor(this.headingColor()).margin({ left: 12, top: 6 })
  }

  @Builder
  private shareInput() {
    Column({ space: 12 }) {
      TextArea({ text: this.raw, placeholder: '输入或粘贴分享链接、提取码或口令' })
        .id('share-link-input')
        .height(this.wide ? Math.max(88, Math.min(this.screenHeight - 224, 208)) : 120).backgroundColor(Color.Transparent).fontSize(16).fontColor(ink)
        .maxLength(32768).padding(4).onChange((v: string) => this.fill(v, true))
      Row({ space: 8 }) {
        PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
          .height(40).fontSize(16).backgroundColor(this.accent)
          .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
            if (result === PasteButtonOnClickResult.SUCCESS) this.paste()
          })
        Blank()
        if (this.raw) {
          IconAction({ glyph: $r('sys.symbol.xmark'), label: '清空', action: () => this.fill('') })
        }
      }.width('100%')
    }.padding(16).width('100%').borderRadius(20).cardStyle()
  }

  @Builder
  private shareResults() {
    if (this.links.length > 0) {
      Row() {
        Text('已识别 ' + this.links.length + ' 条').fontColor(this.headingColor()).fontSize(14)
        Blank()
        if (this.links.filter((l: Link) => l.platform === 'direct').length > 1) {
          this.action('下载全部直链', () => { this.batch() })
        } else if (this.links.length === 1 && this.raw.length <= 2000 && !this.parsedCommand &&
          ['quark', 'uc'].includes(this.links[0].platform) && this.raw.trim() !== this.links[0].url) {
          this.action('解析口令', () => this.resolveLocal(this.links[0].platform, this.raw))
        }
      }.width('100%')
      // Bind the state directly. A by-value @Builder argument would keep the
      // first card and its click handler on the next same-length share.
      ForEach(this.links, (item: Link, i: number) => { this.linkCard(item, i, false) },
        (_item: Link, i: number) => 'parse:' + this.parseRevision + ':' + i)
    } else if (this.raw.trim().length > 0) {
      if (this.resolving) {
        this.action('取消解析', () => this.stopCommand())
      } else if (this.reusedPlatform === 'xunlei') {
        this.action('发送给迅雷解析', () => { this.resolveThunder(this.raw) })
      } else if (this.reusedPlatform) {
        this.action('解析' + (this.reusedPlatform === 'quark' ? '夸克' : this.reusedPlatform === 'uc' ? 'UC' : '移动云盘') +
          '口令', () => this.resolveLocal(this.reusedPlatform, this.raw))
      } else {
        Row({ space: 8 }) {
          if (this.raw.trim().length <= 80 && !/[\r\n]/.test(this.raw.trim())) {
            this.shortcut($r('sys.symbol.magnifyingglass'), '资源搜索', () => this.go('search'))
          }
          this.shortcut($r('sys.symbol.doc_text_badge_magnifyingglass'), '解析口令', () => this.chooseCommand())
        }.width('100%').cardStyle().borderRadius(20)
      }
    } else {
      Row() {
        this.shortcut($r('sys.symbol.magnifyingglass'), '资源搜索', () => this.go('search'))
        this.shortcut($r('sys.symbol.star'), '文件收藏', () => this.showFiles())
        this.shortcut($r('sys.symbol.folder'), '本地文件', () => { this.openLocal() })
      }.width('100%').cardStyle().borderRadius(20)
      if (this.history.length > 0) {
        Row() {
          Text('最近打开').fontWeight(FontWeight.Bold).fontColor(ink).fontSize(18)
          Blank()
          IconAction({ glyph: $r('sys.symbol.trash'), label: '清除记录', action: () => this.clearRecent() })
        }.width('100%').margin({ top: 10 })
        ForEach(this.history, (item: Link) => { this.linkCard(item, -1, true) }, (item: Link) => item.url)
      }
    }
  }

  @Builder
  private parsePage() {
    if (this.wide) {
      Row({ space: 16 }) {
        Scroll(this.shareScroller) {
          Column({ space: 12 }) {
            this.title('解析')
            this.shareInput()
          }.alignItems(HorizontalAlign.Start).width('100%').padding({ top: 16, bottom: 20 })
        }.layoutWeight(1).height('100%').align(Alignment.Top)
        Scroll() {
          Column({ space: 12 }) {
            this.shareResults()
          }.alignItems(HorizontalAlign.Start).width('100%').padding({ top: 16, bottom: 20 })
        }.layoutWeight(1).height('100%').align(Alignment.Top)
      }.width('100%').height('100%').constraintSize({ maxWidth: 1080 }).padding({ left: 16, right: 16 })
    } else {
      Scroll(this.shareScroller) {
        Column({ space: 12 }) {
          this.title('解析')
          this.shareInput()
          this.shareResults()
        }.alignItems(HorizontalAlign.Start)
          .padding({ top: 16, left: 16, right: 16, bottom: this.floating() ? 92 + this.edgeBottom : 20 })
          .width('100%')
      }.width('100%').height('100%').align(Alignment.Top)
    }
  }

  @Builder
  private layoutEditor() {
    DriveLayoutEditor({ layout: this.layout, close: () => { this.layoutSheet = false },
      save: (layout: DriveLayout) => {
        if (!this.library) { this.toast('本机偏好不可用'); return }
        try {
          this.library.saveDriveLayout(JSON.stringify(layout))
          this.layout = layout
          this.makeGroups()
          this.layoutSheet = false
          touchFeedback()
        } catch { this.toast('未能保存网盘顺序') }
      } })
  }

  private makeGroups(): void {
    this.driveGroups = this.loginState.groups(arrangedDrives(providers, this.layout, this.managing), this.filter)
  }

  private async refreshAccounts(force: boolean = false, single?: Provider): Promise<void> {
    if (!single) TemporaryCopies.schedule()
    if ((!force && this.loginState.refreshing) || this.page || this.tab !== 1) return
    this.makeGroups()
    const overview = this.overview
    const quotas = new Map<string, Capacity>()
    const owners = new Map<string, () => boolean>()
    const publish = (id: string, previous: Presence, next: Presence): void => {
      // The full-list scheduler can resume one microtask after the probe.
      // Never bind that delayed result to a replacement account.
      if (next === Presence.Active && owners.get(id)?.() === false) {
        this.quotas.delete(id)
        this.loginState.update(id, Presence.Check)
        this.makeGroups()
        return
      }
      const quota = quotas.get(id)
      if (next !== Presence.Active) this.quotas.delete(id)
      else if (quota) this.setCapacity(id, quota.used, quota.total)
      if (next !== previous) this.makeGroups()
    }
    const probe = async (p: Provider, last: Presence): Promise<Presence | undefined> => {
      const check = overview?.begin(p.id, last, force, !!single)
      if (overview && !check) return undefined
      if (check) owners.set(p.id, check.current)
      if (!single) overview?.read(p.id)
      let next: Presence | undefined
      try {
        next = await DriveLogin.presence(p.id, last, (id: string, used: number, total: number) => {
          if (id === p.id) quotas.set(id, { used, total })
        }, force, () => { if (check) check.failed = true })
      } catch {
        if (check) check.failed = true
        next = last === Presence.Active ? undefined : Presence.Check
      }
      if (overview && check && !overview.finish(p.id, check, next, quotas.has(p.id))) return undefined
      if (single && next !== undefined) {
        // Commit in the same turn as validation and leave other drives' scans alone.
        this.loginState.update(p.id, next)
        publish(p.id, last, next)
      }
      return next
    }
    if (single) await probe(single, this.loginState.state(single.id))
    else await this.loginState.refresh(arrangedDrives(providers, this.layout, this.managing), probe, publish)
  }

  private noteLogin(id: string, status: Presence): void {
    TemporaryCopies.schedule()
    UploadQueue.refreshCopies()
    if (!nativeManagement(id)) return
    if (status !== Presence.Active || this.overview?.owns(id) === false) this.quotas.delete(id)
    this.overview?.changed(id)
    this.loginState.update(id, status)
    if (status !== Presence.Check) {
      try { this.library?.setOption('signedIn.' + id, status === Presence.Active) } catch {}
    }
    this.makeGroups()
  }

  @Builder
  private groupHeading(title: string) {
    Text(title).fontSize(14).fontWeight(FontWeight.Medium).fontColor(this.headingColor()).width('100%')
      .padding({ top: 10, bottom: 8, left: 12 }).textAlign(TextAlign.Start)
      .accessibilityLevel('yes')
  }

  private setCapacity(id: string, used: number, total: number): void {
    if (!Number.isSafeInteger(total) || total <= 0 || !Number.isSafeInteger(used) || used < 0) {
      this.quotas.delete(id)
      return
    }
    this.overview?.pin(id)
    this.quotas.set(id, { used, total })
  }

  private usageText(id: string): string {
    const q = this.quotas.get(id)
    if (!q || this.loginState.state(id) !== Presence.Active || this.overview?.owns(id) === false) return ''
    return displaySize(q.used) + ' / ' + displaySize(q.total)
  }

  private percent(id: string): number {
    const q = this.quotas.get(id)
    return q ? Math.min(100, q.used * 100 / q.total) : 0
  }

  private profileText(id: string): string {
    return this.managing ? '' : profileCaption(this.profiles.get(id) ?? [])
  }

  private quotaText(id: string): string {
    const value = this.usageText(id)
    const state = this.quotaStates.get(id)
    if (state === 'loading') return value || '正在刷新容量'
    if (state === 'failed') return value ? value + '（刷新失败）' : '容量读取失败'
    if (state === 'unavailable') return value ? value + '（上次）' : '暂未获取容量'
    return value
  }

  private canRetryQuota(id: string): boolean {
    if (AccountStore.expired(id)) return false
    return this.loginState.state(id) === Presence.Active || this.quotaStates.get(id) === 'failed' ||
      !!this.profiles.get(id)?.some((row: AccountRow) => row.selected && !row.expired)
  }

  private manageOpen(round: number): boolean {
    return round === this.accountRound && this.managing && this.tab === 1 && !this.accountSheet && !this.page && !this.mediaUrl
  }

  private manageLogin(p: Provider, round: number, id: string = ''): void {
    if (!this.manageOpen(round)) return
    this.managing = false
    this.drive(p, true, true, id)
  }

  @Builder
  private driveProfiles(p: Provider) {
    AccountPicker({ platform: p.id, label: p.label, round: this.accountRound, embedded: true,
      profiles: this.profiles.get(p.id) ?? [],
      isOpen: (round: number) => this.manageOpen(round),
      onRelogin: (round: number, id: string) => this.manageLogin(p, round, id),
      onAdd: (round: number) => this.manageLogin(p, round),
      onSelect: (round: number) => {
        if (this.manageOpen(round)) {
          this.managing = false
          this.chooseDrive(p)
        }
      },
      onProfilesChanged: (id: string) => { this.overview?.read(id) },
      onChanged: (id: string, state: Presence) => {
        this.noteLogin(id, state)
        if (state === Presence.Check && this.managing) this.refreshAccounts(true, p)
      } })
  }

  @Builder
  private driveSummary(p: Provider) {
    Row({ space: 8 }) {
      Row({ space: 14 }) {
        Image(driveIcon(p.id)).width(this.compact ? 32 : 38).height(this.compact ? 32 : 38).borderRadius(9)
          .objectFit(ImageFit.Contain).draggable(false).accessibilityLevel('no')
        Column({ space: 3 }) {
          Text(p.label).fontSize(16).fontColor(ink).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.profileText(p.id)) {
            Text(this.profileText(p.id)).fontColor(sub).fontSize(13).maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.quotaText(p.id)) {
            Text(this.quotaText(p.id)).fontColor(this.quotaStates.get(p.id) === 'failed' ? $r('app.color.warning') : sub)
              .fontSize(12).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.usageText(p.id)) {
            Progress({ value: this.percent(p.id), total: 100, type: ProgressType.Linear }).width('100%')
              .color(this.percent(p.id) >= 95 ? $r('app.color.warning') : $r('app.color.link'))
              .backgroundColor($r('app.color.segment_track')).style({ strokeWidth: 4 })
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (!this.managing && !this.canRetryQuota(p.id)) {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('app.color.files_chevron')])
            .margin({ right: 8 }).accessibilityLevel('no')
        }
      }.layoutWeight(1).constraintSize({ minHeight: this.compact ? 54 : 66 })
        .padding({ top: 8, bottom: 8 }).attributeModifier(rowPress)
        .accessibilityGroup(true).accessibilityText(p.label + ' ' + this.profileText(p.id) + ' ' + this.quotaText(p.id))
        .accessibilityDescription('长按管理账号').onClick(() => this.chooseDrive(p))
        .gesture(LongPressGesture().onAction(() => {
          if (nativeManagement(p.id)) { touchFeedback(); this.accounts(p) }
        }))
      if (this.quotaStates.get(p.id) === 'loading') {
        LoadingProgress().width(22).height(22).margin({ left: 9, right: 9 }).accessibilityText('正在刷新容量')
      } else if (this.canRetryQuota(p.id)) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.arrow_clockwise')).fontSize(19)
            .fontColor([this.quotaStates.get(p.id) === 'failed' ? $r('app.color.link') : sub])
        }.width(40).height(40).attributeModifier(pressLight).backgroundColor(Color.Transparent)
          .accessibilityText('刷新' + p.label + '当前账号容量').onClick(() => {
            if (!this.accountSheet && this.canRetryQuota(p.id)) this.refreshAccounts(true, p)
          })
      }
      if (this.managing) {
        IconAction({ glyph: $r('sys.symbol.plus'), label: '添加' + p.label + '账号',
          action: () => this.manageLogin(p, this.accountRound) })
      }
    }.width('100%').padding({ left: 16, right: 8 })
  }

  @Builder
  private driveRow(p: Provider, first: boolean, last: boolean) {
    ListItem() {
      Column() {
        this.driveSummary(p)
        if (this.managing && this.profiles.get(p.id)?.length) { this.driveProfiles(p) }
      }.width('100%')
    }.cardStyle().borderRadius({
      topLeft: first ? 20 : 0, topRight: first ? 20 : 0, bottomLeft: last ? 20 : 0, bottomRight: last ? 20 : 0
    })
  }

  @Builder
  private drives() {
    Column({ space: 10 }) {
      this.title('网盘')
      Search({ value: this.filter, placeholder: '搜索网盘' }).height(40).cardStyle()
        .onChange((value: string) => { this.filter = value })
      Refresh({ refreshing: $$this.pullingAccounts }) {
        this.providerList()
      }.width('100%').layoutWeight(1)
        .onRefreshing(() => { this.refreshAccounts(true).finally(() => { this.pullingAccounts = false }) })
    }.alignItems(HorizontalAlign.Start).padding({ left: 16, right: 16, top: 16 })
      .height('100%').width('100%').constraintSize({ maxWidth: 900 })
      .bindSheet($$this.accountSheet, this.accountChooser(), { systemMaterial: sheetMaterial(), height: SheetSize.FIT_CONTENT, showClose: false,
        dragBar: true, onDisappear: () => {
          const next = this.afterSheet
          this.afterSheet = undefined
          if (next && this.tab === 1 && !this.page && !this.mediaUrl) next()
        } })
  }

  @Builder
  private providerList() {
    List({ space: 6 }) {
      ForEach(this.driveGroups, (group: DriveGroup) => {
        ListItemGroup({ header: this.groupHeading(group.title) }) {
          ForEach(group.rows, (p: Provider, i: number) => {
            this.driveRow(p, i === 0, i === group.rows.length - 1)
          }, (p: Provider) => p.id)
        }.divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 66, endMargin: 16 })
      }, (group: DriveGroup) => group.title + ':' + group.rows.map((p: Provider) => p.id).join(','))
      if (!this.driveGroups.length && this.filter.trim()) {
        ListItem() { EmptyList({ glyph: $r('sys.symbol.magnifyingglass'), label: '没有匹配的网盘' }) }
      }
      if (!this.managing && !this.driveGroups.length && !this.filter.trim()) {
        ListItem() {
          Row() {
            Button('选择要显示的网盘').attributeModifier(pressLight).onClick(() => { this.layoutSheet = true })
          }.width('100%').justifyContent(FlexAlign.Center).padding(20)
        }
      }
    }.width('100%').height('100%').contentEndOffset(this.floating() ? 92 + this.edgeBottom : 12)
  }

  @Builder
  private option(label: string, action: () => void) {
    Row() {
      Text(label).fontSize(16).fontColor(ink).layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(15).fontColor([sub])
    }.width('100%').constraintSize({ minHeight: 52 }).accessibilityGroup(true).attributeModifier(rowPress).onClick(action)
  }

  @Builder
  private setting(name: string, on: () => boolean, change: (state: boolean) => void) {
    Row() {
      Text(name).fontSize(16).fontColor(ink).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: on() }).selectedColor(this.accent).onChange(change)
    }.width('100%').constraintSize({ minHeight: 52 })
  }

  @Builder
  private mine() {
    Scroll() {
      Column({ space: 12 }) {
        this.title('我的')
        this.groupTitle('外观')
        Column({ space: 8 }) {
          Row() {
            ForEach(colors, (color: string, i: number) => {
              Button({ type: ButtonType.Circle }) {
                if (this.accent === color) {
                  SymbolGlyph($r('sys.symbol.checkmark')).fontColor([Color.White]).fontSize(20)
                }
              }.attributeModifier(pressLight).width(40).height(40).backgroundColor(color)
                .accessibilityText(['蓝色', '青色', '紫色', '橙色', '青灰色'][i] + (this.accent === color ? '，已选中' : ''))
                .onClick(() => {
                  this.accent = color
                  this.library?.setOption('accent', color)
                })
            })
          }.width('100%').justifyContent(FlexAlign.SpaceAround).margin({ bottom: 8 })
          Sections({ labels: ['跟随系统', '浅色', '深色'], selected: ['跟随系统', '浅色', '深色'].indexOf(this.appearance),
            choose: (i: number) => this.changeMode(['跟随系统', '浅色', '深色'][i], true) })
          this.option('背景与材质', () => {
            if (!this.library) { this.toast('本机偏好不可用'); return }
            this.go('background')
          })
          this.setting('紧凑列表', () => this.compact, (v: boolean) => {
            this.compact = v
            this.library?.setOption('compact', v)
          })
        }.width('100%').cardStyle().padding(16).borderRadius(20)
        this.groupTitle('数据与隐私')
        Column() {
          this.setting('保留分享和口令历史', () => this.remember, (v: boolean) => this.changeHistory(v))
          this.option('导出备份', () => { this.backup(true) })
          this.option('导入备份', () => { this.backup(false) })
          this.option('退出所有网盘账号', () => this.clearAccounts())
        }.width('100%').cardStyle().padding({ left: 16, right: 16 }).borderRadius(20)
        this.groupTitle('我的收藏')
        Column() {
          this.option('文件收藏', () => this.showFiles())
        }.width('100%').cardStyle()
        .padding({ left: 16, right: 16 }).borderRadius(20)
        this.groupTitle('收藏链接  ' + this.favorites.length)
        if (this.favorites.length === 0) {
          EmptyList({ glyph: $r('sys.symbol.star'), label: '暂无收藏' })
        }
        ForEach(this.favorites, (item: Link) => {
          Column() { this.linkCard(item, -1, false) }.width('100%').borderRadius(18)
            .bindContextMenu(this.favoriteMenu(item), ResponseType.LongPress, longPressMenu())
        }, (_item: Link, i: number) => 'favorite:' + this.favoriteRevision + ':' + i)
      }.alignItems(HorizontalAlign.Start).width('100%')
        .padding({ top: 16, left: 16, right: 16, bottom: this.floating() ? 92 + this.edgeBottom : 16 }).constraintSize({ maxWidth: 850 })
    }.width('100%').height('100%').align(Alignment.Top)
  }

  private floating(): boolean {
    return !this.wide && deviceInfo.sdkApiVersion >= 23 && canIUse('SystemCapability.UIDesign.HDSComponent.Core')
  }

  private tabStyle(i: number): BottomTabBarStyle {
    const active = tabForeground(this.accent)
    return new BottomTabBarStyle({
      normal: new SymbolGlyphModifier(symbols[i]).fontColor([sub]),
      selected: new SymbolGlyphModifier(symbols[i]).fontColor([active])
    }, tabs[i]).labelStyle({ font: { size: 11 }, unselectedColor: sub, selectedColor: active })
  }

  private switchTab(index: number): void {
    if (index === this.tab) return
    this.openRevision++
    this.sharedSelection = undefined
    this.sharedSheet = false
    this.stopCommand()
    this.commandSheet = false
    this.tab = index
    this.layoutSheet = false
    this.managing = false
    if (index === 1) this.refreshAccounts()
  }

  @Builder
  private transferPage(nested: boolean) {
    TransferPanel({ revision: this.revision, nested: nested, foreground: this.foreground,
      activeTab: !this.mediaUrl && (nested ? this.page === 'transfers' : this.tab === 2 && !this.page),
      cards: this.cards(nested),
      bottomInset: !nested && this.floating() ? 92 + this.edgeBottom : 8,
      onBackReady: (handler: () => boolean) => this.bindTransferBack(handler),
      onBack: (handler: () => boolean) => { if (this.transferBack === handler) this.systemTransferBack() },
      onPlay: (url: string, name: string) => {
        if (this.transferCurrent(nested)) this.play(url, name, false)
      },
      onCopy: (name: string) => this.copy(name, true),
      onRetryLogin: (item: Download): boolean => !nested && this.transferCurrent(false) && this.retryDownloadLogin(item),
      onOpen: (platform: string, id: string) => {
        if (nested || !this.transferCurrent(false)) return
        const provider = providers.find((p: Provider) => p.id === platform)
        if (!provider || UploadQueue.location(id)?.platform !== platform) {
          this.toast('请先切换到该任务的目标账号')
          return
        }
        this.drive(provider, true, false, '', '', id)
      },
      onTemporary: (platform: string, id: string) => {
        if (nested || !this.transferCurrent(false)) return
        const p = providers.find((entry: Provider) => entry.id === platform)
        if (p) this.drive(p, true, false, '', id)
      },
      onPlayDuringDownload: (item: Download) => this.playDuringDownload(item, nested),
      onPreview: (path: string, title: string) => {
        if (this.transferCurrent(nested)) this.play(path, title, true)
      } })
  }

  @Builder
  private content() {
    TabContent() { this.parsePage() }.tabBar(this.tabStyle(0))
    TabContent() { this.drives() }.tabBar(this.tabStyle(1))
    TabContent() {
      if (this.ready) {
        this.transferPage(false)
      } else {
        Button('重试初始化传输').attributeModifier(pressLight).onClick(() => this.start())
      }
    }.tabBar(this.tabStyle(2))
    TabContent() { this.mine() }.tabBar(this.tabStyle(3))
  }

  @Builder
  private navigation() {
    if (deviceInfo.sdkApiVersion >= 23 && this.floating()) {
      HdsTabs({ index: this.tab }) {
        this.content()
      }.barPosition(BarPosition.End).barOverlap(true).barHeight(60)
        .barFloatingStyle({ barSideMargin: 16, barBottomMargin: this.edgeBottom + 8, lightColor: tabForeground(this.accent),
          systemMaterialEffect: { materialType: this.backdrop.material === 2 ? hdsMaterial.MaterialType.NONE :
              this.backdrop.material === 1 ? hdsMaterial.MaterialType.ADAPTIVE : hdsMaterial.MaterialType.IMMERSIVE,
            materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE } })
        .animationDuration(240).onChange((index: number) => this.switchTab(index))
    } else {
      Tabs({ index: this.tab, barPosition: this.wide ? BarPosition.Start : BarPosition.End }) {
        this.content()
      }.vertical(this.wide).barWidth(this.wide ? 88 : '100%').barHeight(this.wide ? '100%' : 60)
        .barBackgroundBlurStyle(this.backdrop.material === 2 ? BlurStyle.NONE : BlurStyle.COMPONENT_THICK).animationDuration(240)
        .onChange((index: number) => this.switchTab(index))
    }
  }

  private searchResult(value: string): void {
    const hit = parseLinks(value)[0]
    if (hit && hit.platform !== 'direct') this.open(hit)
    else this.fill(value)
  }

  @Builder
  private openingFile() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column({ space: 18 }) {
        if (this.openProblem) {
          MediaNotice({ message: this.openProblem, document: this.preview, action: () => { this.loadFile() } })
        } else {
          LoadingProgress().width(42).height(42).color(this.preview ? $r('app.color.link') : '#97B9FF')
            .accessibilityText(this.preview ? '正在载入预览' : '正在载入媒体')
        }
      }.padding({ left: 24, right: 24, top: this.openProblem ? (this.preview ? 56 : 60 + this.edgeTop) : 0,
        bottom: this.openProblem ? this.edgeBottom + 12 : 0 })
        .width('100%').height('100%').justifyContent(FlexAlign.Center)
      if (this.preview) {
        Row({ space: 12 }) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(22).fontColor([ink])
          }.width(40).height(40).attributeModifier(pressLight).backgroundColor($r('app.color.surface'))
            .accessibilityText('返回').onClick(() => this.routeBack('media'))
          Text(this.mediaTitle).fontSize(16).fontWeight(FontWeight.Medium).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor(ink).layoutWeight(1)
        }.padding({ left: 16, right: 16, top: 8, bottom: 8 }).width('100%')
      } else {
        VideoControls({ title: this.mediaTitle, currentTime: 0, duration: 0, bufferedUntil: 0,
          ready: false, wide: this.screenWidth >= 640 && (this.screenWidth > this.screenHeight || this.screenWidth >= 840),
          safeTop: this.edgeTop, safeBottom: this.edgeBottom, safeLeft: this.edgeLeft, safeRight: this.edgeRight,
          onClose: () => this.routeBack('media') })
      }
    }.width('100%').height('100%')
  }

  private destinationColor(name: string): ResourceColor {
    if (name === 'media' && !this.preview) return Color.Black
    return name === 'cloud' ? $r('app.color.files_background') : paper
  }

  @Builder
  private destination(name: string) {
    NavDestination() {
      Column() {
        if (name === 'cloud') {
          CloudPanel({ link: this.selected, web: this.web, personal: this.personal, adding: this.adding,
            reloginId: this.reloginId, temporaryId: this.temporaryId, uploadId: this.uploadId,
            sharedTarget: this.sharedTarget, personalTarget: this.personalTarget, favoriteValid: this.favoriteValid,
            favoriteMatches: this.favoriteMatches,
            onClose: () => this.routeBack('cloud'),
            onTransfers: () => this.openTransfers(),
            whenVisible: () => this.whenCloudVisible(),
            shareStored: !!this.saved(this.selected), storedCode: this.saved(this.selected)?.code ?? '',
            onStarShare: (link: Link) => { this.star(link) },
            onShareOpened: (link: Link, count: number) => this.shareOpened(link, count),
            onCapacity: (id: string, used: number, total: number) => this.setCapacity(id, used, total),
            onPresence: (id: string, state: Presence) => this.noteLogin(id, state),
            onBackReady: (handler: () => boolean) => this.bindCloudBack(handler),
            onOriginalExpired: (handler: (platform: string, owner: string) => boolean) => this.bindCloudLogin(handler),
            onCopy: (value: string, local?: boolean) =>
              this.copy(value, local === true || this.parsedCommand?.matches(this.selected) === true),
            onDownload: (url: string, title: string) => { this.add(url, title) },
            onPrepareMedia: (title: string, preview: boolean, load: PrepareMedia) => this.prepareFile(title, preview, load),
            onMedia: (url: string, title: string, preview: boolean, headers: Record<string, string>, bytes: number,
              valid: () => boolean, refresh?: MediaRefresh, folder?: FolderPlaylist, release?: () => void,
              original?: SaveOriginal, document?: DocumentReceipt) => {
              if (this.page !== 'cloud' || this.routes.getAllPathName().includes('transfers')) { release?.(); return }
              this.play(url, title, preview, headers, bytes, valid, refresh, undefined, folder, release, original, document)
            } })
        } else if (name === 'transfers') {
          this.transferPage(true)
        } else if (name === 'background') {
          BackdropEditor({ initial: this.backdrop, initialDark: this.night(), screenWidth: this.screenWidth,
            screenHeight: this.screenHeight, close: () => this.routeBack('background'),
            apply: (value: Backdrop) => this.saveBackground(value) })
        } else if (name === 'search') {
          SearchPanel({ initialTerm: this.raw.trim().slice(0, 80), onClose: () => this.routeBack('search'), onLink: (value: string) => this.searchResult(value),
            onBackReady: (handler: (() => boolean) | undefined) => { this.searchBack = handler } })
        } else if (name === 'media' && this.preparingMedia) {
          this.openingFile()
        } else if (name === 'media' && (this.mediaUrl || this.mediaDocument)) {
          MediaPanel({ url: this.mediaUrl, title: this.mediaTitle, preview: this.preview, playlist: this.playlist,
            safeTop: this.edgeTop, safeBottom: this.edgeBottom, safeLeft: this.edgeLeft, safeRight: this.edgeRight,
            appearance: windowAppearance, onCopyText: (content: string) => { this.copy(content, true) },
            headers: this.mediaHeaders, bytes: this.mediaSize, cloud: this.mediaCloud, valid: this.mediaValid,
            refresh: this.renewMedia, download: this.downloading, folder: this.mediaFolder,
            onOriginal: this.downloadOriginal, document: this.mediaDocument,
            onBackReady: (handler: (() => boolean) | undefined) => { this.mediaBack = handler },
            onClose: () => this.routeBack('media') })
        }
      }.width('100%').height('100%')
        .padding(name === 'media' && (!this.preview || this.downloading) ? 0 :
          { top: this.edgeTop, bottom: this.edgeBottom, left: this.edgeLeft, right: this.edgeRight })
        .backgroundColor(this.destinationColor(name))
    }.hideTitleBar(true).backgroundColor(this.destinationColor(name))
      .onBackPressed(() => {
        if (name === 'cloud') { this.systemCloudBack(); return true }
        if (name === 'transfers') { this.systemTransferBack(); return true }
        if (name === 'search') return this.searchBack?.() ?? false
        if (name === 'media' && this.preparingMedia) { this.routeBack('media'); return true }
        if (name === 'media') return this.mediaBack?.() ?? false
        return false
      })
      .onShown(() => this.shown(name))
      .onWillDisappear(() => this.syncRoute())
  }

  @Styles
  cardStyle() {
    .backgroundColor(this.cards().tint || $r('app.color.surface'))
    .backgroundEffect(cardEffect(this.cards().frosted))
    .linearGradient(cardLight(this.cards().light))
  }

  build() {
    Navigation(this.routes) {
      Stack() {
        if (this.backgroundUri()) {
          BackdropLayer({ scene: this.night() ? this.backdrop.night : this.backdrop.day, dark: this.night(),
            wide: this.wide, uri: this.backgroundUri(), failed: (uri: string) => {
              if (this.dayImage === uri) this.dayImage = ''
              if (this.nightImage === uri) this.nightImage = ''
            } })
        }
        Stack() { this.navigation() }.width('100%').height('100%')
          .padding({ top: this.edgeTop, bottom: this.floating() ? 0 : this.edgeBottom,
            left: this.edgeLeft, right: this.edgeRight })
      }.width('100%').height('100%').backgroundColor(paper)
      .bindSheet($$this.sharedSheet, this.sharedFavorites(), {
        systemMaterial: sheetMaterial(),
        height: SheetSize.FIT_CONTENT, showClose: false, dragBar: false,
        onWillDismiss: (event: DismissSheetAction) => { if (!this.sharedBack?.()) event.dismiss() },
        onDisappear: () => { this.openShared() }
      })
    }.mode(NavigationMode.Stack).hideTitleBar(true).hideToolBar(true).navDestination(this.destination)
      .backgroundColor(paper).width('100%').height('100%')
      .onAreaChange((_old: Area, area: Area) => {
        this.screenWidth = Number(area.width)
        this.screenHeight = Number(area.height)
        this.wide = this.screenWidth >= 720
      })
  }
}
