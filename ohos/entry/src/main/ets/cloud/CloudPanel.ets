import { sheetMaterial } from '../core/SystemMaterial'
import { fixedLight, pressLight, receiveLight, supportsPressLight } from '../core/TouchLight'
import { Presence } from './AccountGroups'
import { touchFeedback } from '../core/Feedback'
import { providers, Provider } from '../core/Providers'
import { activeSession, loginUrl, needsPage } from './drives/Session'
import { Library } from '../core/Library'
import { Login } from './drives/Protocol'
import { safeFastMessage } from './drives/Aliyun'
import { AccountStore } from './AccountStore'
import { AccountPicker } from './AccountPicker'
import { DriveLogin } from './DriveLogin'
import { ShareRestore, restoreFiles } from './Restore'
import { personalDownload, shareDownload, shareRestore, nativeManagement, temporaryDownload } from './Capabilities'
import { ShareDownload, ShareTicket } from './ShareDownload'
import { ActionTile, FileAction, NameDialog, browseOnlyEntry, fileCommandIcon, fileMaterial, fileSummary, selectionSize } from './FileControls'
import { canSelectFolder } from '../transfers/FolderWriter'
import { EmptyList, IconAction, Sections } from '../core/Controls'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { canCreateShare, generatedShareCode, remoteShareTitle, serverShareCode, shareChoice, shareCodeValid, shareLimit, shareName, sharePeriods, shareText } from './ShareCapabilities'
import { BATCH_SHARE_LIMIT, BatchShare, BatchShareEntry, BatchShareReport, batchShareText } from './BatchShare'
import { DirectoryList } from './DirectoryList'
import { DirectoryTrail } from './DirectoryTrail'
import { DirectoryFinder } from './DirectoryFinder'
import { DirectoryGroup, DirectoryHistory, refreshSearchGroup, restorableHit } from './DirectorySearchModel'
import { Destination } from './Destination'
import { ManualDestination } from './ManualDestination'
import { CopyDestination } from './copy/CopyDestination'
import { copySelection, familyCopyPath } from './copy/CopyPolicy'
import { shareCopySelection } from './copy/ShareCopy'
import { FavoriteChange, FavoriteFolder, FavoriteSort, FileFavorite, FileFavorites } from './FileFavorites'
import { SavedFiles } from './SavedFiles'
import { SpaceChooser } from './SpaceChooser'
import { FileGlyph } from './FileIcons'
import { WebCode } from './WebCode'
import { LengthMetrics } from '@kit.ArkUI'
import { Batch, FolderJob } from '../transfers/Folder'
import { Queue } from '../transfers/Queue'
import { OriginalHint } from './OriginalRecovery'
import { util } from '@kit.ArkTS'
import { Personal } from './Personal'
import { WebEdit } from './WebDisk'
import { UploadQueue } from './uploads/UploadQueue'
import { uploadTrail } from './uploads/UploadLocation'
import { webview } from '@kit.ArkWeb'
import { picker } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { displaySize, Options } from '../transfers/TransferModel'
import { driveIcon } from '../core/DriveIcons'
import { Link, hostOf, leaf, kind, libraryLink, correctShareCode, aliyunShareRoute } from '../core/Links'
import { DriveFile, fileKey, filterFiles, FileOrder, fileType, fileDate, changeDirection } from './Files'
import { namePinyin } from './NameTransliterator'
import { ShareSession } from './ShareSession'

import { DocumentReceipt, FolderPlaylist, INLINE_DOCUMENT_LIMIT, MediaOpening, PrepareMedia, MediaRefresh, SaveOriginal, textDocumentName } from '../media/MediaFormat'
import { folderPlaylist } from './FolderPlaylist'
import { sharePlayback } from './SharePlayback'
import { withCloudProgress } from './CloudProgress'
import { PreviewOrigin, previewDownload } from './PreviewDownload'
import { MAX_COPY_SELECTION } from './uploads/UploadFile'
import { TemporaryCopies, TemporaryLease } from './TemporaryCopies'
import { driveLength, MeasuredFile } from '../transfers/DriveLength'
import { downloadRefresh, mediaRefresh, originalFile } from './Original'
import { canCopyDownload, copyableOriginal } from './DownloadLink'
import { ucLabel, ucVideo } from './UcContent'
import { UcPlayable } from './UcPlayable'

interface OpenedDocument {
  stamp: number
  receipt: DocumentReceipt
}

interface FolderFrame { stamp: number, depth: number }

// The live finder retains the results and scroll position. A visit owns
// its own navigation trail, so going back needs no new network requests.
interface SearchOrigin {
  stack: DriveFile[]
  rows: DriveFile[]
  offset: number
  pageState: string
  owner?: Personal
  visitor?: Personal
  session?: ShareSession
  current: () => boolean
  history: DirectoryTrail
}

// A page can finish while a child is visible. Its cumulative snapshot belongs
// to the originating session until the back stack releases that session.
interface SharePage {
  rows: DriveFile[]
  state: string
  current: () => boolean
}

interface ShareRetry {
  owner?: string
  bookmark?: string
  chooseFolder?: boolean
  root?: boolean
}

const DESKTOP_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36'

@Component
export struct CloudPanel {
  @Prop link: Link
  @Prop personal: boolean = false
  @Prop adding: boolean = false
  reloginId: string = ''
  temporaryId: string = ''
  uploadId: string = ''
  sharedTarget: string = ''
  personalTarget: string = ''
  favoriteValid?: () => boolean
  favoriteMatches?: (row: FileFavorite) => boolean
  private favoriteLogin?: () => boolean
  private revisitingFavorite: boolean = false
  @Prop shareStored: boolean = false
  @Prop storedCode: string = ''
  onStarShare: (link: Link) => void = () => {}
  onShareOpened?: (link: Link, count: number) => void
  @State private attemptCode: string = ''
  onCapacity: (id: string, used: number, total: number) => void = () => {}
  @State private isolated: boolean = false
  private preparing: boolean = false
  private accountRound: number = 0
  private afterAccounts: string = ''
  private resumeOwner: string = ''
  private resumeStack: DriveFile[] = []
  private resumeWorkspace: string = ''
  @Prop web: boolean = false
  onClose: () => void = () => {}
  onPresence: (id: string, state: Presence) => void = () => {}
  onDownload: (url: string, name: string) => void = () => {}
  onPrepareMedia?: (title: string, preview: boolean, load: PrepareMedia) => void
  onMedia: (url: string, name: string, preview: boolean, headers: Record<string, string>, bytes: number,
    valid: () => boolean, refresh?: MediaRefresh, folder?: FolderPlaylist, release?: () => void,
    original?: SaveOriginal, document?: DocumentReceipt) => void = () => {}
  onCopy: (value: string, local?: boolean) => Promise<boolean> = () => Promise.resolve(false)
  @State private picking: boolean = false
  @State private chosen: string[] = []
  private pendingDownload: DriveFile[] = []
  private pendingGroups: DirectoryGroup[] = []
  private pendingPreview?: DriveFile
  private openedDocuments: WeakMap<DriveFile, OpenedDocument> = new WeakMap<DriveFile, OpenedDocument>()
  private pendingRetry?: ShareRetry
  private shelf?: FileFavorites
  @State private savedFiles: FileFavorite[] = []
  @State private favoriteFolders: FavoriteFolder[] = []
  @State private favoriteSort: FavoriteSort = 'manual'
  private favoriteRead: number = -1
  @State private favoritesReady: boolean = false
  private reader?: ShareSession
  private previewDrive?: Personal
  private writeReader?: Personal
  private stopUploads?: () => void
  private uploadRefresh: number = -1
  @State private loginPage: boolean = false
  @State private loginRetry: boolean = false
  private leavingLogin: boolean = false
  private listingCurrent?: () => boolean
  @State private accountPage: boolean = false
  private editingWeb?: WebEdit
  @State private editCount: number = 0
  @State private editDone: number = 0
  @State private editStopping: boolean = false
  @State @Watch('continueExpiry') private scanning: boolean = false
  private job?: FolderJob
  private scanSession?: ShareSession
  private scanDrive?: Personal
  private scanShare?: ShareDownload
  private dismissUc?: () => void
  private previewShare?: ShareDownload
  private disposed: boolean = false
  @State @Watch('filter') private items: DriveFile[] = []
  @State private visible: DriveFile[] = []
  @State private searching: boolean = false
  @State private hitDepth: number = -1
  private searchOrigin?: SearchOrigin
  private cancelHit?: () => void
  @State private stack: DriveFile[] = []
  @State private error: string = ''
  private terms: DirectoryHistory = new DirectoryHistory()
  @State private highlight: string = ''
  private highlightTimer: number = -1
  @State private domain: string = ''
  @State private busy: boolean = false
  private trail: Scroller = new Scroller()
  @State private refreshingStamp: number = -1
  @State private grid: boolean = false
  @State private folderDirection: number = 0
  private history: DirectoryTrail = new DirectoryTrail()
  private pages: WeakMap<ShareSession, SharePage> = new WeakMap()
  @State private pageState: string = ''
  @State private folderStamp: number = 0
  private driveRead: number = 0
  private scrollOffset: number = 0
  @State private days: number = 7
  @State private changeShareCode: boolean = false
  @State private shareTitle: string = ''
  @State private shareAlternative: boolean = false
  @State private issuedShare: string = ''
  @State private separateShares: boolean = false
  @State private shareReport?: BatchShareReport = undefined
  @State private copyingShares: boolean = false
  private shareJob?: BatchShare
  private shareCurrent?: () => boolean
  private orders: FileOrder[] = ['名称', '类型', '时间', '大小']
  @State @Watch('filter') private order: FileOrder = '名称'
  @State @Watch('filter') private reverse: boolean = false
  @State private webRevision: number = 0
  @State private percent: number = 0
  @State private drive: boolean = false
  @State private info: string = ''
  @State @Watch('continueExpiry') private pending: boolean = false
  private deferredExpiry?: Personal
  // The native sheet must keep the same content and height until it is
  // actually dismissed. Replacing a large tree with an empty fit-content
  // builder during its exit can leave an invisible sheet intercepting touches.
  @State private sheetVisible: boolean = false
  @State private largeSheet: boolean = false
  @State private mode: string = ''
  @State private text: string = ''
  @State private target?: DriveFile = undefined
  private destinationOwner?: Personal
  private manualDestination?: ManualDestination
  private restoreGroups: DirectoryGroup[] = []
  private destinationValid?: () => boolean
  private restoring?: ShareSession
  private restoreAfterLogin: DriveFile[] = []
  private searchBack?: () => boolean
  private copyPaths: DriveFile[][] = []
  private copyCurrent: () => boolean = () => false
  private destinationBack?: () => boolean
  private targets: DriveFile[] = []
  private naming?: CustomDialogController
  private login?: DriveLogin
  private account?: Personal
  private session?: ShareSession
  private controller: webview.WebviewController = new webview.WebviewController()
  onTransfers?: () => void
  whenVisible?: () => Promise<boolean>
  onBackReady: (handler: () => boolean) => () => void = () => () => {}
  private releaseBack?: () => void
  onOriginalExpired?: (handler: (platform: string, owner: string) => boolean) => () => void
  private releaseExpiry?: () => void

  private saveDisplay(): void {
    try {
      const host = this.getUIContext().getHostContext() as common.UIAbilityContext
      new Library(host).saveBrowserDisplay(this.link.platform, { grid: this.grid, order: this.order, reverse: this.reverse })
    } catch (_) {}
  }

  aboutToAppear(): void {
    try {
      const host = this.getUIContext().getHostContext() as common.UIAbilityContext
      const display = new Library(host).browserDisplay(this.link.platform)
      this.grid = display.grid
      this.order = display.order
      this.reverse = display.reverse
    } catch (_) {}
    this.domain = hostOf(this.link.url)
    this.terms.bind(AccountStore.watching(this.link.platform))
    this.releaseBack = this.onBackReady(() => this.disposed || this.previous(false))
    this.releaseExpiry = this.onOriginalExpired?.((platform: string, owner: string) => this.expireOriginal(platform, owner))
    this.accountPage = this.personal
    if (UploadQueue.supports(this.link.platform)) {
      this.stopUploads = UploadQueue.onSaved((platform: string, parent: string, ownerId: string) => {
        if (this.disposed || !this.drive || this.link.platform !== platform ||
          (ownerId && AccountStore.ownerId(platform) !== ownerId)) return
        this.history.clear()
        if (this.parent() === parent) this.scheduleRefresh(parent)
      })
    }
    if (this.web && this.nativeDrive()) this.isolated = !AccountStore.legacy(this.link.platform)
    if (this.personal && this.nativeDrive()) this.enterDrive(this.adding)
    else if (!this.web) this.load([])
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.releaseBack?.()
    this.releaseBack = undefined
    this.releaseExpiry?.()
    this.releaseExpiry = undefined
    this.terms.clear()
    this.stopSearch()
    if (this.highlightTimer >= 0) clearTimeout(this.highlightTimer)
    this.driveRead++
    this.history.clear()
    this.naming?.close()
    this.closeSheet()
    this.stopLogin()
    if (this.isolated && !this.leavingLogin) AccountStore.finishLogin()
    this.stopBatch()
    this.writeReader?.close()
    this.reader?.cancel()
    this.previewShare?.close()
    this.previewDrive?.close()
    this.stopUploads?.()
    if (this.uploadRefresh >= 0) clearTimeout(this.uploadRefresh)
    this.account?.close()
    this.session?.cancel()
  }

  private previous(close: boolean = true): boolean {
    if (this.reader) {
      this.reader.cancel()
      this.reader = undefined
      this.previewShare?.close()
      this.previewShare = undefined
      this.previewDrive?.close()
      this.previewDrive = undefined
      this.pending = false
      return true
    }
    if (this.scanning) { this.stopBatch(); return true }
    if (this.pending) return true
    if (this.mode) {
      if (!this.destinationBack?.()) this.closeSheet()
      return true
    }
    if (this.web) {
      try {
        if (this.controller.accessBackward()) {
          this.controller.backward()
          return true
        }
      } catch {}
      return this.closeWeb(close)
    }
    if (this.picking) { this.clearSelection(); return true }
    if (this.searching) {
      if (this.cancelHit) this.cancelHit()
      else if (!this.searchBack?.()) this.stopSearch(true)
      return true
    }
    if (this.hitDepth >= 0 && this.stack.length <= this.hitDepth) {
      this.returnToSearch()
      return true
    }
    if (this.stack.length > 0) {
      this.load(this.stack.slice(0, -1))
      return true
    }
    if (!close) return false
    this.onClose()
    return true
  }

  private closeWeb(close: boolean = true): boolean {
    if (this.loginPage) { this.endLogin(); return true }
    // The exit animation can outlive a pending account write or page-end.
    // Cancel now, before returning control to the navigation stack.
    if (this.accountPage && !this.leavingLogin) {
      this.leavingLogin = true
      this.stopLogin()
      if (this.isolated) AccountStore.finishLogin()
    }
    if (close) this.onClose()
    return close
  }

  private canSaveShare(): boolean {
    return !this.drive && !this.personal && !this.accountPage && !!libraryLink(this.link)
  }

  private fastShare(): boolean {
    return !this.drive && !this.accountPage && this.link.platform === 'aliyun' && aliyunShareRoute(this.link.url)?.fast === true
  }

  private storedShare(): boolean {
    return this.shareStored && (!this.link.code || this.storedCode === this.link.code)
  }

  private retryWithCode(): void {
    if (this.busy || this.pending || this.disposed || this.web || !this.canSaveShare()) return
    const updated = correctShareCode(this.link, this.attemptCode)
    if (!updated) { this.toast('请核对分享提取码'); return }
    this.attemptCode = ''
    this.history.clear()
    this.link = updated
    this.load([])
  }

  private setDirection(direction: number): void {
    if (this.folderDirection === direction) return
    // Commit the outgoing effect before ForEach retires the old stamp.
    // The transition itself has its own duration on both sides.
    this.getUIContext().animateTo({ duration: 0 }, () => { this.folderDirection = direction })
  }

  private async refreshFolder(stamp: number): Promise<void> {
    if (stamp !== this.folderStamp || this.refreshingStamp === stamp || this.busy || this.disposed || this.web ||
      this.pending || this.scanning || this.picking || this.searching || this.mode) return
    // A departing Refresh can outlive a back gesture and the next folder's pull.
    this.refreshingStamp = stamp
    try { await this.load(this.stack) }
    finally { if (!this.disposed && this.refreshingStamp === stamp) this.refreshingStamp = -1 }
  }

  private async nextPage(stamp: number, automatic: boolean): Promise<void> {
    const session = this.session
    if (!session || stamp !== this.folderStamp || this.web || this.drive || this.disposed || this.busy ||
      this.pending || this.scanning || this.searching || this.mode || this.sheetVisible) return
    const page = this.pages.get(session)
    if (!page || !page.state || page.state === 'loading' || (automatic && page.state !== 'more')) return
    if (page.state === 'refresh' || !page.current() || !session.hasMoreLanzou()) {
      this.pageState = page.state = 'refresh'
      if (!automatic && !this.picking) await this.load(this.stack)
      else if (!automatic) this.toast('请退出多选后刷新目录')
      return
    }
    this.pageState = page.state = 'loading'
    try {
      const rows = await session.nextLanzouPage()
      if (page.current()) {
        page.rows = rows
        page.state = session.hasMoreLanzou() ? 'more' : ''
      } else page.state = 'refresh'
    } catch {
      page.state = page.current() && session.hasMoreLanzou() ? 'retry' : 'refresh'
    }
    if (this.disposed || this.web || this.session !== session || this.pages.get(session) !== page) return
    this.pageState = page.state
    if (page.current() && this.items.length !== page.rows.length) this.items = page.rows
  }

  private async load(path: DriveFile[], afterLogin: boolean = false, bookmark: string = ''): Promise<void> {
    // A completed space choice starts its read during the native exit transition.
    if (this.pending || this.sheetVisible || this.scanning || this.disposed ||
      (this.busy && path.length >= this.stack.length)) return
    const direction = changeDirection(this.stack.length, path.length)
    this.highlight = ''
    this.setDirection(direction)
    const child = direction > 0 && !this.drive ? this.session?.fork() : undefined
    if (direction > 0) {
      const valid = AccountStore.watching(this.link.platform)
      this.history.remember(this.stack, this.items, this.searching ? 0 : this.scrollOffset, this.session, valid)
      this.session = undefined
    }
    if (direction !== 0) {
      this.folderStamp++
      this.scrollOffset = 0
    }
    const parent = direction < 0 ? this.history.take(path) : undefined
    this.pageState = ''
    this.driveRead++
    this.busy = false
    if (!(this.hitDepth >= 0 && path.length >= this.hitDepth)) this.stopSearch()
    this.chosen = []
    this.picking = false
    this.pendingDownload = []
    if (parent) {
      this.session?.cancel()
      this.session = parent.session
      this.stack = path
      this.scrollOffset = parent.offset
      this.error = ''
      const page = parent.session ? this.pages.get(parent.session) : undefined
      this.pageState = page?.state ?? ''
      if (page) this.listingCurrent = page.current
      this.items = page?.rows ?? parent.rows
      return
    }
    if (this.drive) {
      await this.loadDrive(path)
      return
    }
    this.session?.cancel()
    this.stack = path
    this.error = ''
    this.busy = true
    this.items = []
    const current = child ?? new ShareSession(this.link)
    const valid = AccountStore.watching(this.link.platform)
    this.listingCurrent = valid
    this.session = current
    try {
      const parentId = path.length > 0 ? path[path.length - 1].id : ''
      // Login recovery validates the entire pending selection, including later pages.
      const paged = this.link.platform === 'lanzou' && !afterLogin
      const files = paged ? await current.firstLanzouPage(parentId, valid) :
        afterLogin ? await current.listAfterLogin(parentId, path) : await current.list(parentId, path)
      if (this.session === current && !this.web) {
        if (valid() || (!paged && !current.usesAccount())) {
          if (paged && current.hasMoreLanzou()) {
            this.pages.set(current, { rows: files, state: 'more', current: valid })
            this.pageState = 'more'
          }
          this.items = files
        } else this.error = '登录状态已变更，请刷新目录'
        if (!this.disposed && valid()) {
          if (!path.length) this.onShareOpened?.(this.link, files.length)
          this.bindFavorites(afterLogin, bookmark)
        }
      }
    } catch (err) {
      if (this.session === current && !this.web) {
        const reason = (err as Error).message ?? ''
        if (current.loginRequired && !afterLogin && this.nativeDrive() && valid()) {
          this.requestLogin([], undefined, DriveLogin.expired(err as Error))
        }
        this.error = /^[\u4e00-\u9fff]/.test(reason) && !reason.includes('://') ? reason : '无法获取目录，请检查网络或打开原网页。'
      }
    } finally {
      if (this.session === current) this.busy = false
    }
  }

  private async loginContext(legacy: boolean, target: string = this.reloginId): Promise<boolean> {
    if (this.disposed || this.preparing) return false
    this.preparing = true
    try {
      this.isolated = !legacy
      if (this.isolated) await AccountStore.prepareLogin(this.link.platform, target)
      if (this.disposed) return false
      this.controller = new webview.WebviewController()
      this.webRevision++
      this.percent = 0
      return true
    } catch {
      this.isolated = false
      this.toast('无法打开独立登录页面，请重试')
      return false
    } finally { this.preparing = false }
  }

  private async showWeb(signingIn: boolean = false, legacy: boolean = false): Promise<void> {
    if (this.pending || this.scanning || this.disposed) return
    if (signingIn && !await this.loginContext(legacy)) {
      if (!this.disposed) {
        this.busy = false
        this.drive = false
        this.accountPage = true
        this.stack = []
        this.stopSearch()
        this.error = '未能打开登录页面，请重试'
      }
      return
    }
    if (this.disposed) return
    if (!signingIn) {
      this.isolated = !AccountStore.legacy(this.link.platform)
      this.controller = new webview.WebviewController()
    }
    this.driveRead++
    this.history.clear()
    this.accountPage = signingIn
    this.picking = false
    this.chosen = []
    this.pendingDownload = []
    this.session?.cancel()
    this.session = undefined
    this.clearFavorites()
    this.account?.close()
    this.account = undefined
    this.items = []
    this.stack = []
    this.info = ''
    this.busy = false
    this.drive = false
    this.closeSheet()
    this.stopSearch()
    this.web = true
  }

  private parent(): string {
    return this.stack.length > 0 ? this.stack[this.stack.length - 1].id : '0'
  }

  private nativeDrive(): boolean { return nativeManagement(this.link.platform) }

  private readOnly(path: DriveFile[] = this.stack): boolean {
    return this.drive && (path.some((f: DriveFile) => f.readOnly === true ||
      this.link.platform === 'baidu' && !f.grant) ||
      (this.link.platform === 'ctfile' && !this.account?.uploadSpace()))
  }

  private canShare(path: DriveFile[] = this.stack): boolean {
    if (!this.drive) return shareRestore(this.link.platform)
    return !this.readOnly(path) && canCreateShare(this.link.platform)
  }

  private initialCode(): string {
    if (!sharePeriods(this.link.platform).length || shareChoice(this.link.platform, false) !== 'private') return ''
    try {
      return generatedShareCode(cryptoFramework.createRandom().generateRandomSync(4).data)
    } catch { return '' }
  }

  private spaceId(): string {
    if (this.link.platform === 'ctfile' && this.account?.readWorkspace()) return '@ctfile:' + this.account.readWorkspace()
    if (this.stack.length && this.stack[0].spaceId) return this.stack[0].spaceId
    return this.items.some((item: DriveFile) => item.space) ? '' : this.items[0]?.spaceId ?? '0'
  }

  // A CTFile space has its own root. Do not put its virtual chooser ID
  // in the breadcrumb or hand it to the server as a directory.
  private async switchWorkspace(id: string): Promise<boolean> {
    const current = this.account
    if (!this.drive || this.disposed || this.busy || this.scanning || this.web || this.pending || !current ||
      this.link.platform !== 'ctfile' || !/^[1-9]\d{0,31}$/.test(id) || !this.listingCurrent?.()) return false
    const read = ++this.driveRead
    const active = (): boolean => !this.disposed && !this.web && read === this.driveRead &&
      this.account === current && this.listingCurrent?.() === true
    let next: Personal | undefined
    this.busy = true
    try {
      next = current.forkReader()
      await next.connect(false, id)
      if (!active() || next.readWorkspace() !== id) return false
      const rows = await next.list('0')
      if (!active()) return false
      if (rows.some((row: DriveFile) => row.spaceId !== id)) throw new Error('存储空间已变更，请刷新目录')
      this.history.clear()
      this.terms.clear()
      this.clearSelection()
      this.stopSearch()
      this.setDirection(changeDirection(this.stack.length, 0))
      this.folderStamp++
      this.scrollOffset = 0
      this.highlight = ''
      this.pendingDownload = []
      this.error = ''
      this.stack = []
      this.items = rows
      this.info = this.accountInfo(next)
      this.account = next
      next = undefined
      current.close()
      this.bindFavorites()
      return true
    } catch (err) {
      if (active()) this.failure(err as Error)
      return false
    } finally {
      next?.close()
      if (read === this.driveRead && !this.disposed) this.busy = false
    }
  }

  private chooseSpace(space: DriveFile): void {
    if (!this.drive || !this.account || this.disposed || !this.sheetVisible || this.mode !== '空间' || !space.space || !space.id) return
    if (this.link.platform === 'ctfile') {
      if (!space.spaceId || space.id !== '@ctfile:' + space.spaceId) return
      this.closeSheet()
      this.switchWorkspace(space.spaceId)
      touchFeedback()
      return
    }
    this.closeSheet()
    this.stopSearch()
    this.history.clear()
    this.terms.clear()
    this.scrollOffset = 0
    this.folderStamp++
    this.load(space.id === '0' ? [] : [space])
    touchFeedback()
  }

  private sheetError(err: Error): void {
    if (!DriveLogin.expired(err)) return
    if (this.manualDestination?.binding) {
      this.toast('目标账号已过期，请切换账号或在账号管理中重新登录')
      return
    }
    const valid = this.destinationValid?.() ?? this.listingCurrent?.() ?? false
    this.closeSheet()
    if (this.account) this.failure(err)
    else if (valid) this.requestLogin([], undefined, true)
  }

  private filter(): void {
    if (this.pageState && (!this.session || !this.pages.has(this.session))) this.pageState = ''
    this.visible = filterFiles(this.items, '', this.order, this.reverse, namePinyin)
  }

  private finishVisit(restore: boolean): boolean {
    const origin = this.searchOrigin
    this.searchOrigin = undefined
    this.hitDepth = -1
    if (!origin) return false
    // The original Lanzou page may have finished or failed while visiting
    // the result. Its reader owns the latest rows and retry state.
    const page = origin.session ? this.pages.get(origin.session) : undefined
    if (!restore || this.disposed || this.web || this.account !== (origin.visitor ?? origin.owner) || !origin.current() ||
      !this.listingCurrent?.() || (page && !page.current())) {
      origin.history.clear()
      origin.session?.cancel()
      if (origin.visitor) {
        if (origin.owner !== this.account) origin.owner?.close()
        if (origin.visitor !== this.account) origin.visitor.close()
      }
      return false
    }
    this.driveRead++
    this.busy = false
    this.refreshingStamp = -1
    this.folderStamp++
    this.setDirection(0)
    this.history.clear()
    this.history = origin.history
    if (origin.visitor) {
      this.account = origin.owner
      origin.visitor.close()
    }
    this.session?.cancel()
    this.session = origin.session
    this.listingCurrent = page?.current ?? origin.current
    this.pageState = page?.state ?? origin.pageState
    this.error = ''
    this.highlight = ''
    this.stack = origin.stack
    this.scrollOffset = origin.offset
    this.items = page?.rows ?? origin.rows
    return true
  }

  private returnToSearch(): void {
    this.searching = this.finishVisit(true)
    if (!this.searching) this.searchBack = undefined
  }

  private stopSearch(restore: boolean = false): void {
    this.cancelHit?.()
    this.finishVisit(restore)
    this.searchBack = undefined
    this.searching = false
  }

  private startSearch(): void {
    if (this.hitDepth >= 0) { this.returnToSearch(); return }
    const platform = this.link.platform
    const current = AccountStore.watching(platform)
    const listing = this.listingCurrent
    const space = this.drive ? this.spaceId() : ''
    const personal = this.drive && !!this.account && !this.session && !!listing && !this.web &&
      (platform !== 'ctfile' || space.startsWith('@ctfile:')) && (platform !== 'aliyun' || space !== '0')
    this.terms = this.terms.forScope(platform, this.drive, space,
      (): boolean => !this.disposed && current() && (!listing || listing()),
      personal ? (root: string) => AccountStore.directoryHistory(platform, root) : undefined)
    this.setDirection(0)
    this.getUIContext().animateTo({ duration: 190, curve: Curve.EaseOut }, () => { this.searching = true })
  }

  private clearFavorites(): void {
    this.shelf = undefined
    this.savedFiles = []
    this.favoriteFolders = []
    this.favoriteSort = 'manual'
    this.favoriteRead = -1
    this.favoritesReady = false
  }

  private showFavoriteRows(shelf: FileFavorites, rows: FileFavorite[]): boolean {
    if (this.disposed || this.shelf !== shelf || !shelf.valid()) return false
    this.savedFiles = rows
    this.favoriteFolders = shelf.folders()
    this.favoriteSort = shelf.sort()
    return true
  }

  private async bindFavorites(afterLogin: boolean = false, bookmark: string = ''): Promise<void> {
    if (this.disposed || this.drive && !this.account) return
    const session = this.session
    const personal = this.drive ? this.personalTarget : ''
    if (personal && !this.favoriteValid?.()) {
      this.personalTarget = ''
      this.toast('账号或收藏已变化，请重新选择')
    }
    if (this.shelf?.valid() && (this.drive || session && this.shelf.forShare(this.link, session.shareId))) return
    this.clearFavorites()
    if (!this.drive && (!session || !this.canSaveShare() || this.fastShare() ||
      session.usesAccount() && !AccountStore.ownerId(this.link.platform))) return
    const read = this.driveRead
    const shelf = this.drive ? FileFavorites.bind(this.link.platform) :
      FileFavorites.bindShare(this.link, session!.shareId)
    if (!shelf) return
    const revisit = this.drive && this.revisitingFavorite ? this.favoriteValid : undefined
    this.shelf = shelf
    try {
      const rows = await shelf.list()
      if (!this.showFavoriteRows(shelf, rows)) return
      this.favoritesReady = true
      // A delayed lookup must not redirect a user who already entered a
      // different directory, account or share during the database read.
      const target = this.drive ? this.personalTarget : bookmark || this.sharedTarget
      if (this.drive) this.personalTarget = ''
      else this.sharedTarget = ''
      if (target && session === this.session && read === this.driveRead && !this.web &&
        !this.searching && !this.picking && !this.scanning) {
        await this.locateFavorite(target, true, afterLogin || !!revisit)
      }
    } catch {
      if (!this.disposed && this.shelf === shelf) this.clearFavorites()
    } finally {
      if (revisit && this.favoriteValid === revisit) {
        this.revisitingFavorite = false
        this.personalTarget = ''
        this.favoriteValid = undefined
        this.favoriteMatches = undefined
      }
    }
  }

  // A local bookmark never grants a cloud write. Family directories
  // must still be rooted in the currently authorized read-only space.
  private favoriteLocation(path: DriveFile[], file?: DriveFile): boolean {
    if (file?.space) return false
    if (this.link.platform === 'baidu' && (path.some((dir: DriveFile) => !dir.grant) ||
      file && (this.drive || file.folder) && !file.grant)) return false
    if (!this.drive) return !!this.session
    if (!this.readOnly() && !file?.readOnly && !path.some((f: DriveFile) => !!f.readOnly)) return true
    const root = path[0]
    if (!root?.space || !root.readOnly || root.id !== root.spaceId ||
      !['tianyi', 'wopan', 'c139'].includes(this.link.platform) || !root.id.startsWith('@' + this.link.platform + ':')) return false
    return path.every((dir: DriveFile) => dir.folder && !!dir.readOnly && dir.spaceId === root.id) &&
      (!file || !!file.readOnly && file.spaceId === root.id)
  }

  private savedKeys(): string[] {
    if (!this.favoritesReady || !this.shelf?.valid() || !this.favoriteLocation(this.stack)) return []
    if (!this.drive) return this.shelf.sharedKeys(this.savedFiles, this.stack, this.items)
    const workspace = this.link.platform === 'ctfile' ? this.account?.readWorkspace() ?? '' : undefined
    return this.shelf.personalKeys(this.savedFiles, this.stack, workspace)
  }

  private showFavorites(item?: DriveFile): void {
    if (!this.favoritesReady || !this.shelf?.valid() || (!this.drive && !this.session) || this.busy || this.disposed ||
      this.pending || this.scanning || this.sheetVisible) return
    if (item && (!this.listingCurrent?.() || !this.favoriteLocation(this.stack, item) || !this.liveFile(item))) {
      this.toast('文件已变化，请刷新后重新选择')
      return
    }
    this.target = item
    this.favoriteRead = this.driveRead
    this.presentSheet('收藏')
  }

  private async updateFavorite(change: FavoriteChange, owner?: FileFavorites): Promise<boolean> {
    const shelf = this.shelf
    if ((!this.drive && !this.session) || !shelf?.valid() || !this.favoritesReady || this.disposed || this.pending || this.busy || this.scanning ||
      (owner && (owner !== shelf || this.mode !== '收藏' || !this.sheetVisible))) return false
    const adding = change.kind === 'add'
    const item = adding && this.target ? this.liveFile(this.target) : undefined
    if (adding && (!owner || !item || this.driveRead !== this.favoriteRead || !this.listingCurrent?.() ||
      !this.favoriteLocation(this.stack, item))) {
      this.closeSheet()
      this.toast('文件已变化，请刷新后重新选择')
      return false
    }
    this.pending = true
    try {
      const rows = item ? await shelf.save(this.stack, item, change.name, change.folderId) : await shelf.organize(change)
      if (!this.showFavoriteRows(shelf, rows)) return false
      touchFeedback()
      if (item) this.toast('已加入文件收藏')
      else if (change.kind === 'remove') this.toast('已取消收藏')
      return true
    } catch (err) {
      if (!this.disposed && this.shelf === shelf) this.failure(err as Error)
      return false
    } finally { if (!this.disposed) this.pending = false }
  }

  private async favoriteOpened(shelf: FileFavorites, id: string): Promise<void> {
    // A recent-use update must never delay or undo a successful navigation.
    try { this.showFavoriteRows(shelf, await shelf.opened(id)) } catch {}
  }

  private async locateFavorite(id: string, fromHome: boolean = false, afterLogin: boolean = false): Promise<void> {
    const shelf = this.shelf
    const allowed = (): boolean => !fromHome || !this.drive || this.favoriteValid?.() === true
    if (!shelf?.valid() || this.disposed || this.web || this.busy || this.pending ||
      (fromHome ? this.sheetVisible || this.picking || this.scanning || this.searching :
        !this.sheetVisible || this.mode !== '收藏')) return
    if (!allowed()) { this.toast('账号或收藏已变化，请重新选择'); return }
    const saved = this.savedFiles.find((row: FileFavorite) => row.id === id)
    if (!saved || fromHome && this.drive && this.favoriteMatches && !this.favoriteMatches(saved)) {
      this.toast('收藏已变化，请重新选择')
      return
    }
    const revisit = fromHome && this.drive && afterLogin
    if (revisit && (!this.favoriteMatches || this.link.platform === 'baidu' && !saved.identities)) {
      this.toast('请重新选择收藏')
      return
    }
    if (!fromHome) this.closeSheet()
    if (this.drive && this.link.platform === 'ctfile') {
      const id = saved.file.spaceId
      if (!id || saved.path.some((folder: DriveFile) => folder.spaceId !== id)) {
        this.toast('原存储空间无法确认，请在对应空间重新收藏')
        return
      }
      if (id !== this.account?.readWorkspace() && !await this.switchWorkspace(id)) return
      if (this.shelf !== shelf || !shelf.valid() || this.account?.readWorkspace() !== id || !allowed()) return
    }
    const account = this.account
    const previous = this.session
    if (this.drive ? !account : !previous || account || !shelf.forShare(this.link, previous.shareId)) return
    const read = ++this.driveRead
    const active = (): boolean => !this.disposed && !this.web && read === this.driveRead &&
      this.shelf === shelf && this.account === account && this.session === previous && shelf.valid() && allowed()
    let fresh: ShareSession | undefined
    this.busy = true
    try {
      if (!account) fresh = new ShareSession(this.link)
      const landing = await shelf.open(saved, async (parent: string, path: DriveFile[]): Promise<DriveFile[]> => {
        if (account) return account.list(parent)
        const session = fresh!
        const rows = !parent && previous?.usesAccount() ? await session.listAfterLogin('', path) :
          await session.list(parent, path)
        if (!shelf.forShare(this.link, session.shareId)) throw new Error('原分享已变化，请重新收藏')
        return rows
      }, active)
      if (!active()) return
      if (revisit && !await shelf.unchanged(saved)) {
        if (active()) this.toast('收藏已变化，请重新选择')
        return
      }
      if (!active()) return
      if (fresh) {
        previous?.cancel()
        this.session = fresh
        fresh = undefined
      }
      this.history.clear()
      this.setDirection(changeDirection(this.stack.length, landing.path.length))
      this.folderStamp++
      this.scrollOffset = 0
      this.highlight = ''
      this.pendingDownload = []
      this.clearSelection()
      this.error = ''
      this.stack = landing.path
      this.items = landing.files
      if (landing.focus) this.reveal(landing.focus)
      if (!revisit) this.favoriteOpened(shelf, id)
    } catch (err) {
      if (active() && !afterLogin && fresh?.loginRequired && this.nativeDrive()) {
        this.requestLogin([], undefined, DriveLogin.expired(err as Error), [], [], { bookmark: id })
      } else if (active() && !afterLogin && fromHome && account && this.favoriteMatches &&
        DriveLogin.expired(err as Error)) {
        // bindFavorites has already consumed the target. Only this failed
        // read, while still current, may hand it to the login page.
        await this.expired(account, id)
      } else if (active()) this.failure(err as Error)
    } finally {
      fresh?.cancel()
      if (read === this.driveRead && !this.disposed) this.busy = false
    }
  }

  private reveal(current: DriveFile): void {
    if (this.highlightTimer >= 0) clearTimeout(this.highlightTimer)
    this.highlight = fileKey(current)
    this.highlightTimer = setTimeout(() => { this.highlight = '' }, 1400)
  }

  // A path may be reused after a search or while a context menu is open.
  // Baidu uses the path as the row key but the stable fs_id as its grant.
  // Other providers may instead rotate a temporary download token.
  private liveFile(selected: DriveFile): DriveFile | undefined {
    const key = fileKey(selected)
    const rows = this.items.filter((file: DriveFile) => fileKey(file) === key)
    if (rows.length !== 1) return undefined
    const current = rows[0]
    if (current.name !== selected.name || current.bytes !== selected.bytes || current.spaceId !== selected.spaceId ||
      current.modified !== selected.modified || current.contentRevision !== selected.contentRevision ||
      current.listedParent !== selected.listedParent || current.listedVersion !== selected.listedVersion ||
      current.md5 !== selected.md5 || !!current.space !== !!selected.space || !!current.readOnly !== !!selected.readOnly ||
      (this.link.platform === 'baidu' && (this.drive || selected.folder) &&
        (!selected.grant || selected.grant !== current.grant))) return undefined
    return current
  }

  // Search snapshots can refer to a sibling or a renamed/replaced parent.
  // Validate the chain before switching folders, including same-path hits.
  private async reloadHit(path: DriveFile[], hit: DriveFile, inspect: boolean, extra: DriveFile[] = [],
    opening?: MediaOpening): Promise<boolean> {
    const owner = this.account
    const previous = this.session
    if (!owner && !previous) return false
    const platform = this.link.platform
    const signed = AccountStore.watching(platform)
    const read = ++this.driveRead
    const current = (): boolean => !this.disposed && !this.web && read === this.driveRead &&
      this.account === owner && this.session === previous && signed()
    const valid = (): boolean => current() && (!opening || opening.current())
    let child: ShareSession | undefined
    let visitor: Personal | undefined
    let rows: DriveFile[] = []
    // Cancel only this lookup. The finder and any adopted listing keep
    // separate readers, and an old finally must not detach a newer lookup.
    const cancel = (): void => {
      if (this.cancelHit !== cancel) return
      this.cancelHit = undefined
      this.driveRead++
      this.busy = false
      child?.cancel()
      child = undefined
      visitor?.close()
      visitor = undefined
    }
    this.cancelHit = cancel
    if (opening) opening.cancel = cancel
    this.busy = true
    try {
      if (!owner) child = previous!.fork()
      // These adapters bind file positions, versions or family permissions
      // to a listing. A cancelled read must not change the visible reader.
      else if (opening || ['weiyun', 'pan123', 'wopan'].includes(platform)) {
        visitor = owner.forkReader()
        if (platform === 'ctfile') await visitor.connect()
      }
      const drive = visitor ?? owner
      const group: DirectoryGroup = { path, parent: '', files: [hit].concat(extra), relative: '' }
      const live = await refreshSearchGroup(platform, group, !!owner,
        async (id: string, parents: DriveFile[]): Promise<DriveFile[]> => {
          rows = drive ? await drive.list(id) : await child!.list(id, parents)
          return rows
        }, valid, inspect)
      if (!valid()) return false
      // Keep the origin until all post-read permission and identity checks
      // succeed, including commands that will then leave the finder.
      if (!this.searchOrigin) {
        this.searchOrigin = {
          stack: this.stack, rows: this.items, offset: this.scrollOffset, pageState: this.pageState,
          owner, session: previous, current: this.listingCurrent ?? signed, history: this.history
        }
        this.history = new DirectoryTrail()
      } else this.history.clear()
      if (visitor) {
        const old = this.searchOrigin.visitor
        this.searchOrigin.visitor = visitor
        this.account = visitor
        visitor = undefined
        old?.close()
      }
      this.setDirection(changeDirection(this.stack.length, live.path.length))
      this.folderStamp++
      this.scrollOffset = 0
      this.highlight = ''
      this.pendingDownload = []
      this.clearSelection()
      this.error = ''
      this.listingCurrent = signed
      if (child) {
        if (previous !== this.searchOrigin?.session) previous?.cancel()
        this.session = child
        child = undefined
      }
      this.stack = live.path
      this.items = rows
      return true
    } catch (error) {
      if (valid()) {
        const login = child?.loginRequired && this.nativeDrive()
        const expired = DriveLogin.expired(error as Error)
        if (opening) {
          if (!login && !(owner && expired)) {
            opening.problem = (error as Error).message === '搜索结果已变化，请重新搜索' ?
              '搜索结果已变化，请返回重新搜索' : '未能核对文件，请重试或返回搜索结果'
            return false
          }
          opening.dismiss()
          if (login && this.whenVisible && !await this.whenVisible()) return false
          if (!current()) return false
        }
        if (login) this.requestLogin([], undefined, expired)
        else this.failure(error as Error)
      }
      return false
    } finally {
      if (this.cancelHit === cancel) this.cancelHit = undefined
      if (opening && opening.cancel === cancel) opening.cancel = undefined
      child?.cancel()
      visitor?.close()
      if (read === this.driveRead && !this.disposed) this.busy = false
    }
  }

  private hitFavorite(path: DriveFile[], file: DriveFile): string {
    if ((this.drive ? !this.account : !this.session || !this.shelf?.forShare(this.link, this.session.shareId)) ||
      !this.favoritesReady || !this.shelf?.valid() ||
      !this.listingCurrent?.() || !this.favoriteLocation(path, file)) return ''
    if (this.drive && this.link.platform === 'ctfile' && (!file.spaceId || file.spaceId !== this.account?.readWorkspace() ||
      path.some((folder: DriveFile) => folder.spaceId !== file.spaceId))) return ''
    return this.shelf.find(this.savedFiles, path, file) ? '取消收藏' : '收藏'
  }

  // All-files search may start from a read-only space. Use the hit's own
  // breadcrumb for both the menu and the revalidated action.
  private canManageHit(name: string, path: DriveFile[], file: DriveFile): boolean {
    if (!this.drive || !this.account || !this.listingCurrent?.() || this.disposed || this.scanning || this.web ||
      !file.id || file.space || file.readOnly || this.readOnly(path) ||
      path.some((dir: DriveFile, index: number) => !dir.id || !dir.folder || !!dir.space &&
        (index !== 0 || dir.id !== dir.spaceId || dir.id.startsWith('@')))) return false
    if (path[0]?.space && (path[0].id !== file.spaceId ||
      path.some((dir: DriveFile) => dir.spaceId !== file.spaceId))) return false
    if (this.link.platform === 'ctfile') {
      const space = this.account.uploadSpace()
      if (!space || space !== file.spaceId || space !== this.account.readWorkspace() ||
        path.some((dir: DriveFile) => dir.spaceId !== space)) return false
    }
    if (this.link.platform === 'baidu' && (!file.grant || path.some((dir: DriveFile) => !dir.grant))) return false
    if (name === '移动') return this.movable([file], path)
    if (name === '分享') return this.canShare(path)
    return name === '重命名' || name === '删除'
  }

  private async openHit(name: string, path: DriveFile[], hit: DriveFile, extra: DriveFile[] = []): Promise<void> {
    if (!this.searching || this.disposed || this.busy || this.pending || this.scanning || this.web) return
    if (name === '复制名称') { this.onCopy(hit.name); return }
    if (this.listingCurrent && !this.listingCurrent()) { this.toast('账号已变更，请重新打开'); return }
    const favorite = name === '收藏' || name === '取消收藏'
    const shelf = this.shelf
    if (favorite && name !== this.hitFavorite(path, hit)) { this.toast('收藏状态已变化，请重新选择'); return }
    const saved = name === '取消收藏' ? shelf?.find(this.savedFiles, path, hit)?.id : undefined
    const restore = name === '转存'
    if (restore && (this.drive || !this.session || !this.canShare() || !restorableHit(path, [hit].concat(extra)))) {
      this.toast('所选项目不允许转存')
      return
    }
    const manage = ['移动', '重命名', '分享', '删除'].includes(name)
    if (manage && (extra.length || !this.canManageHit(name, path, hit))) {
      this.toast('所选项目不支持此操作')
      return
    }
    const inspect = manage || restore || favorite || name === '定位' || name === '详情' || (name === '打开' && hit.folder)
    if (!inspect && path.concat([hit]).some((file: DriveFile) =>
      !!file.downloadBlocked || (name === '复制到' && !!file.restoreBlocked))) {
      this.toast('所选项目不支持此操作')
      return
    }
    const keepResults = ['打开', '预览', '播放', '定位', '详情', '下载', '下载到…'].includes(name)
    const owner = this.searchOrigin?.owner ?? this.account
    if (this.onPrepareMedia && !hit.folder && !hit.space && !extra.length && ['打开', '播放', '预览'].includes(name) &&
      kind(hit.name) !== 'file' && (this.downloadable() || !!hit.download)) {
      // The finder must stay mounted while the destination owns this read.
      // A retry starts from the same search, never from the previous hit's grants.
      const finder = this.searchBack
      const source = this.searchOrigin?.session ?? this.session
      const signed = AccountStore.watching(this.link.platform)
      const route = path.slice()
      const valid = (): boolean => !this.disposed && !this.web && this.searching && this.searchBack === finder &&
        (this.searchOrigin?.owner ?? this.account) === owner && this.account === (this.searchOrigin?.visitor ?? owner) &&
        (this.searchOrigin?.session ?? this.session) === source && signed() && this.listingCurrent?.() === true
      this.onPrepareMedia(hit.name, kind(hit.name) === 'preview', async (attempt: MediaOpening) => {
        if (!attempt.current()) return
        if (!valid() || this.pending || this.busy || this.scanning) { attempt.dismiss(); return }
        const loaded = await this.reloadHit(route, hit, false, [], attempt)
        if (!attempt.current()) return
        if (!valid()) { attempt.dismiss(); return }
        if (!loaded) return
        const file = this.liveFile(hit)
        if (!file || file.downloadBlocked || (!this.downloadable() && !file.download)) {
          attempt.problem = '搜索结果已变化，请返回重新搜索'
          return
        }
        await this.preview(file, false, attempt)
      })
      return
    }
    if (!await this.reloadHit(path, hit, inspect, extra) || !this.searching || this.disposed || this.busy || this.web || this.error ||
      (this.searchOrigin?.owner ?? this.account) !== owner || this.account !== (this.searchOrigin?.visitor ?? owner) ||
      (this.listingCurrent && !this.listingCurrent())) return
    const current = this.liveFile(hit)
    if (!current) {
      this.toast('文件已变化，请重新搜索')
      return
    }
    if (manage && !this.canManageHit(name, this.stack, current)) {
      this.toast('目录权限已变化，请重新搜索')
      return
    }
    if (favorite && (this.shelf !== shelf || this.hitFavorite(this.stack, current) !== name ||
      (saved && saved !== shelf?.find(this.savedFiles, this.stack, current)?.id))) {
      this.toast('收藏状态已变化，请重新选择')
      return
    }
    if (name === '定位' || (name === '打开' && current.folder)) {
      this.hitDepth = this.stack.length + (name === '打开' ? 1 : 0)
      this.searching = false
    }
    if (name === '打开' && current.folder) {
      await this.load(this.stack.concat([current]))
      return
    }
    const targets = [current]
    if (restore) {
      for (const item of extra) {
        const live = this.liveFile(item)
        if (!live) { this.toast('文件已变化，请重新搜索'); return }
        targets.push(live)
      }
      if (!restorableHit(this.stack, targets)) { this.toast('所选项目不允许转存'); return }
    }
    if (!keepResults) this.stopSearch()
    this.reveal(current)
    if (name !== '定位') this.action(name, targets)
  }

  private async searchBatch(name: string, groups: DirectoryGroup[], accepted?: () => void): Promise<void> {
    if (!this.searching || this.disposed || this.busy || this.pending || this.scanning || this.web || !groups.length) return
    if (this.listingCurrent && !this.listingCurrent()) { this.toast('账号已变更，请重新打开'); return }
    if (name === '转存') {
      if (this.drive || !this.session || !this.canShare()) return
      if (groups.length > 1) {
        let selected: DriveFile[]
        try { selected = restoreFiles(groups) }
        catch (err) { this.failure(err as Error); return }
        this.stopSearch()
        this.destination(selected, false, groups)
        return
      }
      const group = groups[0]
      if (!group.files.length) return
      if (group.files.length > 100) { this.toast('每次最多选择 100 项'); return }
      this.openHit(name, group.path, group.files[0], group.files.slice(1))
      return
    }
    const items: DriveFile[] = []
    const paths: DriveFile[][] = []
    for (const group of groups) {
      if (group.path.some((folder: DriveFile) => !!folder.downloadBlocked || (name === '复制到' && !!folder.restoreBlocked))) {
        this.toast('所选目录不支持此操作')
        return
      }
      for (const file of group.files) {
        if (file.space || file.downloadBlocked) { this.toast('请选择可下载的文件'); return }
        items.push(file)
        paths.push(group.path)
      }
    }
    if (!items.length) return
    if (name === '复制到') {
      if (!this.canCopy() || !items.every((file: DriveFile, i: number) =>
        this.drive ? copySelection(file, this.link.platform, paths[i]) : shareCopySelection(file, this.link.platform))) {
        this.toast('所选项目中有文件不支持复制')
        return
      }
      if (items.length > MAX_COPY_SELECTION) { this.toast('一次最多复制 ' + MAX_COPY_SELECTION + ' 项'); return }
      const names = new Set<string>(items.map((file: DriveFile) => file.name.normalize('NFC').toLowerCase()))
      if (names.size !== items.length) { this.toast('同名项目请分批复制或先改名'); return }
      this.stopSearch()
      this.targets = items
      this.copyPaths = paths
      this.presentSheet(name)
    } else if (name === '下载' || name === '下载到…') {
      const finder = this.searchBack
      const current = (): boolean => !this.disposed && this.searching && !this.web && this.searchBack === finder &&
        this.listingCurrent?.() === true
      try {
        const added = await this.downloadBatch(items, false, groups, name === '下载到…')
        if (added && current()) accepted?.()
      } catch (err) {
        if (current()) this.failure(err as Error)
      }
    }
  }

  private downloadable(): boolean {
    return this.drive ? personalDownload(this.link.platform) : shareDownload(this.link.platform) ||
      (temporaryDownload(this.link.platform) && Queue.options().temporaryShares)
  }

  private selectedDownloadable(): boolean {
    const supported = this.downloadable()
    return this.selected().some((row: DriveFile) => !row.space && !row.downloadBlocked &&
      (supported || !!row.download || (this.link.platform === 'ilanzou' && row.folder)))
  }

  private selectable(): boolean {
    if (this.items.some((f: DriveFile) => f.space)) return false
    if (this.items.length && !this.selectionRows().length) return false
    return this.drive || this.downloadable() || this.canShare() || this.link.platform === 'ilanzou' ||
      this.items.some((file: DriveFile) => !!file.download)
  }

  private async enterDrive(adding: boolean = false): Promise<void> {
    if (this.busy || this.scanning || this.pending || this.disposed) return
    if (this.personalTarget && !this.favoriteValid?.()) {
      this.personalTarget = ''
      this.toast('账号或收藏已变化，请重新选择')
      this.onClose()
      return
    }
    const current = AccountStore.watching(this.link.platform)
    this.busy = true
    let account: Personal | undefined
    try {
      if (!adding) account = await DriveLogin.open(this.link.platform)
      if (this.disposed || !current()) { account?.close(); return }
      if (!account) {
        await this.showWeb(true, !adding && DriveLogin.legacyPage(this.link.platform))
        return
      }
      this.stopLogin()
      this.account?.close()
      this.account = account
      this.listingCurrent = current
      this.accountPage = true
      this.web = false
      this.drive = true
      this.stack = []
      this.info = ''
    } catch {
      account?.close()
      this.error = '未能读取本机账号，请重试'
      return
    } finally { this.busy = false }
    if (this.uploadId && account) {
      await this.openUpload(account, current)
      return
    }
    let path: DriveFile[] = []
    if (this.temporaryId && account) {
      const id = this.temporaryId
      this.temporaryId = ''
      const active = (): boolean => !this.disposed && !this.web && this.account === account && current()
      this.busy = true
      try {
        await account.connect()
        if (!active()) return
        path = await TemporaryCopies.locate(id, this.link.platform, account, active)
        if (!active()) return
        this.info = this.accountInfo(account)
      } catch {
        if (!active()) return
        this.toast('未找到原临时目录，已返回网盘首页')
      } finally { this.busy = false }
    }
    await this.loadDrive(path)
  }

  private async openUpload(account: Personal, current: () => boolean): Promise<void> {
    const id = this.uploadId
    this.uploadId = ''
    const target = UploadQueue.location(id)
    const read = ++this.driveRead
    const active = (): boolean => !this.disposed && this.account === account && !this.web && read === this.driveRead
    const valid = (): boolean => active() && current() && UploadQueue.location(id) === target
    this.busy = true
    let path: DriveFile[] = []
    try {
      if (!target || target.platform !== this.link.platform || !valid()) throw new Error('目标账号已变化')
      const workspace = target.platform === 'ctfile' ? target.workspace : undefined
      await account.connect(false, workspace)
      if (!valid() || workspace && account.readWorkspace() !== workspace) throw new Error('目标空间已变化')
      path = await uploadTrail(target, (parent: string) => account.list(parent), valid)
      if (!valid()) throw new Error('目标目录已变化')
      this.info = this.accountInfo(account)
    } catch (err) {
      if (active()) {
        this.toast('无法确认原账号或目标目录，请重新打开网盘')
        this.onClose()
      }
      return
    } finally {
      if (active()) this.busy = false
    }
    if (valid()) await this.loadDrive(path)
  }

  private async capacity(account: Personal): Promise<void> {
    const current = AccountStore.watching(this.link.platform)
    try {
      await account.capacity()
      if (!this.disposed && current() && this.account === account && account.total > 0) {
        this.info = this.accountInfo(account)
        this.onCapacity(this.link.platform, account.used, account.total)
      }
    } catch {
      // Capacity can be unavailable even when the user's file list is valid.
    }
  }

  private expireOriginal(platform: string, owner: string): boolean {
    if (this.disposed || !this.drive || !this.account || this.web || this.preparing || !this.listingCurrent?.() ||
      !owner || this.link.platform !== platform || AccountStore.ownerId(platform) !== owner) return false
    this.expired(this.account)
    return true
  }

  private continueExpiry(): void {
    if (this.pending || this.scanning || !this.deferredExpiry) return
    const account = this.deferredExpiry
    this.deferredExpiry = undefined
    this.expired(account)
  }

  private async expired(account: Personal, bookmark: string = this.personalTarget): Promise<void> {
    if (this.disposed || this.account !== account || this.web || this.preparing) return
    if (this.pending || this.scanning) {
      this.deferredExpiry = account
      return
    }
    const id = this.link.platform
    const revisit = bookmark && this.drive && this.personal && !this.revisitingFavorite && !this.adding &&
      !this.reloginId && !this.loginPage && this.favoriteMatches && this.listingCurrent?.() && this.favoriteValid?.()
    this.favoriteLogin = undefined
    this.personalTarget = ''
    this.history.clear()
    this.resumeOwner = AccountStore.ownerId(id)
    this.resumeStack = this.resumeOwner ? this.stack.slice() : []
    this.resumeWorkspace = id === 'ctfile' && this.resumeOwner ? account.readWorkspace() : ''
    this.onPresence(id, Presence.Check)
    this.clearFavorites()
    this.closeSheet()
    this.clearSelection()
    this.stopSearch()
    this.account = undefined
    account.close()
    this.items = []
    this.info = ''
    this.busy = true
    let retry: (() => boolean) | undefined
    try {
      if (revisit) retry = await AccountStore.expireForFavorite(id, this.resumeOwner)
      else await AccountStore.expire(id)
    } catch {}
    if (this.disposed) return
    if (this.whenVisible) {
      // Revoke immediately, but never open a sign-in surface underneath a
      // transfer detail page or after another account has taken its place.
      const current = AccountStore.watching(id)
      const owner = this.resumeOwner
      const pinned = !!owner && AccountStore.canRelogin(id, owner)
      const visible = await this.whenVisible()
      if (this.disposed || this.account || this.web) return
      if (!visible || !current() || pinned && !AccountStore.expiredOwner(id, owner)) {
        this.busy = false
        this.error = '账号状态已变化，请重新进入网盘'
        return
      }
    }
    await this.showWeb(true)
    if (retry && !this.disposed && !this.leavingLogin && this.web && this.isolated && this.accountPage) {
      this.favoriteLogin = retry
      this.personalTarget = bookmark
    }
  }

  private stopLogin(): void {
    this.login?.stop()
    this.login = undefined
    this.loginRetry = false
  }

  private accountInfo(account: Personal): string {
    return (account.name || this.link.label) + (account.total ? '   ' + displaySize(account.used) +
      ' / ' + displaySize(account.total) : '')
  }

  private async pageLogin(): Promise<Login | undefined> {
    const login = await activeSession(this.link.platform, this.controller, this.isolated)
    if (login?.platform === 'aliyun') {
      const host = this.getUIContext().getHostContext() as common.UIAbilityContext
      login.device = await new Library(host).driveDevice()
    }
    return login
  }

  private watchLogin(): void {
    if (this.disposed || this.leavingLogin || !this.web || this.login || !this.nativeDrive()) return
    const provider = providers.find((p: Provider) => p.id === this.link.platform)
    if (!provider || (!this.loginPage && !this.accountPage)) return
    const own = hostOf(loginUrl(this.link.platform, provider.home))
    if (this.domain !== own && !provider.hosts.some((h: string) => this.domain === h || this.domain.endsWith('.' + h))) return
    const watch = new DriveLogin()
    this.login = watch
    watch.start(this.link.platform, (account: Personal, files: DriveFile[]) => {
      if (this.disposed || !this.web || this.login !== watch) { account.close(); return }
      this.login = undefined
      this.onPresence(this.link.platform, Presence.Active)
      this.terms.bind(AccountStore.watching(this.link.platform))
      this.folderStamp++
      this.onCapacity(this.link.platform, account.used, account.total)
      if (this.favoriteLogin) {
        const retry = this.favoriteLogin
        this.favoriteLogin = undefined
        if (this.personalTarget && this.isolated && !this.loginPage && !this.leavingLogin && !this.reloginId &&
          this.resumeOwner === AccountStore.ownerId(this.link.platform) && retry()) {
          // Never revive the original entry or its edit/remove callbacks.
          this.favoriteValid = AccountStore.watching(this.link.platform)
          this.revisitingFavorite = true
        } else {
          this.personalTarget = ''
          this.toast('账号或收藏已变化，请重新选择')
        }
      }
      if (this.isolated) AccountStore.finishLogin()
      this.reloginId = ''
      if (this.loginPage) {
        account.close()
        this.history.clear()
        const files = this.pendingDownload
        const groups = this.pendingGroups
        const retry = this.pendingRetry
        const preview = this.pendingPreview
        const save = this.restoreAfterLogin
        this.endLogin()
        this.resumeShare(files, preview, save, groups, retry)
        return
      }
      this.account?.close()
      this.account = account
      this.listingCurrent = AccountStore.watching(this.link.platform)
      this.info = this.accountInfo(account)
      this.items = files
      this.stack = []
      this.error = ''
      this.busy = false
      this.drive = true
      this.web = false
      if (this.personalTarget) {
        this.resumeOwner = ''
        this.resumeStack = []
        this.resumeWorkspace = ''
        // Login probes may return only the first page. Load a complete
        // directory and rebind the shelf before following a home shortcut.
        this.loadDrive([])
        return
      }
      this.bindFavorites()
      const previous = this.resumeStack
      this.resumeStack = []
      const same = this.resumeOwner && this.resumeOwner === AccountStore.ownerId(this.link.platform)
      this.resumeOwner = ''
      const workspace = this.resumeWorkspace
      this.resumeWorkspace = ''
      if (same && workspace && this.link.platform === 'ctfile' && account.readWorkspace() !== workspace) {
        this.switchWorkspace(workspace).then((ok: boolean) => {
          if (ok && this.account?.readWorkspace() === workspace && previous.length) this.restorePath(this.account, previous)
        })
      } else if (same && previous.length) this.restorePath(account, previous)
      else if (account.loginPageSize > 0 && files.length >= account.loginPageSize) this.loadDrive([])
      else this.capacity(account)
    }, needsPage(this.link.platform) ? () => this.pageLogin() : undefined, this.isolated, (available: boolean, reason?: string) => {
      if (this.disposed || this.login !== watch || !this.web) return
      this.loginRetry = available
      if (reason) this.toast(reason)
    })
  }

  private async resumeShare(files: DriveFile[], preview: DriveFile | undefined, save: DriveFile[],
    groups: DirectoryGroup[] = [], retry?: ShareRetry): Promise<void> {
    if (this.disposed || this.web || this.drive || this.busy || this.pending || this.scanning || this.mode) return
    // A different account must never inherit a pending transfer or bookmark.
    if (retry?.owner && retry.owner !== AccountStore.ownerId(this.link.platform) ||
      retry?.bookmark && !retry.owner) {
      this.toast('已登录，请在当前账号重新选择')
      await this.load([], true)
      return
    }
    if (retry?.bookmark || retry?.root) {
      await this.load([], true, retry.bookmark)
      return
    }
    // Keep a fast package's anonymous preview for the comparison made at
    // confirmation. A new preview could silently replace the selected set.
    if (save.length && this.fastShare()) {
      await this.destination(save, true)
      return
    }
    const valid = AccountStore.watching(this.link.platform)
    const previous = this.session
    const groupedSave = groups.length > 1 && save.length > 0 && !files.length && !preview
    const grouped = groups.length > 0 && files.length > 0 && !preview && !save.length
    if (grouped || groupedSave) this.history.clear()
    const reading = this.load(grouped || groupedSave ? [] : this.stack.slice(), true)
    const fresh = this.session
    await reading
    if (this.disposed || this.web || !valid() || !fresh || previous === fresh || this.session !== fresh || this.error) return
    if (groupedSave) {
      await this.destination(save, true, groups)
      return
    }
    if (grouped) {
      await this.downloadBatch(files, true, groups, retry?.chooseFolder ?? false)
      return
    }
    const requested = preview ? [preview] : files.length ? files : save
    if (!requested.length) return
    const verified: DriveFile[] = []
    const listing = new Map<string, DriveFile | undefined>()
    for (const item of this.items) {
      const key = fileKey(item)
      listing.set(key, listing.has(key) ? undefined : item)
    }
    for (const before of requested) {
      const row = listing.get(fileKey(before))
      if (!row || !before.id || before.name !== row.name || before.bytes !== row.bytes ||
        (before.spaceId && before.spaceId !== row.spaceId) || (before.md5 && before.md5 !== row.md5) ||
        (before.folder && this.link.platform === 'baidu' && (!before.grant || before.grant !== row.grant)) ||
        (!row.folder && before.modified && before.modified !== row.modified) ||
        (before.contentRevision && before.contentRevision !== row.contentRevision) ||
        (save.length ? row.restoreBlocked : row.downloadBlocked)) {
        this.toast('分享内容或权限已变化，请重新选择')
        return
      }
      verified.push(row)
    }
    if (preview) await this.preview(verified[0], true)
    else if (files.length) await this.downloadBatch(verified, true, [], retry?.chooseFolder ?? false)
    else await this.destination(verified, true)
  }

  private async restorePath(account: Personal, path: DriveFile[]): Promise<void> {
    if (this.disposed || this.account !== account || this.web) return
    if (this.link.platform === 'ctfile' && path.some((row: DriveFile) => row.spaceId !== account.readWorkspace())) return
    if (!path[0]?.space && !path.some((file: DriveFile) => file.id.startsWith('@'))) {
      await this.loadDrive(path)
      return
    }
    // Family IDs are session-scoped. Reissue them one level at a time from
    // the authenticated listing, never replay a previous session's path.
    const read = ++this.driveRead
    const valid = (): boolean => read === this.driveRead && this.account === account && !this.disposed && !this.web
    this.busy = true
    this.capacity(account)
    try {
      let rows = await account.list('@spaces')
      const restored: DriveFile[] = []
      for (const before of path) {
        if (!valid()) return
        const matches = rows.filter((file: DriveFile) => file.folder && file.id === before.id && file.name === before.name &&
          !!file.space === !!before.space && !!file.readOnly === !!before.readOnly && file.spaceId === before.spaceId)
        if (matches.length !== 1) throw new Error('请重新选择空间')
        restored.push(matches[0])
        rows = await account.list(matches[0].id)
      }
      if (!valid()) return
      this.folderStamp++
      this.stack = restored
      this.items = rows
    } catch (err) {
      if (!valid()) return
      if (DriveLogin.expired(err as Error)) await this.expired(account)
      else this.toast('网盘空间已变化，请重新选择')
    } finally { if (valid()) this.busy = false }
  }

  private webAddress(): string {
    const provider = providers.find((p: Provider) => p.id === this.link.platform)
    if (provider && (this.accountPage || this.loginPage)) return loginUrl(provider.id, provider.home)
    return this.link.url.replace(/^http:\/\//i, 'https://')
  }

  private openDrive(): void {
    if (this.scanning || this.disposed || this.pending || this.busy) return
    this.web = false
    this.getUIContext().postFrameCallback({ onIdle: () => {}, onFrame: () => { this.enterDrive() } })
  }

  private async loadDrive(path: DriveFile[], background: boolean = false): Promise<void> {
    const account = this.account
    if (!account || this.busy || this.disposed) return
    const read = ++this.driveRead
    const active = (): boolean => read === this.driveRead && this.account === account && !this.disposed
    if (!background) {
      this.busy = true
      this.error = ''
      this.stack = path
      if (this.refreshingStamp !== this.folderStamp) this.items = []
    }
    try {
      if (!this.info) {
        await account.connect()
        if (!active()) return
        this.info = this.accountInfo(account)
      }
      const files = await account.list(this.parent())
      if (active()) {
        if (background && (this.picking || this.searching || this.pending || this.mode || this.scanning)) {
          this.scheduleRefresh(this.parent())
          return
        }
        this.error = ''
        this.items = files
        this.onPresence(this.link.platform, Presence.Active)
        this.bindFavorites()
        if (background || !path.length || !account.total) this.capacity(account)
      }
    } catch (err) {
      if (active()) {
        const reason = (err as Error).message || ''
        if (DriveLogin.expired(err as Error)) { await this.expired(account); return }
        if (background) return
        if (!this.info) this.onPresence(this.link.platform, Presence.Check)
        this.error = /^[一-鿿]/.test(reason) && !reason.includes('://') ? reason : '目录读取失败，请稍后重试'
      }
    } finally { if (active()) this.busy = false }
  }

  private finishScan(job: FolderJob): void {
    if (this.job !== job) return
    this.job = undefined
    this.dismissUc?.()
    const session = this.scanSession
    const drive = this.scanDrive
    this.scanSession = undefined
    this.scanDrive = undefined
    this.scanShare?.close()
    this.scanShare = undefined
    try { session?.cancel() } catch {}
    try { drive?.close() } catch {}
    this.scanning = false
  }

  private stopBatch(): void {
    const job = this.job
    if (!job) return
    job.cancel()
    this.finishScan(job)
  }

  private toggleItem(id: string): void {
    this.chosen = this.chosen.includes(id) ? this.chosen.filter((s: string) => s !== id) : this.chosen.concat([id])
  }

  private requestLogin(roots: DriveFile[], preview?: DriveFile, expired: boolean = false, save: DriveFile[] = [],
    groups: DirectoryGroup[] = [], retry: ShareRetry = {}): void {
    if (this.disposed || this.web || this.preparing || !this.nativeDrive()) return
    retry.owner = AccountStore.ownerId(this.link.platform)
    if (expired || AccountStore.expired(this.link.platform)) {
      this.renewShareLogin(roots, preview, save, groups, retry)
      return
    }
    const current = this.session
    const valid = AccountStore.watching(this.link.platform)
    const task = retry.bookmark && retry.owner ? '定位收藏' : preview ? '预览文件' : roots.length ? '下载所选文件' : save.length ? '选择转存目录' : '打开此分享'
    this.getUIContext().showAlertDialog({
      title: '登录' + this.link.label + '？', message: '登录后将继续' + task + '。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '确认', action: () => {
        if (!this.disposed && !this.web && current === this.session && valid()) this.beginLogin(roots, preview, save, groups, retry)
      } }
    })
  }

  private async renewShareLogin(roots: DriveFile[], preview: DriveFile | undefined, save: DriveFile[],
    groups: DirectoryGroup[] = [], retry?: ShareRetry): Promise<void> {
    const platform = this.link.platform
    const session = this.session
    if (!AccountStore.expired(platform)) {
      const active = AccountStore.watching(platform)
      this.preparing = true
      this.history.clear()
      this.onPresence(platform, Presence.Check)
      try { await AccountStore.expire(platform) } catch {}
      finally { this.preparing = false }
      if (!active() && !AccountStore.expired(platform)) return
    }
    if (this.disposed || this.web || this.session !== session) return
    await this.beginLogin(roots, preview, save, groups, retry)
  }

  private async beginLogin(roots: DriveFile[], preview?: DriveFile, save: DriveFile[] = [],
    groups: DirectoryGroup[] = [], retry?: ShareRetry): Promise<void> {
    const target = retry?.owner && AccountStore.canRelogin(this.link.platform, retry.owner) ? retry.owner : ''
    if (!await this.loginContext(false, target) || this.disposed) return
    this.stopSearch()
    this.pendingRetry = retry
    this.restoreAfterLogin = save.slice()
    this.pendingDownload = roots.slice()
    this.pendingGroups = groups.slice()
    this.pendingPreview = preview
    this.loginPage = true
    this.web = true
    this.percent = 0
  }

  private endLogin(): void {
    this.restoreAfterLogin = []
    this.pendingGroups = []
    this.pendingRetry = undefined
    this.pendingDownload = []
    this.pendingPreview = undefined
    this.stopLogin()
    if (this.isolated) AccountStore.finishLogin()
    this.web = false
    this.loginPage = false
    this.domain = hostOf(this.link.url)
  }

  private async downloadBatch(roots: DriveFile[], afterLogin: boolean = false,
    groups: DirectoryGroup[] = [], chooseFolder: boolean = false, document?: DocumentReceipt): Promise<boolean> {
    if (this.disposed || this.scanning || this.web || !roots.length) return false
    if (this.listingCurrent && !this.listingCurrent()) {
      this.toast('账号已变更，请重新打开网盘')
      return false
    }
    const permitted = roots.filter((file: DriveFile) => !file.downloadBlocked)
    if (!permitted.length) {
      this.toast('所选项目中有文件不允许下载')
      return false
    }
    const listing = roots.some((row: DriveFile) => row.folder)
    const single = roots.length === 1 && !listing
    if (document && (!single || groups.length || chooseFolder)) return false
    if (document && this.account) {
      const prior = Queue.document(this.link.platform, AccountStore.downloadId(this.link.platform),
        { file: roots[0], path: this.stack })
      if (prior?.read) {
        document.read = prior.read
        return true
      }
    }
    // Publish the in-flight handoff on the selected row before the first
    // await. A preview opened while the queue commits must not restore again.
    const track = single && !groups.length && kind(roots[0].name) === 'preview'
    const previous = track ? this.openedDocuments.get(roots[0]) : undefined
    if (previous && previous.stamp === this.folderStamp && previous.receipt.pending) return false
    const receipt = document ?? (track ? {} as DocumentReceipt : undefined)
    const job = new FolderJob()
    const parent = this.session
    let session = parent?.fork() ?? new ShareSession(this.link)
    const account = this.account
    const platform = this.link.platform
    const signed = AccountStore.watching(platform)
    const valid = (): boolean => !this.disposed && !this.web && this.job === job && this.account === account &&
      this.session === parent && this.link.platform === platform && signed()
    this.pendingDownload = []
    this.job = job
    this.scanSession = session
    this.scanning = true
    const batchId = util.generateRandomUUID(true)
    const result = job.summary()
    let issue = ''
    let submitted = false
    let remaining = roots.length
    let promptLogin = false
    let expired = false
    const title = roots.length === 1 ? roots[0].name : this.link.label + ' · ' + roots.length + ' 项'
    const defaultId = listing && !chooseFolder ? Queue.options().downloadFolder : undefined
    let emptySaved = false
    let destination: string | undefined = undefined
    if (receipt) {
      receipt.pending = true
      this.openedDocuments.set(roots[0], { stamp: this.folderStamp, receipt })
    }
    try {
      if (chooseFolder) {
        destination = await Queue.pickFolder(valid)
        if (!destination || !valid()) return false
      }
      const drive = account?.forkReader()
      this.scanDrive = drive
      if (groups.length && platform === 'ctfile' && drive) await drive.connect()
      const existing: DirectoryGroup = { path: this.stack.slice(), files: roots, relative: '', parent: '' }
      const selections = groups.length ? groups : [existing]
      for (let index = 0; index < selections.length; index++) {
        if (!valid()) return false
        if (index && !drive) {
          submitted = submitted || this.scanShare?.hasSubmitted() === true
          this.scanShare?.close()
          this.scanShare = undefined
          session.cancel()
          session = parent?.fork() ?? new ShareSession(this.link)
          this.scanSession = session
        }
        const group = selections[index]
        const route = !drive && temporaryDownload(platform) ? new ShareDownload(this.link, Queue.options(), session, valid) : undefined
        this.scanShare = route
        let ancestors = group.path
        let current: DriveFile[] = []
        try {
          let targets = group.files
          if (groups.length) {
            const live = await refreshSearchGroup(platform, group, !!drive,
              (id: string, path: DriveFile[]) => drive ? drive.list(id) :
                afterLogin ? session.listAfterLogin(id, path) : session.list(id, path), valid)
            ancestors = live.path
            targets = live.files
          }
          const allowed = targets.filter((file: DriveFile) => !file.downloadBlocked)
          const folder = ancestors.length ? ancestors[ancestors.length - 1].id : ''
          current = drive ? (groups.length ? targets : await drive.downloadSelection(ancestors, targets, valid)) :
            route ? await route.select(allowed, ancestors, afterLogin) :
              await session.prepareDownload(folder, allowed, afterLogin, ancestors)
          if (!drive && allowed.length < targets.length) current.push(...targets.filter((file: DriveFile) => file.downloadBlocked))
        } catch (err) {
          if (!valid()) return false
          if (!groups.length || session.loginRequired || DriveLogin.expired(err as Error) ||
            /账号|登录|过于频繁|请求受限|限流/.test((err as Error).message)) throw err as Error
          job.failSelection(group.files.length, err as Error)
          remaining -= group.files.length
          continue
        }
        if (this.job !== job || this.disposed) return false
        if (!valid()) throw new Error('账号已变更，请重新打开网盘')
        await job.start(batchId, title, current,
          (row: DriveFile) => drive ? drive.list(row.id) : route ? route.list(row.id) : session.list(row.id),
          async (row: DriveFile, batch: Batch) => {
            if (!valid()) { job.cancel(); throw new Error('已停止') }
            const path = ancestors.concat(batch.parents ?? [])
            let owner = ''
            if (drive) {
              owner = await AccountStore.downloadOwner(platform)
              if (!valid()) { job.cancel(); throw new Error('已停止') }
              if (await Queue.planOriginal(platform, owner, { file: row, path }, single ? undefined : batch, valid, destination, receipt)) return
              if (!valid()) { job.cancel(); throw new Error('已停止') }
            }
            const issued = route ? await route.ticket(row, path) : undefined
            try {
              const source = issued ? issued.source : drive && platform === 'quark' ?
                await drive.download(row, Queue.options().quarkFast, valid) : await originalFile(platform, row, session, drive)
              if (!valid()) { job.cancel(); throw new Error('已停止') }
              if (issued) owner = issued.owner
              else if (!owner && (drive || session.usesAccount())) owner = await AccountStore.downloadOwner(platform)
              if (!valid()) { job.cancel(); throw new Error('已停止') }
              let measured: MeasuredFile | undefined = undefined
              if (!issued && row.exactBytes === false && source.bytes === undefined &&
                ['ilanzou', 'feijipan', 'ctfile', 'lanzou'].includes(platform)) {
                const wifi = Queue.options().wifi
                const length = await driveLength(source.url, source.headers, wifi, valid)
                if (!valid()) { job.cancel(); throw new Error('已停止') }
                if (length !== undefined) measured = { bytes: length, wifi }
              }
              const refresh = issued ? issued.refresh : downloadRefresh(this.link, row, path,
                !!drive, session.usesAccount(), owner, '', false, source.fast === true, measured)
              // A share URL or a transcoded video is never an original.
              // Only bind the selected personal file or a confirmed copy.
              const original: OriginalHint | undefined = drive ? { file: row, path } :
                issued?.lease?.confirmed ? { file: issued.lease.item.file, path: issued.lease.item.path } : undefined
              await Queue.add(source.url, row.name, source.headers, single ? undefined : batch,
                source.bytes ?? measured?.bytes ?? (row.exactBytes === false ? 0 : row.bytes), platform, owner, valid, refresh,
                source.fast === true, issued?.lease?.id ?? '', source.fastReason ?? '', original, destination, receipt)
            } finally { issued?.lease?.release() }
          }, () => {}, valid,
          (error: Error) => {
            if (DriveLogin.expired(error)) expired = true
            return expired || session.loginRequired || /过于频繁|请求受限|限流/.test(error.message)
          })
        remaining -= group.files.length
        if (session.loginRequired || result.stopped || expired || (result.reason && DriveLogin.expired(new Error(result.reason)))) {
          if (remaining) job.interrupt(remaining, new Error(result.reason || '批量任务未完成'))
          break
        }
      }
      if (!valid()) return false
      expired = expired || (!!result.reason && DriveLogin.expired(new Error(result.reason)))
      if (result.emptyPaths.length && !result.failed && !result.stopped && !expired && !session.loginRequired) {
        try {
          await Queue.saveEmptyFolders(result.emptyPaths, valid, destination, defaultId)
          if (!valid()) return false
          emptySaved = true
        } catch {
          if (!valid()) return false
          issue = '空文件夹未全部保存，请检查下载目录'
        }
      } else if (!result.added || result.failed || result.stopped) {
        issue = single ? result.reason || '未能加入下载，请检查网络或打开原网页' :
          (result.stopped ? '已停止，' : '') + '加入 ' + result.added + ' 个文件，' +
          result.failed + ' 项未加入' + (result.reason ? '。' + result.reason : '')
      }
      promptLogin = !drive && session.loginRequired && !afterLogin && !result.added
      this.picking = false
      this.chosen = []
    } catch (err) {
      if (valid()) {
        expired = DriveLogin.expired(err as Error)
        const message = (err as Error).message ?? ''
        issue = /^[\u4e00-\u9fff，。]+$/.test(message) ? message : '未能加入下载，请检查登录和网络'
        if (result.added) {
          job.interrupt(remaining, err as Error)
          issue = '已加入 ' + result.added + ' 个文件，' + result.failed + ' 项未加入。' + issue
        }
        promptLogin = !account && session.loginRequired && !afterLogin
      }
    } finally {
      if (receipt) {
        receipt.pending = false
        if (!receipt.read && previous && this.openedDocuments.get(roots[0])?.receipt === receipt) {
          this.openedDocuments.set(roots[0], previous)
        }
      }
      if (destination) {
        try { await Queue.closeFolder(destination) } catch { if (!issue) issue = '未能释放下载目录授权' }
      }
      const active = valid()
      const sent = submitted || this.scanShare?.hasSubmitted() === true
      // Some earlier groups may already have committed tasks on cancellation.
      if (!single && Queue.finishBatch(batchId, job.summary()) === false && active) {
        issue = (result.added ? '已加入 ' + result.added + ' 个文件，部分' : '') + '任务未能保存，请检查剩余空间'
      }
      this.finishScan(job)
      if (active && signed()) {
        if (result.added || emptySaved) touchFeedback()
        if (expired && account) {
          if (result.added && issue) this.toast(issue)
          this.expired(account)
        } else if (promptLogin && !result.added) {
          if (sent) this.toast('已提交转存，请在登录后核对网盘目录')
          this.requestLogin(sent ? [] : permitted, undefined, expired, [], sent ? [] : groups, { chooseFolder })
        } else if (issue) this.toast(issue)
        else if (result.added) this.toast('已加入下载列表')
        else if (emptySaved) this.toast('已保存 ' + result.empty + ' 个空文件夹')
      }
    }
    return result.added > 0 || emptySaved
  }

  private toast(message: string): void {
    if (!this.disposed) this.getUIContext().getPromptAction().showToast({ message })
  }

  private failure(error: Error): void {
    if (this.account && DriveLogin.expired(error)) {
      const account = this.account
      const active = AccountStore.watching(this.link.platform)
      this.getUIContext().postFrameCallback({ onIdle: () => {}, onFrame: () => {
        if (active() && this.account === account) this.expired(account)
      } })
      return
    }
    const reason = error.message ?? ''
    this.toast(/^[一-鿿]/.test(reason) && !reason.includes('://') ? reason : '操作未完成，请核对登录和文件状态')
  }

  private clearSelection(): void {
    this.chosen = []
    this.picking = false
  }

  private selected(): DriveFile[] {
    const ids = new Set(this.chosen)
    return this.visible.filter((f: DriveFile) => ids.has(fileKey(f)))
  }

  private beginSelection(items: DriveFile[]): void {
    if (!this.picking) touchFeedback()
    this.picking = true
    this.chosen = items.map((item: DriveFile) => fileKey(item))
  }

  private selectionRows(): DriveFile[] {
    if (this.link.platform !== 'baidu') return this.visible
    return this.visible.filter((item: DriveFile) => !browseOnlyEntry(this.link.platform, this.drive, item))
  }

  private selectAll(): void {
    const rows = this.selectionRows()
    this.chosen = this.chosen.length === rows.length ? [] : rows.map((item: DriveFile) => fileKey(item))
  }

  // Some workspaces are read-only even when individual rows omit that flag.
  private selectedWritable(): boolean {
    if (!this.drive || !this.account || this.readOnly()) return false
    const items = this.selected()
    return items.length === this.chosen.length && items.every((file: DriveFile) =>
      !file.readOnly && !file.space && !browseOnlyEntry(this.link.platform, true, file))
  }

  private movable(items: DriveFile[], path: DriveFile[] = this.stack): boolean {
    return this.drive && !!items.length && !this.readOnly(path) && !items.some((item: DriveFile) =>
      item.readOnly || item.space || (this.link.platform === 'lanzou' && item.folder))
  }

  private canCopy(): boolean {
    if (!this.drive) return !!this.session && !this.fastShare() && nativeManagement(this.link.platform) &&
      (this.downloadable() || this.link.platform === 'ilanzou' || this.items.some((row: DriveFile) => !!row.download))
    if (!this.account || !this.downloadable() || !AccountStore.ownerId(this.link.platform)) return false
    if (this.readOnly()) return !!this.listingCurrent?.() && familyCopyPath(this.link.platform, this.stack) &&
      (this.link.platform === 'c139' || AccountStore.canRelogin(this.link.platform, AccountStore.ownerId(this.link.platform)))
    return !this.parent().startsWith('@')
  }

  private selectedCopyable(): boolean {
    if (!this.chosen.length || this.chosen.length > MAX_COPY_SELECTION || !this.canCopy()) return false
    const entries = this.selected()
    return entries.length === this.chosen.length && entries.every((file: DriveFile) =>
        this.drive ? copySelection(file, this.link.platform, this.stack) : shareCopySelection(file, this.link.platform))
  }

  private beginAccounts(): void {
    if (this.mode || this.disposed || this.busy || this.pending || this.scanning || this.web ||
      this.picking || this.searching || !this.nativeDrive()) return
    this.accountRound++
    this.afterAccounts = ''
    this.presentSheet('账号')
  }

  private changeAccount(platform: string, status: Presence): void {
    if (this.disposed || this.link.platform !== platform || this.mode !== '账号') return
    this.onPresence(platform, status)
    // Revoke the old directory while the picker still covers it. Never take
    // a breadcrumb, selection or search result to another account.
    this.driveRead++
    this.listingCurrent = () => false
    this.session?.cancel()
    this.session = undefined
    this.account?.close()
    this.account = undefined
    this.clearFavorites()
    this.clearSelection()
    this.terms.clear()
    this.stopSearch()
    this.history.clear()
    this.sharedTarget = ''
    this.personalTarget = ''
    this.favoriteValid = undefined
    this.favoriteMatches = undefined
    this.favoriteLogin = undefined
    this.revisitingFavorite = false
    this.temporaryId = ''
    this.uploadId = ''
    this.stack = []
    this.items = []
    this.error = ''
    this.info = ''
    this.highlight = ''
    this.scrollOffset = 0
    this.folderStamp++
    this.afterAccounts = status === Presence.Off ? 'logout' : 'switch'
  }

  private chooseAccount(round: number, add: boolean, id: string = ''): void {
    if (this.disposed || round !== this.accountRound || !this.sheetVisible || this.mode !== '账号') return
    if (add) this.afterAccounts = 'add'
    this.reloginId = id
    this.closeSheet()
  }

  private finishAccounts(): void {
    const action = this.afterAccounts
    this.afterAccounts = ''
    if (this.disposed || !action) return
    if (action === 'add') {
      if (this.drive) this.enterDrive(true)
      else this.beginLogin([], undefined, [], [], { owner: this.reloginId, root: true })
      return
    }
    this.reloginId = ''
    this.terms.bind(AccountStore.watching(this.link.platform))
    if (!this.drive) this.load([], action === 'switch')
    else if (action === 'logout') this.onClose()
    else this.enterDrive()
  }

  private presentSheet(page: string): void {
    if (page === '复制到') this.copyCurrent = this.listingCurrent ?? (() => false)
    this.largeSheet = page === '目标' || (page === '收藏' && !this.target)
    this.mode = page
    this.sheetVisible = true
  }

  private closeSheet(): void {
    if (this.shareJob) {
      this.shareJob.stop()
      this.shareJob = undefined
      this.pending = false
    }
    this.restoring?.cancel()
    this.restoring = undefined
    this.manualDestination?.close()
    this.manualDestination = undefined
    this.restoreGroups = []
    this.destinationValid = undefined
    if (this.destinationOwner !== this.account) this.destinationOwner?.close()
    this.destinationOwner = undefined
    this.destinationBack = undefined
    this.sheetVisible = false
  }

  private finishSheet(): void {
    const accounts = this.mode === '账号'
    const expired = this.shareReport?.expired && this.shareCurrent?.() ? this.account : undefined
    this.closeSheet()
    this.mode = ''
    this.changeShareCode = false
    this.shareTitle = ''
    this.shareAlternative = false
    this.issuedShare = ''
    this.separateShares = false
    this.shareReport = undefined
    this.copyingShares = false
    this.shareCurrent = undefined
    this.text = ''
    this.target = undefined
    this.copyPaths = []
    this.copyCurrent = () => false
    this.targets = []
    if (accounts) this.finishAccounts()
    if (expired) this.expired(expired)
  }

  private webEdit(owner: Personal, destination: DriveFile[] = []): WebEdit | undefined {
    if (this.link.platform !== 'lanzou' && !(this.link.platform === 'ctfile' && destination.length)) return undefined
    const stamp = this.folderStamp
    const listing = this.listingCurrent
    const current = (): boolean => !this.disposed && !this.web && this.drive && this.account === owner &&
      this.folderStamp === stamp && this.listingCurrent === listing && listing?.() === true
    return { source: this.stack.slice(), destination: destination.slice(), submitted: 0, confirmed: 0, current }
  }

  // A background refresh can replace rows while a confirmation dialog
  // is open. Only a complete, still-writable selection can be submitted.
  private async checkedWrite<T>(owner: Personal, items: DriveFile[],
    send: (writer: Personal, rows: DriveFile[]) => Promise<T>): Promise<T> {
    const platform = this.link.platform
    const changed = '文件或目录已变化，请刷新后重新选择'
    const parent = this.parent()
    const path = this.stack.slice()
    const stamp = this.folderStamp
    const signed = this.listingCurrent
    const listing = this.items
    const mode = this.mode
    const valid = (): boolean => !this.disposed && !this.web && this.drive && this.account === owner &&
      this.mode === mode && this.folderStamp === stamp && this.parent() === parent && this.items === listing &&
      this.listingCurrent === signed && signed?.() === true
    if (!valid() || this.writeReader || !items.length || this.readOnly()) throw new Error(changed)
    const placed = platform === 'weiyun' || platform === 'pan123'
    const selected = items.map((file: DriveFile): DriveFile => {
      const row = this.liveFile(file)
      if (!row || row.space || row.readOnly || (placed && row.listedParent !== parent)) throw new Error(changed)
      return row
    })
    if (!placed && platform !== 'wopan') return send(owner, selected)

    // Re-issue listing-bound metadata on the same isolated reader that
    // submits the action. Destination and search reads never supply it.
    const writer = owner.forkReader()
    this.writeReader = writer
    try {
      const group: DirectoryGroup = { parent, path, files: selected, relative: '' }
      const checked = await refreshSearchGroup(platform, group, true, (id: string) => writer.list(id), valid, true, changed)
      if (!valid() || checked.parent !== parent || checked.files.length !== items.length) {
        throw new Error(changed)
      }
      return await send(writer, checked.files)
    } finally {
      if (this.writeReader === writer) this.writeReader = undefined
      writer.close()
    }
  }

  private stopEdit(): void {
    const edit = this.editingWeb
    if (!edit || !this.pending || this.disposed || edit.cancelled) return
    // The provider still checks receipts for writes already dispatched.
    edit.cancelled = true
    this.editStopping = true
  }

  private async mutate(operation: () => Promise<void>, success: string, edit?: WebEdit): Promise<void> {
    if (this.pending || this.disposed || edit?.consumed) return
    if (edit && !edit.current()) {
      if (this.mode === '目标') this.closeSheet()
      this.toast('账号或目录已变更，请重新选择')
      return
    }
    this.pending = true
    touchFeedback()
    try {
      if (edit) {
        this.editingWeb = edit
        this.editDone = 0
        this.editCount = 0
        this.editStopping = false
        this.destinationBack = undefined
        this.presentSheet(this.mode === '目标' ? '移动文件' : '删除文件')
        edit.progress = (confirmed: number, total: number): void => {
          if (!this.disposed && this.editingWeb === edit) {
            this.editDone = confirmed
            this.editCount = total
          }
        }
      }
      // Do not restore a cached parent after a move, rename, or delete.
      if (this.searchOrigin) this.stopSearch()
      this.history.clear()
      await operation()
      if (this.disposed) return
      this.closeSheet()
      this.clearSelection()
      this.toast(edit ? success + ' ' + edit.confirmed + ' 项' : success)
    } catch (err) {
      // A failed response may follow a completed move. Retire this confirmation.
      if (edit || this.mode === '目标') this.closeSheet()
      if (!edit) { this.failure(err as Error); return }
      if (this.disposed) return
      this.clearSelection()
      const error = err as Error
      if (edit.submitted) {
        this.toast('已提交 ' + edit.submitted + ' 项，已确认 ' + edit.confirmed +
          (edit.cancelled && edit.submitted === edit.confirmed ? ' 项，其余已停止' : ' 项，请核对结果'))
      } else if (!edit.current()) {
        this.toast('账号或目录已变更，请重新选择')
        return
      }
      if (!edit.current()) return
      if (!edit.submitted || DriveLogin.expired(error)) this.failure(error)
      if (DriveLogin.expired(error)) return
    } finally {
      if (edit) {
        this.editingWeb = undefined
        edit.progress = undefined
      }
      this.pending = false
    }
    if (this.drive && this.account && !this.disposed) await this.loadDrive(this.stack)
  }

  private scheduleRefresh(parent: string): void {
    if (this.uploadRefresh >= 0) clearTimeout(this.uploadRefresh)
    const owner = this.account
    this.uploadRefresh = setTimeout(() => {
      this.uploadRefresh = -1
      if (!owner || this.account !== owner || this.parent() !== parent || this.disposed || !this.drive || this.web) return
      if (this.pending || this.scanning || this.busy || this.picking || this.mode || this.searching) {
        this.scheduleRefresh(parent)
        return
      }
      this.loadDrive(this.stack, true)
    }, 800)
  }

  private canUpload(): boolean {
    return this.drive && !!this.account && !this.readOnly() && !this.error && UploadQueue.supports(this.link.platform) &&
      !this.items.some((file: DriveFile) => file.space) && (this.link.platform !== 'ctfile' || !!this.account.uploadSpace())
  }

  private async upload(folder: boolean = false): Promise<void> {
    const owner = this.account
    if (!owner || this.pending || this.busy || this.disposed || this.scanning ||
      this.picking || this.mode || this.web || !this.canUpload()) return
    this.pending = true
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const count = await UploadQueue.pick(context, this.link.platform, this.parent(), folder, owner.uploadSpace(this.stack[this.stack.length - 1]), this.stack.slice())
      if (count && !this.disposed && this.account === owner) {
        this.toast('已加入 ' + count + ' 项上传任务')
        touchFeedback()
      }
    } catch (err) {
      if (this.account === owner && !this.disposed) this.failure(err as Error)
    } finally { this.pending = false }
  }

  private nameItem(item?: DriveFile): void {
    const owner = this.account
    if (!owner || this.pending || this.readOnly() || item?.readOnly || item?.space || this.items.some((f: DriveFile) => f.space)) return
    const parent = this.parent()
    const stamp = this.folderStamp
    this.naming = new CustomDialogController({
      builder: NameDialog({ original: item?.name ?? '', folder: item?.folder ?? true,
        existing: this.items.map((entry: DriveFile) => entry.name),
        commit: (name: string) => {
          if (this.account !== owner || stamp !== this.folderStamp || parent !== this.parent()) return
          const grant = this.stack[this.stack.length - 1]?.grant
          if (item) {
            this.mutate(() => this.checkedWrite<void>(owner, [item], (writer: Personal, rows: DriveFile[]) =>
              writer.writeName(parent, name, rows[0], grant)), '已重命名')
          } else this.mutate(() => owner.writeName(parent, name, undefined, grant), '已新建文件夹')
        } }),
      alignment: DialogAlignment.Center
    })
    this.naming.open()
  }

  private remove(items: DriveFile[]): void {
    const owner = this.account
    if (!owner || !items.length || this.pending) return
    if (items.length > 100) { this.toast('每次最多选择 100 项'); return }
    const edit = this.webEdit(owner)
    const stamp = this.folderStamp
    const parent = this.parent()
    let confirmed = false
    this.getUIContext().showAlertDialog({
      title: items.length === 1 ? '删除“' + items[0].name + '”？' : '删除所选的 ' + items.length + ' 项？',
      message: items.some((f: DriveFile) => f.folder) ? '将从网盘删除所选项目及文件夹内的全部内容。' : '将从网盘删除所选文件。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', fontColor: $r('app.color.danger'), action: () => {
        if (confirmed || owner !== this.account || this.folderStamp !== stamp || this.parent() !== parent) return
        confirmed = true
        this.mutate(() => this.checkedWrite<void>(owner, items, (writer: Personal, rows: DriveFile[]) =>
          writer.remove(rows, edit)), '已删除', edit)
      } }
    })
  }

  private async destination(items: DriveFile[], afterLogin: boolean = false, groups: DirectoryGroup[] = []): Promise<void> {
    if (this.pending || this.disposed || this.mode || this.web || !items.length || (!this.account && !this.session)) return
    if (items.length > 100) { this.toast('每次最多选择 100 项'); return }
    const current = AccountStore.watching(this.link.platform)
    let owner = this.account
    if (!this.drive) {
      if (!this.canShare()) return
      if (groups.length) {
        try {
          const files = restoreFiles(groups)
          if (groups.length < 2 || files.length !== items.length || files.some((f: DriveFile, i: number) => f !== items[i])) {
            throw new Error('所选文件已变化，请重新选择')
          }
        } catch (err) { this.failure(err as Error); return }
      } else if (!restorableHit(this.stack, items)) { this.toast('所选项目不允许转存'); return }
      const session = this.session
      this.pending = true
      try {
        owner = await DriveLogin.open(this.link.platform)
        if (this.disposed || !current() || this.session !== session || this.web) { owner?.close(); return }
        if (!owner) {
          if (afterLogin) this.toast('未能确认登录状态，请重新打开分享')
          else this.requestLogin([], undefined, false, items, groups)
          return
        }
      } catch (err) {
        if (!this.disposed) this.failure(err as Error)
        return
      } finally { this.pending = false }
    }
    if (!owner) return
    this.targets = items.slice()
    this.restoreGroups = groups.slice()
    // The sheet owns its targets. Cancelling must not change the list's selection mode.
    if (!this.picking) touchFeedback()
    this.destinationOwner = owner
    this.destinationValid = current
    if (!this.drive) this.manualDestination = new ManualDestination(this.link.platform, owner, current)
    this.presentSheet('目标')
  }

  private openSavedPackage(owner: Personal, path: DriveFile[], rows: DriveFile[]): void {
    // Keep the authenticated sheet owner and the exact listing used to
    // confirm the save. A second request could observe a different account.
    this.session?.cancel()
    this.session = undefined
    this.account = owner
    this.listingCurrent = AccountStore.watching(this.link.platform)
    this.accountPage = true
    this.drive = true
    this.driveRead++
    this.setDirection(1)
    this.folderStamp++
    this.scrollOffset = 0
    this.stack = path
    this.items = rows
    this.info = this.accountInfo(owner)
    this.bindFavorites()
    this.onPresence(this.link.platform, Presence.Active)
    this.capacity(owner)
  }

  private async submitDestination(parent: string, directory?: DriveFile, path: DriveFile[] = []): Promise<void> {
    const manual = this.manualDestination
    const owner = manual?.owner ?? this.destinationOwner
    const session = this.session
    const items = this.targets
    const valid = this.destinationValid
    if (!owner || !valid || this.pending || !this.sheetVisible || this.mode !== '目标') return
    if (!valid() || (manual && !manual.current(owner))) { this.closeSheet(); this.toast('账号已变更，请重新选择'); return }
    if (this.drive && owner === this.account) {
      const edit = this.webEdit(owner, path)
      await this.mutate(() => this.checkedWrite<void>(owner, items, (writer: Personal, rows: DriveFile[]) =>
        writer.move(rows, parent, directory?.grant, edit)), '已移动', edit)
    } else if (!this.drive && session && manual) {
      const task = new ShareRestore()
      const binding = manual.binding
      const groups = this.restoreGroups
      let source = this.fastShare() ? session.fork() : new ShareSession(this.link, binding)
      const current = (): boolean => !this.disposed && this.session === session && this.manualDestination === manual &&
        this.restoring === source && valid() && manual.current(owner)
      this.restoring = source
      this.pending = true
      touchFeedback()
      try {
        await manual.verify(owner)
        if (groups.length) {
          let used = false
          await task.runGroups(this.link.platform, (): ShareSession => {
            if (used) {
              source.cancel()
              source = new ShareSession(this.link, binding)
              this.restoring = source
            }
            used = true
            return source
          }, owner, groups, parent, directory, current)
        } else await task.run(this.link.platform, source, owner, items, this.stack.slice(), parent, directory, current)
        if (!current()) return
        this.history.clear()
        const chosen = (path.length ? path[path.length - 1].id === parent : parent === '0')
        if (chosen) await manual.remember(owner, path)
        if (!current()) return
        if (!binding && this.fastShare() && task.confirmedRows && chosen) {
          this.openSavedPackage(owner, path, task.confirmedRows)
        }
        this.closeSheet()
        this.clearSelection()
        this.toast(groups.length ? task.report(items.length) : '已转存')
      } catch (err) {
        if (this.disposed) return
        const error = err as Error
        const expired = DriveLogin.expired(error)
        if (task.submitted || expired || !valid() || !manual.current(owner)) this.closeSheet()
        if (task.submitted) {
          this.clearSelection()
          if (groups.length) this.toast(task.report(items.length))
          else this.toast(this.fastShare() ? safeFastMessage(error.message ?? '') : '转存结果未确认，请先刷新目标目录核对')
        } else if (!expired) this.failure(error)
        if (expired && valid()) {
          if (binding) this.toast('目标账号已过期，请在账号管理中重新登录')
          else this.requestLogin([], undefined, true)
        }
      } finally {
        source.cancel()
        if (this.restoring === source) this.restoring = undefined
        this.pending = false
      }
    }
  }

  private shareReady(): boolean {
    const platform = this.link.platform
    if (!this.targets.length || this.targets.length > BATCH_SHARE_LIMIT ||
      (!this.separateShares && this.targets.length > shareLimit(platform))) return false
    if (this.changeShareCode) return platform === 'lanzou' && /^[A-Za-z0-9]{2,12}$/.test(this.text)
    if (platform === 'ctfile' || platform === 'lanzou') return this.text === ''
    return sharePeriods(platform).includes(this.days) && (shareChoice(platform, this.shareAlternative) !== 'private' ||
      shareCodeValid(platform, this.text))
  }

  private async sendShare(): Promise<void> {
    const account = this.account
    if (!account || !this.sheetVisible || this.mode !== '分享' || !this.drive || !this.canShare() || this.pending || this.disposed) return
    if (this.shareReport || this.shareJob) return
    const platform = this.link.platform
    const singleLink = platform === 'lanzou' || platform === 'ctfile'
    if (this.listingCurrent && !this.listingCurrent()) {
      this.closeSheet()
      this.toast('账号已变更，请重新打开网盘')
      return
    }
    if (!this.issuedShare && !this.shareReady()) return
    if (this.separateShares) {
      if (!this.issuedShare) await this.startIndividual(account)
      return
    }
    if (singleLink && this.targets.length !== 1) return
    const signed = AccountStore.watching(platform)
    const active = (): boolean => !this.disposed && this.account === account && this.sheetVisible && this.mode === '分享'
    this.pending = true
    touchFeedback()
    try {
      // A clipboard failure must not submit another write. Keep the verified
      // result in this sheet only, until the user copies it or dismisses it.
      let link = this.issuedShare
      if (!link) {
        const title = shareName(this.targets, platform === 'ctfile' ? '' : this.shareTitle)
        const access = shareChoice(platform, this.shareAlternative)
        const pass = this.text
        const days = this.days
        const change = this.changeShareCode
        const receipt = await this.checkedWrite<string>(account, this.targets, (writer: Personal, rows: DriveFile[]) =>
          singleLink ? writer.shareLink(this.parent(), rows[0], pass, change) :
            writer.shareBatch(rows, access === 'private' ? pass : '', days, { access, title }))
        link = shareText(title, receipt)
      }
      if (!active()) return
      if (!signed()) {
        this.closeSheet()
        this.toast('账号已变更，请在原账号核对分享')
        return
      }
      let copied = false
      try { copied = await this.onCopy(link) } catch {}
      if (!active()) return
      if (copied || !signed()) {
        this.closeSheet()
        this.clearSelection()
      } else this.issuedShare = link
    } catch (err) {
      if (!active()) return
      const error = err as Error
      // A timeout can follow a successful write. Retire the confirmation.
      this.closeSheet()
      this.failure(error)
    } finally { this.pending = false }
  }

  private async startIndividual(account: Personal): Promise<void> {
    const platform = this.link.platform
    const parent = this.parent()
    const signed = AccountStore.watching(platform)
    const listing = this.listingCurrent
    const current = (): boolean => !this.disposed && !this.web && this.account === account &&
      this.link.platform === platform && this.parent() === parent && signed() && !!listing?.()
    if (!current()) { this.closeSheet(); return }
    const job = new BatchShare()
    this.shareJob = job
    this.shareCurrent = current
    this.pending = true
    touchFeedback()
    try {
      const access = shareChoice(platform, this.shareAlternative)
      await job.run(account, { platform, parent, files: this.targets.slice(), access, changePassword: this.changeShareCode,
        pass: access === 'private' ? this.text : '', days: this.days },
        () => this.shareJob === job && this.sheetVisible && current(),
        (report: BatchShareReport) => { this.shareReport = report })
    } finally {
      if (this.shareJob === job) {
        this.shareJob = undefined
        if (!current()) {
          this.closeSheet()
          if (!this.disposed) this.toast('账号已变更，请在原账号核对分享')
        }
        this.pending = false
      }
    }
  }

  private stopIndividual(): void {
    const job = this.shareJob
    if (!job || !this.shareReport?.running) return
    this.shareJob = undefined
    this.shareReport = job.stop()
    if (!this.shareCurrent?.()) this.closeSheet()
    this.pending = false
  }

  private async copyIndividual(index: number = -1): Promise<void> {
    const report = this.shareReport
    const current = this.shareCurrent
    if (!report || this.copyingShares || this.disposed || !this.sheetVisible || this.mode !== '分享') return
    if (!current || !current()) { this.closeSheet(); return }
    const links = batchShareText(report, index)
    if (!links) return
    this.copyingShares = true
    try {
      await this.onCopy(links)
    } catch {
      if (!this.disposed && this.shareCurrent === current) this.toast('复制失败，请重试')
    } finally {
      if (this.shareCurrent === current) {
        if (!current()) this.closeSheet()
        this.copyingShares = false
      }
    }
  }

  private mediaFolder(file: DriveFile, authenticated: boolean): FolderPlaylist | undefined {
    const platform = this.link.platform
    if (kind(file.name) !== 'media' || !nativeManagement(platform)) return undefined
    // Use the full sorted folder even when the selected file came from search.
    // A neighboring item needs its own renewable identity, not the playing URL.
    const public123 = !this.drive && platform === 'pan123'
    const listing = this.session
    if (public123 && (authenticated || this.account || !listing || listing.usesAccount())) return undefined
    const owner = this.drive || authenticated ? AccountStore.ownerId(platform) : ''
    const viewer = public123 ? AccountStore.ownerId(platform) : ''
    const authorize = (entry: DriveFile): MediaRefresh | undefined => {
      // A personal login does not authorize a public 123 item. Require the
      // original listing's receipt before binding a separate guest resolver.
      if (public123 && listing) {
        try { listing.publicDownload(entry) } catch { return undefined }
      }
      return downloadRefresh(this.link, entry, this.stack, this.drive, authenticated, owner, viewer, true)
    }
    return folderPlaylist(this.visible, file, this.downloadable(), authorize, true)
  }

  private async preview(file: DriveFile, afterLogin: boolean = false, opening?: MediaOpening): Promise<void> {
    if (this.pending || this.disposed || file.folder || file.downloadBlocked || this.web) return
    if (this.listingCurrent && !this.listingCurrent()) {
      this.toast('账号已变更，请重新打开网盘')
      return
    }
    const drive = this.account
    const active = AccountStore.watching(this.link.platform)
    const listing = this.session
    const entries = this.visible
    const path = this.stack
    const stamp = this.folderStamp
    const action: PreviewOrigin = {
      link: this.link, first: file, rows: entries, owner: '',
      valid: (): boolean => !this.disposed && !this.web && active() && this.session === listing &&
        this.account === drive && this.visible === entries && this.stack === path && this.folderStamp === stamp,
      download: (row: DriveFile, receipt?: DocumentReceipt): Promise<boolean> =>
        this.downloadBatch([row], afterLogin, [], false, receipt),
      added: (): void => { touchFeedback(); this.toast('已加入下载列表') }
    }
    if (!opening && this.onPrepareMedia) {
      this.onPrepareMedia(file.name, kind(file.name) === 'preview', async (attempt: MediaOpening) => {
        if (!attempt.current()) return
        if (!action.valid()) {
          attempt.dismiss()
          return
        }
        await this.preview(file, afterLogin, attempt)
      })
      return
    }
    let document: DocumentReceipt | undefined = undefined
    if (kind(file.name) === 'preview') {
      const last = this.openedDocuments.get(file)
      if (last && last.stamp === stamp && (last.receipt.pending || last.receipt.read?.())) document = last.receipt
      if (!document && drive) {
        document = Queue.document(this.link.platform, AccountStore.downloadId(this.link.platform), { file, path })
      }
      if (!document) document = last && last.stamp === stamp && !last.receipt.read ? last.receipt : {}
      this.openedDocuments.set(file, { stamp, receipt: document })
      const prior = document.read?.()
      const large = file.exactBytes !== false && file.bytes > INLINE_DOCUMENT_LIMIT && !textDocumentName(file.name)
      // A large document needs only its size until the user asks to
      // download. Do not issue a link or create a temporary copy yet.
      if (prior?.state === 'ready' || document.pending || large || (prior && !drive)) {
        this.onMedia('', file.name, true, {}, prior?.total || file.bytes, active,
          undefined, undefined, undefined, prior || document.pending ? undefined : previewDownload(action), document)
        return
      }
    }
    const session = this.session?.fork() ?? new ShareSession(this.link)
    this.reader = session
    this.pending = true
    if (opening) opening.cancel = (): void => {
      if (this.reader !== session) return
      this.previous(false)
      // A search hands its isolated reader to the result only after all
      // ancestors match. Back while resolving its ticket retires that visit.
      if (this.searching && this.searchOrigin && this.account === drive && this.session === listing) this.finishVisit(true)
    }
    let issued: ShareTicket | undefined
    let handedOff = false
    let login = false
    let expired = false
    try {
      const valid = (): boolean => this.reader === session && action.valid() && (!opening || opening.current())
      const route = !drive && temporaryDownload(this.link.platform) ?
        new ShareDownload(this.link, Queue.options(), session, valid) : undefined
      this.previewShare = route
      const current = drive ? file : route ? (await route.select([file], this.stack.slice(), afterLogin))[0] :
        (await session.prepareDownload(this.stack.length ? this.parent() : '', [file], afterLogin, this.stack.slice()))[0]
      if (!current || !valid()) return
      // Baidu may perform several requests. Back must abort this attempt
      // without closing the directory account used by the next tap.
      const baidu = !!drive && this.link.platform === 'baidu'
      if (drive && baidu) this.previewDrive = drive.forkReader()
      if (route) issued = await route.ticket(current, this.stack.slice(), true)
      const source = issued ? issued.source : await originalFile(this.link.platform, current, session,
        this.previewDrive ?? drive, baidu && kind(current.name) === 'media')
      if (!valid()) return
      const playback = issued && kind(file.name) === 'media' ?
        sharePlayback(this.link, this.stack, this.visible, file, issued, Queue.options()) : undefined
      const authenticated = issued ? !!issued.owner : session.usesAccount()
      const folder = playback?.folder ?? (issued?.lease ? undefined : this.mediaFolder(file, authenticated))
      const renew = folder?.episode(folder.initial)?.refresh ??
        issued?.refresh ?? (issued?.lease ? undefined : mediaRefresh(this.link, current, this.stack, drive, authenticated, active))
      const playable = kind(file.name) === 'media' ? withCloudProgress(folder, this.link, this.stack, this.visible,
        file, !!drive, authenticated, session.shareId) : folder
      action.folder = playable
      action.player = playback
      action.owner = issued?.owner ?? ''
      action.lease = issued?.lease
      const original = previewDownload(action)
      this.onMedia(source.url, file.name, kind(file.name) === 'preview', source.headers,
        source.bytes ?? (current.exactBytes === false ? 0 : current.bytes), active, renew, playable,
        playback?.release ?? issued?.lease?.release, original, document)
      handedOff = true
    } catch (err) {
      if (this.reader === session && action.valid() && (!opening || opening.current())) {
        login = !drive && session.loginRequired && !afterLogin
        expired = DriveLogin.expired(err as Error)
        if (login || (drive && expired)) opening?.dismiss()
        if (!login) {
          if (opening && !(drive && expired)) {
            opening.problem = '无法打开文件，请检查网络或登录状态后重试'
          } else this.failure(err as Error)
        }
      }
    } finally {
      session.cancel()
      if (!handedOff) issued?.lease?.release()
      if (this.reader === session) {
        const sent = this.previewShare?.hasSubmitted() === true
        this.reader = undefined
        this.previewShare?.close()
        this.previewShare = undefined
        this.previewDrive?.close()
        this.previewDrive = undefined
        this.pending = false
        if (!handedOff && opening?.current() && !action.valid()) opening.dismiss()
        if (login && action.valid()) {
          const visible = !opening || !this.whenVisible || await this.whenVisible()
          if (visible && action.valid() && !this.pending && !this.scanning && !this.busy) {
            if (sent) this.toast('已提交转存，请在登录后核对网盘目录')
            this.requestLogin([], sent ? undefined : file, expired)
          }
        }
      }
    }
  }

  private canUcShare(): boolean {
    return this.link.platform === 'uc' && !this.drive && !!this.session && Queue.options().temporaryShares &&
      !this.stack.some((dir: DriveFile) => dir.restoreBlocked || dir.downloadBlocked || dir.readOnly || dir.space)
  }

  private confirmUc(title: string, message: string, accept: string): Promise<boolean> {
    return new Promise<boolean>((resolve) => {
      const finish = (accepted: boolean): void => {
        if (this.dismissUc !== cancel) return
        this.dismissUc = undefined
        resolve(accepted)
      }
      const cancel = (): void => finish(false)
      this.dismissUc = cancel
      this.getUIContext().showAlertDialog({
        title, message, cancel,
        onWillDismiss: (action: DismissDialogAction) => { cancel(); action.dismiss() },
        primaryButton: { value: '取消', action: cancel },
        secondaryButton: { value: accept, action: () => finish(true) }
      })
    })
  }

  private async downloadUc(video: UcPlayable, shared?: DriveFile): Promise<void> {
    const account = this.account
    const parent = this.session
    if (this.link.platform !== 'uc' || this.readOnly() || this.busy || this.web || this.mode || this.pending ||
      this.scanning || this.disposed || (shared ? !this.canUcShare() || shared.restoreBlocked : !account || !this.drive)) return
    if (this.listingCurrent && !this.listingCurrent()) { this.toast('账号已变更，请重新打开网盘'); return }
    const signed = AccountStore.ownerId('uc')
    if (shared && (!signed || AccountStore.expired('uc'))) {
      this.requestLogin([], undefined, AccountStore.expired('uc'))
      return
    }
    const job = new FolderJob()
    const stamp = this.folderStamp
    const watching = AccountStore.watching('uc')
    const valid = (): boolean => this.job === job && !this.disposed && !this.web && this.account === account &&
      this.link.platform === 'uc' && this.folderStamp === stamp && this.session === parent && watching() &&
      (!shared || (Queue.options().temporaryShares && !this.drive && !AccountStore.expired('uc') &&
        AccountStore.ownerId('uc') === signed && AccountStore.downloadId('uc') === signed))
    this.job = job
    this.scanning = true
    let lease: TemporaryLease | undefined
    let login = false
    let expired = false
    try {
      let reader: Personal | undefined
      if (shared && parent) {
        const path = this.stack.slice()
        if (!await this.confirmUc('查看可播放版本？', shared.name +
          '\n\n先将原件临时转存到当前 UC 网盘，再选择画质。取消、下载完成或移除任务后会尝试清理副本。', '临时转存') || !valid()) return
        const file = this.liveFile(shared)
        if (!file || file.restoreBlocked || !ucVideo(file) || !this.canUcShare()) throw new Error('分享已变化，请重新选择')
        // Only this explicitly approved action requires a private UC file ID.
        // Never mutate the user's guest-first setting for ordinary downloads.
        const options = new Options()
        options.ucGuest = false
        options.temporaryShares = true
        const session = parent.fork()
        this.scanSession = session
        const route = new ShareDownload(this.link, options, session, valid)
        this.scanShare = route
        await route.select([file], path, true)
        if (!valid()) return
        const issued = await route.ticket(file, path, false)
        lease = issued.lease
        if (!valid()) return
        video = video.temporary(issued, signed)
        reader = await DriveLogin.open('uc')
        if (!valid()) { reader?.close(); return }
      } else reader = account?.forkReader()
      if (!reader) throw new Error('请先登录网盘')
      this.scanDrive = reader
      const quality = await video.quality(reader)
      if (!valid()) return
      if (!await this.confirmUc('下载可播放版本', video.name(quality) + '\n' + displaySize(quality.size) +
        '\n\n这是 UC 提供的转码视频，画质可能低于原文件。', '下载' + ucLabel(quality) + '版本') || !valid()) return
      const owner = await AccountStore.downloadOwner('uc')
      if (!owner || !valid() || (shared && owner !== signed)) return
      const source = await video.confirmed(reader, quality, valid)
      if (!valid()) return
      await Queue.add(source.url, video.name(quality), source.headers, undefined,
        source.bytes, 'uc', owner, valid, video.refresh(owner, quality), false, lease?.id ?? '')
      if (!valid()) return
      touchFeedback()
      this.clearSelection()
      this.toast('已加入下载列表')
    } catch (err) {
      if (!valid()) return
      const error = err as Error
      expired = DriveLogin.expired(error)
      login = !!shared && (expired || !!this.scanSession?.loginRequired || error.message === '请先登录网盘')
      if (shared && !lease && this.scanShare?.hasSubmitted()) this.toast('已提交临时转存，请先核对网盘目录')
      else if (!login) this.failure(error)
    } finally {
      // Queue.add saves the lease ID before returning. A cancelled handoff
      // must settle first, even if the view has already stopped this job.
      lease?.release()
      this.finishScan(job)
    }
    if (login && !this.disposed && this.session === parent && watching()) this.requestLogin([], undefined, expired)
  }

  private async copyDownload(file: DriveFile): Promise<void> {
    const owner = this.account
    const parent = this.session
    const platform = this.link.platform
    if (this.busy || this.web || this.disposed || this.pending || this.scanning ||
      this.drive !== !!owner || (!owner && !parent) || !canCopyDownload(platform, !!owner, file)) return
    const current = this.liveFile(file)
    if (!current || !this.listingCurrent?.()) { this.toast('请刷新目录后重试'); return }
    const job = new FolderJob()
    const stamp = this.folderStamp
    const valid = (): boolean => this.job === job && !this.disposed && !this.web && stamp === this.folderStamp &&
      this.account === owner && this.session === parent && this.listingCurrent?.() === true
    this.job = job
    this.scanning = true
    try {
      const session = parent?.fork() ?? new ShareSession(this.link)
      this.scanSession = session
      this.scanDrive = owner?.forkReader()
      const address = await copyableOriginal(platform, current, this.stack.slice(), session, this.scanDrive, valid)
      if (valid()) await this.onCopy(address, true)
    } catch (err) {
      if (valid()) {
        if (owner && DriveLogin.expired(err as Error)) this.failure(err as Error)
        else if (this.scanSession?.loginRequired && this.nativeDrive()) this.requestLogin([], undefined, DriveLogin.expired(err as Error))
        else this.toast('该网盘未提供可单独使用的下载链接')
      }
    } finally {
      this.finishScan(job)
    }
  }

  private copyNames(items: DriveFile[]): void {
    this.onCopy(items.map((f: DriveFile) => f.name).join('\n'))
  }

  private action(name: string, items: DriveFile[]): void {
    if (!items.length || this.pending || this.scanning || this.disposed || this.mode) return
    const item = items[0]
    if (item.space && !['打开', '详情', '复制名称', '原网页'].includes(name)) return
    if ((this.readOnly() || items.some((file: DriveFile) => file.readOnly)) &&
      (['移动', '转存', '重命名', '删除', '分享'].includes(name) || name === '复制到' &&
        (!this.drive || !familyCopyPath(this.link.platform, this.stack)))) return
    if (name === '打开') {
      if (this.picking) this.toggleItem(fileKey(item))
      else if (item.folder) this.load(this.stack.concat([item]))
      else if (item.downloadBlocked) this.toast('网盘不允许下载此文件')
      else if (this.downloadable() || item.download) {
        if (kind(item.name) !== 'file') this.preview(item)
        else this.downloadBatch([item])
      } else if (!this.drive) this.showWeb()
      else this.action('详情', items)
    } else if (name === '多选') this.beginSelection(items)
    else if (name === '收藏') this.showFavorites(item)
    else if (name === '取消收藏') {
      const saved = this.shelf?.find(this.savedFiles, this.stack, item)
      if (saved) this.updateFavorite({ kind: 'remove', id: saved.id })
    } else if (name === '复制到') {
      if (!this.canCopy() || !items.every((file: DriveFile) =>
        this.drive ? copySelection(file, this.link.platform, this.stack) : shareCopySelection(file, this.link.platform))) return
      if (this.listingCurrent && !this.listingCurrent()) { this.toast('账号已变更，请重新打开'); return }
      if (items.length > MAX_COPY_SELECTION) { this.toast('一次最多复制 ' + MAX_COPY_SELECTION + ' 项'); return }
      this.targets = items
      this.copyPaths = this.drive && familyCopyPath(this.link.platform, this.stack) ?
        items.map(() => this.stack.slice()) : []
      this.presentSheet(name)
    } else if (name === '移动' || name === '转存') this.destination(items)
    else if (name === '下载') this.downloadBatch(items)
    else if (name === '下载到…') this.downloadBatch(items, false, [], true)
    else if (name === '复制下载链接' && items.length === 1) this.copyDownload(item)
    else if (name === '下载可播放版本') {
      if (this.link.platform !== 'uc' || items.length !== 1 || !ucVideo(item)) return
      if (!this.drive && (!this.canUcShare() || item.restoreBlocked)) return
      try { this.downloadUc(new UcPlayable(item, this.stack), this.drive ? undefined : item) }
      catch (err) { this.failure(err as Error) }
    } else if (name === '重命名') this.nameItem(item)
    else if (name === '删除') this.remove(items)
    else if (name === '复制名称') this.copyNames(items)
    else if (name === '播放' || name === '预览') this.preview(item)
    else if (name === '原网页') this.showWeb()
    else if (name === '详情' || name === '分享') {
      if (name === '分享') {
        if (!this.drive || !this.canShare() || items.some((f: DriveFile) => f.space)) return
        if (items.length > BATCH_SHARE_LIMIT) { this.toast('一次最多分享 ' + BATCH_SHARE_LIMIT + ' 项'); return }
        this.separateShares = items.length > shareLimit(this.link.platform)
        this.shareTitle = shareName(items)
        this.shareAlternative = false
      }
      this.targets = items
      this.target = item
      this.text = name === '分享' ? this.initialCode() : ''
      this.days = 7
      this.changeShareCode = false
      this.issuedShare = ''
      this.presentSheet(name)
    }
  }

  @Builder
  private individualResults() {
    Column({ space: 12 }) {
      Text('逐项分享').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
      if (this.shareReport) {
        Text('已获取 ' + this.shareReport.entries.filter((row: BatchShareEntry) => !!row.link).length +
          ' / ' + this.targets.length + ' 个链接').fontSize(15).fontColor($r('app.color.muted')).width('100%')
        if (this.shareReport.running) {
          Progress({ value: this.shareReport.entries.length, total: this.targets.length })
            .color($r('app.color.link')).width('100%')
        } else if (this.shareReport.reason) {
          Text(this.shareReport.reason).fontSize(14).fontColor($r('app.color.muted')).width('100%')
        }
        List() {
          ForEach(this.targets, (file: DriveFile, index: number) => {
            ListItem() {
              Row({ space: 10 }) {
                Column({ space: 2 }) {
                  Text(file.name).fontSize(16).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    .fontColor($r('app.color.ink')).width('100%')
                  Text(this.shareReport?.entries[index]?.link || this.shareReport?.entries[index]?.issue ||
                    (this.shareReport?.running ? (index === this.shareReport.entries.length ? '正在处理' : '等待处理') : '未开始'))
                    .fontSize(13).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
                    .fontColor(this.shareReport?.entries[index]?.issue ? $r('app.color.warning') : $r('app.color.muted'))
                }.layoutWeight(1)
                if (this.shareReport?.entries[index]?.link) {
                  IconAction({ glyph: $r('sys.symbol.doc_text_on_doc_text'), label: '复制 ' + file.name + ' 的链接',
                    action: () => { this.copyIndividual(index) } }).enabled(!this.copyingShares)
                }
              }.height(64).width('100%').padding({ left: 12, right: 6 })
            }
          }, (_file: DriveFile, index: number) => index.toString())
        }.height(65 * Math.min(3, this.targets.length)).width('100%').borderRadius(16)
        .backgroundColor($r('app.color.surface'))
        .divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 12, endMargin: 12 })
        Row({ space: 12 }) {
          Button(this.shareReport.running ? '停止' : this.shareReport.expired ? '重新登录' : '关闭').attributeModifier(pressLight)
            .height(44).layoutWeight(1).fontColor($r('app.color.link')).backgroundColor($r('app.color.surface'))
            .onClick(() => {
              if (this.shareReport?.running) this.stopIndividual()
              else this.closeSheet()
            })
          if (this.shareReport.entries.some((row: BatchShareEntry) => !!row.link)) {
            Button('复制全部链接').attributeModifier(pressLight).height(44).layoutWeight(1)
              .enabled(!this.copyingShares).onClick(() => { this.copyIndividual() })
          }
        }.width('100%')
      }
    }.width('100%').padding({ left: 16, right: 16, top: 8, bottom: 28 })
  }

  private shareChoiceLabels(): string[] {
    if (this.link.platform === 'baidu') return ['自动生成', '自定义']
    return shareChoice(this.link.platform, true) === 'server' ? ['自定义', '网盘发码'] : ['加密', '免码']
  }

  private chooseSharePeriod(index: number): void {
    const day = sharePeriods(this.link.platform)[index]
    if (day !== undefined && !this.pending) this.days = day
  }

  private shareButtonLabel(): string {
    if (this.pending) return '正在创建'
    const link = shareChoice(this.link.platform, this.shareAlternative) === 'public' ? '免码链接' : '链接'
    return this.separateShares ? '创建 ' + this.targets.length + ' 个' + link : '创建并复制' + link
  }

  @Builder
  private driveShare() {
    Row({ space: 12 }) {
      Text('有效期').fontSize(15).fontColor($r('app.color.ink')).width(62)
      Sections({ labels: sharePeriods(this.link.platform).map((day: number) => day === 0 ? '长期' : day + ' 天'),
        selected: sharePeriods(this.link.platform).indexOf(this.days),
        choose: (index: number) => this.chooseSharePeriod(index) }).layoutWeight(1)
    }.width('100%')
    if (serverShareCode(this.link.platform)) {
      this.property('提取码', '由网盘自动生成')
    } else {
      Row({ space: 12 }) {
        Text('访问方式').fontSize(15).fontColor($r('app.color.ink')).width(62)
        Sections({ labels: this.shareChoiceLabels(), selected: this.shareAlternative ? 1 : 0,
          choose: (index: number) => {
            if (!this.pending) this.shareAlternative = index === 1
          } }).layoutWeight(1)
      }.width('100%')
      if (shareChoice(this.link.platform, this.shareAlternative) === 'private') {
        Row({ space: 12 }) {
          Text('提取码').fontSize(15).fontColor($r('app.color.ink')).width(62)
          TextInput({ text: this.text, placeholder: this.link.platform === 'pikpak' ? '4 至 10 位字母或数字' : '4 位字母或数字' })
            .maxLength(this.link.platform === 'pikpak' ? 10 : 4).layoutWeight(1).fontSize(16).textAlign(TextAlign.Center)
            .accessibilityText('提取码').inputFilter('[a-zA-Z0-9]').onChange((value: string) => { this.text = value })
        }.width('100%').constraintSize({ minHeight: 44 })
      }
    }
    Button(this.shareButtonLabel()).attributeModifier(pressLight).width('100%').height(44)
      .enabled(!this.pending && this.shareReady()).onClick(() => { this.sendShare() })
  }

  @Builder
  private webDiskShare() {
    if (this.link.platform === 'ctfile') {
      this.property('有效期和提取码', '城通账号默认设置')
      Text('链接可能长期有效，且无需提取码即可访问。可在城通官网修改默认设置。')
        .fontSize(14).lineHeight(21).fontColor($r('app.color.muted')).width('100%')
      Button(this.separateShares ? '按默认设置逐项创建' : this.pending ? '正在创建' : '按默认设置创建并复制').attributeModifier(pressLight)
        .width('100%').height(44).enabled(!this.pending).onClick(() => { this.sendShare() })
    } else {
      this.property('有效期', '长期有效')
      Row({ space: 12 }) {
        Text(this.separateShares ? '统一更改原链接提取码' : '更改原链接提取码')
          .fontSize(15).fontColor($r('app.color.ink')).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.changeShareCode }).accessibilityText('更改提取码')
          .enabled(!this.pending).onChange((change: boolean) => {
            this.changeShareCode = change
            this.text = ''
          })
      }.width('100%').constraintSize({ minHeight: 44 })
      if (this.changeShareCode) {
        TextInput({ text: this.text, placeholder: '2 至 12 位字母或数字' }).maxLength(12)
          .width('100%').enabled(!this.pending).fontSize(16).inputFilter('[a-zA-Z0-9]')
          .onChange((v: string) => { this.text = v })
      }
      Text(this.changeShareCode ? '更改后，已收到链接的人也需要使用新提取码。' :
        '沿用原链接的访问设置。若未设置提取码，任何拿到链接的人都可访问。')
        .fontSize(14).lineHeight(21).fontColor($r('app.color.muted')).width('100%')
      Button(this.pending ? '正在处理' : this.separateShares ?
        (this.changeShareCode ? '更改 ' + this.targets.length + ' 个链接的提取码' : '逐项获取现有链接') :
        (this.changeShareCode ? '更改提取码并复制链接' : '复制现有链接'))
        .attributeModifier(pressLight).width('100%').height(44)
        .enabled(!this.pending && this.shareReady())
        .onClick(() => { this.sendShare() })
    }
  }

  @Builder
  private property(label: string, value: string) {
    Row({ space: 14 }) {
      Text(label).fontSize(14).fontColor($r('app.color.muted'))
      Text(value).fontSize(14).fontColor($r('app.color.ink')).layoutWeight(1)
        .textAlign(TextAlign.End).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%').constraintSize({ minHeight: 40 })
  }

  @Builder
  private favoriteSheet(owner: FileFavorites) {
    SavedFiles({ rows: $savedFiles, folders: $favoriteFolders, order: $favoriteSort, drive: this.link.label,
      adding: this.target?.name ?? '', close: () => this.closeSheet(),
      onBrowse: (large: boolean) => { if (this.sheetVisible && this.mode === '收藏') this.largeSheet = large },
      onBackReady: (back: () => boolean) => { this.destinationBack = back },
      locate: (id: string) => { if (owner === this.shelf) this.locateFavorite(id) },
      change: (change: FavoriteChange) => this.updateFavorite(change, owner),
      copyName: (id: string) => {
        if (!this.disposed && this.sheetVisible && this.mode === '收藏' && owner === this.shelf && owner.valid()) {
          const row = this.savedFiles.find((saved: FileFavorite) => saved.id === id)
          if (row) this.onCopy(row.note || row.file.name)
        }
      } })
  }

  @Builder
  private operations() {
    if (this.mode === '移动文件' || this.mode === '删除文件') {
      Column({ space: 12 }) {
        Text(this.mode).fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
        Text(this.editCount ? '已确认 ' + this.editDone + ' / ' + this.editCount + ' 项' : '正在核对' + this.link.label + '目录')
          .fontSize(15).fontColor($r('app.color.muted'))
        if (this.editCount > 0) {
          Progress({ value: this.editDone, total: this.editCount }).color($r('app.color.link')).width('100%')
        }
        Button(this.editStopping ? '正在停止' : '停止后续操作').attributeModifier(pressLight)
          .width('100%').height(44).fontColor($r('app.color.link')).backgroundColor($r('app.color.surface'))
          .enabled(this.pending && !this.editStopping).onClick(() => { this.stopEdit() })
      }.width('100%').padding({ left: 20, right: 20, top: 8, bottom: 28 })
    } else if (this.mode === '账号') {
      AccountPicker({ platform: this.link.platform, label: this.link.label, round: this.accountRound,
        isOpen: (round: number) => this.sheetVisible && this.mode === '账号' && round === this.accountRound,
        onAdd: (round: number) => this.chooseAccount(round, true),
        onRelogin: (round: number, id: string) => this.chooseAccount(round, true, id),
        onSelect: (round: number) => this.chooseAccount(round, false),
        onChanged: (id: string, state: Presence) => this.changeAccount(id, state),
        onWorking: (round: number, working: boolean) => {
          if (!this.disposed && this.mode === '账号' && round === this.accountRound) this.pending = working
        },
        onClose: (round: number) => { if (this.accountRound === round) this.closeSheet() } })
    } else if (this.mode === '收藏' && this.favoritesReady && this.shelf) {
      this.favoriteSheet(this.shelf)
    } else if (this.mode === '空间' && this.account) {
      SpaceChooser({ owner: this.account, platform: this.link.platform, selected: this.spaceId(),
        close: () => this.closeSheet(), onError: (err: Error) => this.sheetError(err),
        onSelect: (space: DriveFile) => this.chooseSpace(space) })
    } else if (this.mode === '复制到') {
      CopyDestination({ platform: this.link.platform, parent: this.parent(), selection: this.targets, sourcePaths: this.copyPaths,
        familyCurrent: this.copyCurrent,
        onBrowse: (large: boolean) => { if (this.sheetVisible && this.mode === '复制到') this.largeSheet = large },
        share: this.drive ? undefined : this.link, sharePath: this.drive ? [] : this.stack.slice(),
        close: () => this.closeSheet(), onBackReady: (back: () => boolean) => { this.destinationBack = back },
        onPending: (value: boolean) => { this.pending = value },
        onQueued: (count: number) => {
          this.pending = false
          this.closeSheet()
          this.clearSelection()
          this.toast('已加入 ' + count + ' 项复制任务')
        } })
    } else if (this.mode === '目标' && this.destinationOwner) {
      Destination({ platform: this.link.platform, owner: this.destinationOwner, manual: this.manualDestination,
        selection: this.targets, source: this.drive ? this.parent() : '',
        title: this.link.label, wholePackage: this.fastShare(),
        commit: (id: string, directory?: DriveFile, path?: DriveFile[]) => this.submitDestination(id, directory, path),
        close: () => { if (!this.pending) this.closeSheet() }, onError: (err: Error) => this.sheetError(err),
        onBackReady: (back: () => boolean) => { this.destinationBack = back } })
    } else if (this.mode === '分享' && this.shareReport) {
      this.individualResults()
    } else if (this.target) {
      Column({ space: 10 }) {
        Text(this.mode).fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
        Row({ space: 14 }) {
          FileGlyph({ name: this.target.name, folder: this.target.folder, extent: 44 })
          Column({ space: 3 }) {
            Text(this.target.name).fontSize(16).fontWeight(FontWeight.Medium).maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.ink'))
            Text(this.targets.length > 1 ? this.targets.length + ' 项  ' + selectionSize(this.targets) : fileSummary(this.target))
              .fontSize(13).fontColor($r('app.color.muted'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        }.width('100%').padding({ top: 8, bottom: 8 })
        if (this.mode === '分享' && this.targets.length > 1 && !this.issuedShare) {
          if (this.targets.length <= shareLimit(this.link.platform)) {
            Sections({ labels: ['合并分享', '逐项分享'], selected: this.separateShares ? 1 : 0,
              choose: (index: number) => {
                if (!this.pending) this.separateShares = index === 1
              } }).width('100%')
          } else {
            this.property('分享方式', '逐项分享')
          }
        }
        if (this.mode === '分享' && !this.issuedShare && !this.separateShares && this.link.platform !== 'ctfile') {
          Row({ space: 12 }) {
            Text(remoteShareTitle(this.link.platform) ? '分享标题' : '复制标题')
              .fontSize(15).fontColor($r('app.color.ink')).width(62)
            TextInput({ text: this.shareTitle, placeholder: shareName(this.targets) }).layoutWeight(1).fontSize(16)
              .accessibilityText(remoteShareTitle(this.link.platform) ? '分享标题' : '复制标题')
              .onChange((value: string) => { this.shareTitle = value })
          }.width('100%').constraintSize({ minHeight: 44 })
        }
        if (this.mode === '分享' && this.issuedShare) {
          Text('复制失败，可长按下方链接手动复制。').fontSize(14).fontColor($r('app.color.muted')).width('100%')
          Text(this.issuedShare).fontSize(15).fontColor($r('app.color.ink')).copyOption(CopyOptions.LocalDevice)
            .width('100%').maxLines(4).textOverflow({ overflow: TextOverflow.Ellipsis })
          Button('重新复制').attributeModifier(pressLight).width('100%').height(44)
            .enabled(!this.pending).onClick(() => { this.sendShare() })
        } else if (this.mode === '分享' && (this.link.platform === 'ctfile' || this.link.platform === 'lanzou')) {
          this.webDiskShare()
        } else if (this.mode === '分享') {
          this.driveShare()
        } else {
          this.property('位置', this.link.label + this.stack.map((f: DriveFile) => ' / ' + f.name).join(''))
          if (this.targets.length === 1) {
            this.property('类型', this.target.folder ? '文件夹' : (fileType(this.target.name).toUpperCase() || '普通') + ' 文件')
            if (this.target.modified) { this.property('修改时间', fileDate(this.target.modified)) }
          }
          Button('复制名称').attributeModifier(pressLight).width('100%').height(44)
            .onClick(() => { this.copyNames(this.targets); this.closeSheet() })
        }
      }.width('100%').padding({ left: 24, right: 24, bottom: 20, top: 8 }).enabled(!this.pending)
    }
  }

  private offerDownload(url: string): void {
    if (!hostOf(url)) {
      this.getUIContext().getPromptAction().showToast({ message: '该网页没有提供可直接下载的链接' })
      return
    }
    this.getUIContext().showAlertDialog({
      title: '加入传输', message: hostOf(url) + '\n' + leaf(url),
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '下载', action: () => this.onDownload(url, leaf(url)) }
    })
  }

  private heading(): string {
    if (this.web) return this.link.label || this.domain
    if (this.picking) return this.chosen.length ? '已选择 ' + this.chosen.length + ' 项' : '请选择项目'
    return this.link.label
  }

  @Builder
  private header() {
    Row({ space: 8 }) {
      FileAction({ title: this.scanning ? '停止添加' : this.picking ? '取消' : '返回',
        stopping: this.scanning, icon: this.picking ? $r('sys.symbol.xmark') : $r('sys.symbol.chevron_left'),
        action: () => { this.previous() } })
      Column() {
        Text(this.heading()).fontSize(20).fontWeight(FontWeight.Bold).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.ink'))
        if (this.picking && selectionSize(this.selected())) {
          Text(selectionSize(this.selected())).fontSize(14).fontColor($r('app.color.muted')).maxLines(1)
        } else if (this.web && this.link.code && !this.loginPage) {
          Text('复制提取码  ' + this.link.code).fontColor($r('app.color.link')).fontSize(13)
            .onClick(() => this.onCopy(this.link.code))
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (this.web) {
        FileAction({ icon: $r('sys.symbol.xmark'), title: '关闭', action: () => { this.closeWeb() } })
      } else if (this.picking) {
        FileAction({ title: this.chosen.length && this.chosen.length === this.selectionRows().length ? '取消全选' :
            this.pageState ? '选择已加载' : '全选',
          pill: true, active: !this.scanning && !this.pending, action: () => this.selectAll() })
      } else if (this.fastShare()) {
        if (this.canSaveShare() && !this.error) { this.shareStar() }
      } else {
        if (this.selectable() && !this.error && (this.items.length || this.busy)) {
          FileAction({ title: '多选', pill: true, active: !this.busy && !this.scanning && !this.pending,
            action: () => this.beginSelection([]) })
        }
        if (this.onTransfers) {
          FileAction({ icon: $r('sys.symbol.arrow_down_circle'), title: '传输管理',
            active: !this.busy && !this.scanning && !this.pending, action: () => {
              if (!this.disposed && !this.web && !this.busy && !this.pending && !this.scanning && !this.preparing &&
                !this.mode && !this.sheetVisible && !this.picking && !this.searching) this.onTransfers?.()
            } })
        }
        FileAction({ icon: $r('sys.symbol.magnifyingglass'), title: '搜索', active: !this.busy && !this.scanning && !this.pending && !this.error,
          action: () => { this.startSearch() } })
      }
    }.height(56).padding({ left: 16, right: 16 }).width('100%')
  }

  @Builder
  private crumb(name: string, depth: number) {
    Text(name).fontSize(16).fontWeight(FontWeight.Medium).fontColor(depth === this.stack.length ?
      $r('app.color.ink') : $r('app.color.muted')).maxLines(1).constraintSize({ maxWidth: 200 }).height(40)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .onClick(() => { if (depth < this.stack.length && !this.picking) this.load(this.stack.slice(0, depth)) })
  }

  @Builder
  private shareStar() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(this.storedShare() ? $r('sys.symbol.star_fill') : $r('sys.symbol.star')).fontSize(21)
        .fontColor([this.storedShare() ? '#ED9913' : $r('app.color.ink')])
    }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent).enabled(!this.busy && !this.pending)
      .accessibilityText(this.storedShare() ? '取消收藏分享' : this.shareStored ? '更新收藏提取码' : '收藏分享')
      .onClick(() => this.onStarShare(this.link))
  }

  @Builder
  private pathBar() {
    Row() {
      Scroll(this.trail) {
        Row({ space: 6 }) {
          this.crumb(this.drive ? this.link.label : '全部文件', 0)
          ForEach(this.stack, (folder: DriveFile, i: number) => {
            SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(12).fontColor([$r('app.color.muted')])
            this.crumb(folder.name, i + 1)
          }, (f: DriveFile, i: number) => i + ':' + f.id)
        }.justifyContent(FlexAlign.Start).onAreaChange((before: Area, after: Area) => {
          if (before.width !== after.width) this.trail.scrollEdge(Edge.End)
        })
      }.layoutWeight(1).align(Alignment.Start).scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
      if (this.canSaveShare() && !this.picking && !this.error) {
        if (this.favoritesReady && this.savedFiles.length) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.folder')).fontSize(20).fontColor([$r('app.color.ink')])
          }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
          .accessibilityText('分享文件收藏').enabled(!this.busy && !this.pending)
          .onClick(() => this.showFavorites())
        }
        this.shareStar()
      }
      if (!this.drive && !this.picking && !this.fastShare() && this.nativeDrive()) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.person')).fontSize(20).fontColor([$r('app.color.ink')])
        }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
          .accessibilityText(this.link.label + '账号管理').enabled(!this.busy && !this.pending)
          .onClick(() => this.beginAccounts())
      }
      if (this.drive && this.account && !this.picking) {
        if (this.readOnly()) {
          Text('只读').fontSize(12).fontColor($r('app.color.muted')).margin({ left: 4 })
        } else if (this.canUpload()) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.arrow_up_circle')).fontSize(21).fontColor([$r('app.color.ink')])
          }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent).enabled(!this.busy)
            .accessibilityText('上传').bindMenu(this.uploadMenu())
        }
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(20).fontColor([$r('app.color.ink')])
        }.attributeModifier(pressLight).width(38).height(38).backgroundColor(Color.Transparent).accessibilityText('网盘账户和操作')
          .bindMenu(this.driveMenu())
      }
    }.width('100%').height(40).padding({ left: 16, right: (this.drive || this.canSaveShare()) && !this.picking ? 4 : 16 })
      .backgroundColor(Color.Transparent).backgroundEffect(fileMaterial())
      .borderRadius(20).shadow(ShadowStyle.OUTER_DEFAULT_XS).attributeModifier(receiveLight).enabled(!this.scanning && !this.pending)
  }

  @Builder
  private uploadMenu() {
    Menu() {
      MenuItem({ content: '上传文件' }).onClick(() => { this.upload() })
      if (UploadQueue.supportsFolder(this.link.platform)) {
        MenuItem({ content: '上传文件夹' }).onClick(() => { this.upload(true) })
      }
    }
  }

  @Builder
  private driveMenu() {
    Menu() {
      if (this.info) { MenuItem({ content: this.info }).enabled(false) }
      MenuItem({ content: '账号管理' }).enabled(!this.busy).onClick(() => { this.beginAccounts() })
      if (this.favoritesReady) {
        MenuItem({ content: '文件收藏' }).enabled(!this.busy).onClick(() => { this.showFavorites() })
      }
      if (['aliyun', 'c139', 'tianyi', 'wopan', 'ctfile'].includes(this.link.platform)) {
        MenuItem({ content: '切换空间' }).enabled(!this.busy).onClick(() => { this.presentSheet('空间') })
      }
      MenuItem({ content: '刷新' }).onClick(() => { this.load(this.stack) })
      MenuItem({ content: '打开官网' }).onClick(() => this.showWeb())
    }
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
          .onClick(() => {
            this.reverse = this.order === field ? !this.reverse : field === '时间' || field === '大小'
            this.order = field
            this.saveDisplay()
          })
      })
    }.width(224)
  }

  @Builder
  private fileToolbar() {
    Row() {
      if (this.drive && !this.readOnly() && !this.items.some((f: DriveFile) => f.space)) {
        FileAction({ icon: $r('sys.symbol.folder_badge_plus'), title: '新建文件夹', active: !this.busy, action: () => this.nameItem() })
      } else {
        FileAction({ icon: $r('sys.symbol.rectangle_on_rectangle'), title: '原网页', active: !this.busy, action: () => this.showWeb() })
      }
      Blank()
      Button({ stateEffect: !supportsPressLight() }) {
        Row({ space: 4 }) {
          Text('按' + this.order + '排序').fontSize(16).maxFontScale(1.2).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.ink')).maxLines(1)
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('app.color.ink')])
        }
      }.attributeModifier(fixedLight).height(40).padding({ left: 24, right: 24 })
        .backgroundColor(Color.Transparent).backgroundEffect(fileMaterial())
        .borderRadius(20).shadow(ShadowStyle.OUTER_DEFAULT_XS)
        .bindMenu(this.orderMenu(), { placement: Placement.Top })
      Blank()
      FileAction({ icon: this.grid ? $r('sys.symbol.list_bullet') : $r('sys.symbol.square_grid_2x2'),
        title: this.grid ? '列表' : '网格', action: () => {
          this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => { this.grid = !this.grid })
          this.saveDisplay()
        } })
    }.width('100%').padding({ left: 16, right: 16 }).height(40).hitTestBehavior(HitTestMode.Transparent)
      .transition(TransitionEffect.OPACITY.animation({ duration: 160 }))
  }

  @Builder
  private moreCommand(name: string, icon: Resource) {
    MenuItem({ content: name, symbolEndIcon: fileCommandIcon(name, icon) })
      .onClick(() => this.action(name, this.selected()))
  }

  @Builder
  private moreMenu() {
    Menu() {
      if (this.selectedWritable() && this.movable(this.selected())) {
        this.moreCommand('移动', $r('sys.symbol.arrow_right_folder_circle'))
      }
      if (this.selectedCopyable() && this.selectedDownloadable()) {
        this.moreCommand('复制到', $r('sys.symbol.plus_square_on_square'))
      }
      if (canSelectFolder() && this.selectedDownloadable()) {
        this.moreCommand('下载到…', $r('sys.symbol.folder'))
      }
      if (this.link.platform === 'uc' && this.chosen.length === 1 && this.selectedDownloadable() &&
        (this.drive || (this.canUcShare() && !this.selected()[0].restoreBlocked)) && ucVideo(this.selected()[0])) {
        this.moreCommand('下载可播放版本', $r('sys.symbol.film'))
      }
      this.moreCommand('复制名称', $r('sys.symbol.doc_text_on_doc_text'))
      if (this.chosen.length === 1 && this.selectedWritable()) {
        this.moreCommand('重命名', $r('sys.symbol.rename'))
      }
      this.moreCommand('详情', $r('sys.symbol.doc_text'))
    }.width(224)
  }

  @Builder
  private multiButton(name: string, icon: Resource) {
    ActionTile({ title: name, icon, active: this.chosen.length > 0,
      action: () => this.action(name, this.selected()) }).width(60)
  }

  @Builder
  private multiTools() {
    Row() {
      if (this.canShare() && (this.drive ? this.chosen.length <= BATCH_SHARE_LIMIT &&
        this.selectedWritable() :
        !this.selected().some((file: DriveFile) => file.restoreBlocked))) {
        this.multiButton(this.drive ? '分享' : '转存', this.drive ? $r('sys.symbol.share') : $r('sys.symbol.folder_badge_plus'))
      }
      if (this.selectedDownloadable()) {
        this.multiButton('下载', $r('sys.symbol.arrow_down_circle'))
      } else if (this.selectedCopyable()) {
        this.multiButton('复制到', $r('sys.symbol.plus_square_on_square'))
      }
      if (this.selectedWritable()) {
        this.multiButton('删除', $r('sys.symbol.trash'))
      }
      Column({ space: 2 }) {
        SymbolGlyph($r('sys.symbol.dot_grid_2x2')).fontSize(22).fontColor([$r('app.color.ink')])
        Text('更多').fontSize(10).fontColor($r('app.color.ink'))
      }.width(60).height(52).borderRadius(20).attributeModifier(pressLight).justifyContent(FlexAlign.Center).accessibilityText('更多')
        .enabled(this.chosen.length > 0).bindMenu(this.moreMenu(), { placement: Placement.Top })
    }.height(56).padding({ left: 8, right: 8 }).borderRadius(28).margin({ bottom: 0 })
      .backgroundColor(Color.Transparent).backgroundEffect(fileMaterial())
      .shadow(ShadowStyle.OUTER_DEFAULT_XS).attributeModifier(receiveLight)
      .transition(TransitionEffect.move(TransitionEdge.BOTTOM).combine(TransitionEffect.OPACITY).animation({ duration: 190 }))
  }

  private directoryMotion(): TransitionEffect {
    if (!this.folderDirection) return TransitionEffect.OPACITY.animation({ duration: 100 })
    const front = TransitionEffect.translate({ x: '100%' }).animation({ duration: 280, curve: Curve.EaseOut })
    const back = TransitionEffect.translate({ x: '-26%' }).combine(TransitionEffect.opacity(0.68))
      .animation({ duration: 280, curve: Curve.EaseOut })
    return this.folderDirection < 0 ? TransitionEffect.asymmetric(back, front) : TransitionEffect.asymmetric(front, back)
  }

  private folderFrame(): FolderFrame {
    return { stamp: this.folderStamp, depth: this.stack.length }
  }

  private folderAction(stamp: number, name: string, item: DriveFile): void {
    if (stamp !== this.folderStamp || this.busy || this.web || this.disposed) return
    if (browseOnlyEntry(this.link.platform, this.drive, item)) {
      // The exact visible row can be inspected until this listing expires.
      // A path by itself cannot identify a refreshed or previously saved row.
      if ((this.drive ? !this.account || !!this.session : !!this.account || !this.session) ||
        this.picking || this.searching || !this.listingCurrent?.() ||
        !['打开', '详情', '复制名称'].includes(name) || !this.visible.includes(item)) return
      const rows = this.items.filter((file: DriveFile) => file.id === item.id)
      if (rows.length !== 1 || rows[0] !== item) return
      if (!item.folder && name === '打开') {
        this.toast('百度网盘未返回文件编号，请下拉刷新')
        return
      }
      this.action(name, [item])
      return
    }
    const current = this.liveFile(item)
    if (current) this.action(name, [current])
  }

  @Builder
  private fastPackage() {
    Scroll() {
      Column() {
        Image(driveIcon('aliyun')).objectFit(ImageFit.Contain).width(72).height(72).borderRadius(18)
          .accessibilityLevel('no')
        Text(this.items[0].name).fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
          .textAlign(TextAlign.Center).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 20, bottom: 8 })
        Text(this.items[0].restoreBlocked ? '此快传暂时无法转存' : '转存后可在网盘中下载或播放')
          .fontSize(14).lineHeight(21).textAlign(TextAlign.Center).fontColor($r('app.color.muted'))
        if (!this.items[0].restoreBlocked) {
          Button('整包转存').attributeModifier(pressLight).height(44).width('100%').constraintSize({ maxWidth: 256 })
            .margin({ top: 32 }).enabled(!this.pending).onClick(() => { this.destination(this.items) })
        }
      }.width('100%').constraintSize({ maxWidth: 400 }).padding({ left: 32, right: 32, top: 28, bottom: 64 })
    }.width('100%').layoutWeight(1).align(Alignment.Center).scrollBar(BarState.Off)
  }

  @Builder
  private folderBody(frame: FolderFrame) {
    if (this.busy && this.refreshingStamp !== frame.stamp) {
      LoadingProgress().width(32).height(32).margin({ top: 60 })
      Blank()
    } else if (this.error) {
      Column({ space: 12 }) {
        EmptyList({ label: this.error, glyph: $r('sys.symbol.icloud') })
        if (this.canSaveShare() && !this.stack.length && !this.fastShare()) {
          TextInput({ text: this.attemptCode, placeholder: this.link.code ? '重新输入分享提取码' : '分享提取码（如有）' })
            .maxLength(128).width('78%').constraintSize({ maxWidth: 360 }).height(44)
            .textAlign(TextAlign.Center).enterKeyType(EnterKeyType.Done).enableAutoFill(false)
            .onChange((value: string) => { this.attemptCode = value })
            .onSubmit(() => { if (this.attemptCode.trim()) this.retryWithCode() })
        }
        Row({ space: 12 }) {
          Button('原网页').attributeModifier(pressLight).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft')).onClick(() => this.showWeb())
          Button(this.accountPage && !this.account ? '重新登录' : this.attemptCode.trim() ? '打开分享' : '重新加载')
            .attributeModifier(pressLight).onClick(() => {
            if (this.accountPage && !this.account) this.enterDrive(this.adding)
            else if (this.attemptCode.trim() && this.canSaveShare()) this.retryWithCode()
            else this.load(this.stack)
          })
        }
      }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
    } else if (this.fastShare() && this.items.length === 1) {
      this.fastPackage()
    } else {
      Refresh({ refreshing: this.refreshingStamp === frame.stamp }) {
        DirectoryList({ rows: $visible, current: () => frame.stamp === this.folderStamp, grid: this.grid,
            pageState: this.pageState, loadPage: (automatic: boolean) => { this.nextPage(frame.stamp, automatic) },
          picking: this.picking, chosen: this.chosen, drive: this.drive,
          writable: this.drive && !!this.account && !this.readOnly(),
          restoreOffset: this.scrollOffset, onOffset: (value: number) => {
            if (frame.stamp === this.folderStamp) this.scrollOffset = value
          },
          platform: this.link.platform, downloadable: this.downloadable(), share: this.canShare(), canUcShare: this.canUcShare(),
          highlight: this.highlight, selectable: this.selectable(),
          canCopy: this.canCopy(), familyPath: this.stack, canSave: this.favoritesReady && this.favoriteLocation(this.stack), saved: this.savedKeys(),
          action: (name: string, item: DriveFile) => this.folderAction(frame.stamp, name, item) })
      }.width('100%').height('100%').enabled(!this.pending && !this.scanning)
        .pullToRefresh(!this.picking && !this.searching)
        .onRefreshing(() => { this.refreshFolder(frame.stamp) })
    }
  }

  @Builder
  private directory() {
    if (!this.fastShare()) {
      Row() { this.pathBar() }.padding({ left: 16, right: 16, top: 8, bottom: 8 }).width('100%')
    }
    Stack({ alignContent: Alignment.Bottom }) {
      Stack() {
        ForEach([this.folderFrame()], (frame: FolderFrame) => {
          Column() {
            this.folderBody(frame)
          }.width('100%').height('100%').backgroundColor($r('app.color.files_background'))
            .zIndex(frame.depth).transition(this.directoryMotion(), (entering: boolean) => {
              if (entering && frame.stamp === this.folderStamp) this.folderDirection = 0
            })
        }, (frame: FolderFrame) => String(frame.stamp))
      }.width('100%').height('100%')
      if (!this.scanning && !this.pending && (!this.busy || this.stack.length > 0 || this.refreshingStamp === this.folderStamp) &&
        !this.error && !this.fastShare()) {
        Row().width('100%').height(74).hitTestBehavior(HitTestMode.None)
          .linearGradient({ direction: GradientDirection.Bottom, colors: [
            [$r('app.color.files_fade'), 0], [$r('app.color.files_background'), 0.72] ] })
        if (this.picking) { this.multiTools() }
        else { this.fileToolbar() }
      }
    }.width('100%').layoutWeight(1).clip(true)
  }

  build() {
    Column() {
      if (!this.searching || this.web) { this.header() }
      if ((this.searching || this.hitDepth >= 0) && !this.web) {
        DirectoryFinder({ platform: this.link.platform, order: this.order, reverse: this.reverse, rows: this.visible, path: this.stack, recent: this.terms,
          adding: this.scanning, stopAdding: () => { if (this.searching && !this.disposed) this.stopBatch() },
          partial: !!this.pageState, canRestore: !this.drive && this.canShare(), canUcShare: this.canUcShare(),
          owner: this.account, session: this.session, downloadable: this.downloadable(), canCopy: this.canCopy(),
          favoriteAction: (path: DriveFile[], file: DriveFile) => this.hitFavorite(path, file),
          manageAction: (name: string, path: DriveFile[], file: DriveFile) => this.canManageHit(name, path, file),
          close: () => this.stopSearch(true), onBackReady: (handler: () => boolean) => { this.searchBack = handler },
          batch: (action: string, groups: DirectoryGroup[], accepted: () => void) => {
            this.searchBatch(action, groups, accepted)
          },
          choose: (name: string, path: DriveFile[], file: DriveFile) => { this.openHit(name, path, file) },
          onError: (reason: Error) => {
            if (!this.drive && this.listingCurrent?.() && /请先登录|登录已过期/.test(reason.message)) {
              this.stopSearch()
              this.requestLogin([], undefined, DriveLogin.expired(reason))
            } else this.failure(reason)
          } }).visibility(this.searching ? Visibility.Visible : Visibility.None)
          .enabled(this.searching && !this.busy && !this.pending)
          .transition(TransitionEffect.OPACITY.animation({ duration: 140 }))
      }
      if (this.web) {
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center,
          space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(6) } }) {
          if ((this.loginPage || this.accountPage) && canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
            WebCode({ revision: this.webRevision, controller: this.controller, platform: this.link.platform })
          }
          if (this.loginRetry && (this.loginPage || this.accountPage)) {
            Button('重新验证').attributeModifier(pressLight).fontSize(14)
              .onClick(() => { this.login?.retry() })
          }
          if (!this.loginPage && !this.accountPage && this.nativeDrive()) {
            Button('打开我的网盘').attributeModifier(pressLight).fontSize(14).backgroundColor('#0A59F7').onClick(() => this.openDrive())
          }
        }.width('100%')
        if (this.percent < 100) {
          Progress({ value: this.percent, total: 100 }).color('#0A59F7').width('100%')
        }
        Web({ src: this.webAddress(), controller: this.controller, incognitoMode: this.isolated })
          .id('cloudWeb').onControllerAttached(() => {
            try { this.controller.setCustomUserAgent(DESKTOP_UA) }
            catch { this.getUIContext().getPromptAction().showToast({ message: '未能切换桌面版网页' }) }
          })
          .zoomAccess(true).overviewModeAccess(true).metaViewport(false)
          .layoutWeight(1).width('100%').domStorageAccess(true).fileAccess(false).javaScriptAccess(true)
          .mixedMode(MixedMode.None)
          .onProgressChange((event) => { if (event) this.percent = event.newProgress })
          .onPageBegin((event) => { if (event) { this.stopLogin(); this.webRevision++; this.domain = hostOf(event.url) } })
          .onPageEnd(() => this.watchLogin())
          .onLoadIntercept((event) => {
            if (!event || !event.data.isMainFrame()) return false
            return !event.data.getRequestUrl().startsWith('https://')
          })
          .onDownloadStart((event) => { if (event) this.offerDownload(event.url) })
          .onShowFileSelector((event) => {
            if (!event) return false
            const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
            const select = new picker.DocumentViewPicker(ctx)
            select.select().then((paths: string[]) => {
              event.result.handleFileList(paths)
            }).catch(() => { event.result.handleFileList([]) })
            return true
          })
      } else if (!this.searching) {
        this.directory()
      }
    }.width('100%').height('100%').backgroundColor($r('app.color.files_background'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      .bindSheet($$this.sheetVisible, this.operations(), {
        systemMaterial: sheetMaterial(),
        height: this.largeSheet ? SheetSize.LARGE : SheetSize.FIT_CONTENT,
        showClose: false, dragBar: this.mode !== '目标' && this.mode !== '复制到',
        onWillDismiss: (event: DismissSheetAction) => {
          // Drag and mask dismissal must respect the same write lock as Back.
          if (this.pending || this.destinationBack?.()) return
          event.dismiss()
        },
        onDisappear: () => this.finishSheet()
      })
  }
}
