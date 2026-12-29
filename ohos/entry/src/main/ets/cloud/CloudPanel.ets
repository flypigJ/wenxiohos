import { pressLight } from '../core/TouchLight'
import { Presence } from './AccountGroups'
import { touchFeedback } from '../core/Feedback'
import { providers, Provider } from '../core/Providers'
import { activeSession, loginUrl, needsPage } from './drives/Session'
import { Library } from '../core/Library'
import { Login } from './drives/Protocol'
import { AccountStore } from './AccountStore'
import { DriveLogin } from './DriveLogin'
import { personalDownload, shareDownload, nativeManagement } from './Capabilities'
import { ActionTile, FileAction, NameDialog, fileSummary, selectionSize } from './FileControls'
import { EmptyList } from '../core/Controls'
import { DirectoryList, fileKey } from './DirectoryList'
import { DirectoryTrail } from './DirectoryTrail'
import { Destination } from './Destination'
import { fileIcon } from './FileIcons'
import { WebCode } from './WebCode'
import { LengthMetrics } from '@kit.ArkUI'
import { Batch, FolderJob } from '../transfers/Folder'
import { Queue } from '../transfers/Queue'
import { util } from '@kit.ArkTS'
import { Personal } from './Personal'
import { PersonalUpload, UploadProgress } from './uploads/PersonalUpload'
import { RepoExport } from './RepoExport'
import { webview } from '@kit.ArkWeb'
import { picker } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { displaySize } from '../transfers/TransferModel'
import { Link, hostOf, leaf, kind } from '../core/Links'
import { DriveFile, filterFiles, FileOrder, fileType, fileDate, changeDirection } from './Files'
import { ShareSession } from './ShareSession'

interface FileSource {
  url: string
  headers: Record<string, string>
}

const DESKTOP_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36'

@Component
export struct CloudPanel {
  @Prop link: Link
  @Prop personal: boolean = false
  @Prop adding: boolean = false
  onCapacity: (id: string, used: number, total: number) => void = () => {}
  @State private isolated: boolean = false
  private preparing: boolean = false
  private resumeSubject: string = ''
  private resumeStack: DriveFile[] = []
  @Prop web: boolean = false
  onClose: () => void = () => {}
  onPresence: (id: string, state: Presence) => void = () => {}
  onDownload: (url: string, name: string) => void = () => {}
  onMedia: (url: string, name: string, preview: boolean, headers: Record<string, string>, bytes: number) => void = () => {}
  onCopy: (value: string) => void = () => {}
  @State private picking: boolean = false
  @State private chosen: string[] = []
  private pendingDownload: DriveFile[] = []
  private pendingPreview?: DriveFile
  private reader?: ShareSession
  private uploadTask?: PersonalUpload
  @State private uploadProgress?: UploadProgress = undefined
  @State private loginPage: boolean = false
  @State private accountPage: boolean = false
  @State private batchMessage: string = ''
  @State private scanning: boolean = false
  private job?: FolderJob
  private scanSession?: ShareSession
  private disposed: boolean = false
  @State @Watch('filter') private items: DriveFile[] = []
  @State private visible: DriveFile[] = []
  @State private searching: boolean = false
  @State private stack: DriveFile[] = []
  @State private error: string = ''
  @State @Watch('filter') private query: string = ''
  @State private domain: string = ''
  @State private busy: boolean = false
  private trail: Scroller = new Scroller()
  @State private refreshing: boolean = false
  @State private grid: boolean = false
  @State private folderDirection: number = 0
  private history: DirectoryTrail = new DirectoryTrail()
  @State private folderStamp: number = 0
  private driveRead: number = 0
  private scrollOffset: number = 0
  @State private days: number = 7
  private orders: FileOrder[] = ['名称', '类型', '时间', '大小']
  @State @Watch('filter') private order: FileOrder = '时间'
  @State @Watch('filter') private reverse: boolean = true
  @State private webRevision: number = 0
  @State private percent: number = 0
  @State private drive: boolean = false
  @State private info: string = ''
  @State private pending: boolean = false
  @State private mode: string = ''
  @State private text: string = ''
  @State private target?: DriveFile = undefined
  private destinationOwner?: Personal
  private destinationBack?: () => boolean
  private targets: DriveFile[] = []
  private naming?: CustomDialogController
  private login?: DriveLogin
  private account?: Personal
  private session?: ShareSession
  private controller: webview.WebviewController = new webview.WebviewController()
  onBackReady: (handler: (() => boolean) | undefined) => void = () => {}

  aboutToAppear(): void {
    this.domain = hostOf(this.link.url)
    this.onBackReady(() => this.previous(false))
    this.accountPage = this.personal
    if (this.web && this.nativeDrive()) this.isolated = !AccountStore.legacy(this.link.platform)
    if (this.personal && this.nativeDrive()) this.enterDrive(this.adding)
    else if (!this.web) this.load([])
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.driveRead++
    this.history.clear()
    this.naming?.close()
    this.closeSheet()
    this.stopLogin()
    if (this.isolated) AccountStore.finishLogin()
    this.stopBatch()
    this.reader?.cancel()
    this.uploadTask?.cancel()
    this.account?.close()
    this.onBackReady(undefined)
    this.session?.cancel()
  }

  private previous(close: boolean = true): boolean {
    if (this.uploadTask) { this.uploadTask.cancel(); return true }
    if (this.reader) {
      this.reader.cancel()
      this.reader = undefined
      this.pending = false
      return true
    }
    if (this.scanning) { this.stopBatch(); return true }
    if (this.pending) return true
    if (this.mode) {
      if (!this.destinationBack?.()) this.closeSheet()
      return true
    }
    if (this.loginPage) { this.endLogin(); return true }
    if (this.picking) { this.clearSelection(); return true }
    if (this.searching) { this.stopSearch(); return true }
    if (this.web) {
      try {
        if (this.controller.accessBackward()) {
          this.controller.backward()
          return true
        }
      } catch {}
    } else if (this.stack.length > 0) {
      this.load(this.stack.slice(0, -1))
      return true
    }
    if (!close) return false
    this.onClose()
    return true
  }

  private async load(path: DriveFile[], afterLogin: boolean = false): Promise<void> {
    if (this.pending || this.mode || this.scanning || this.disposed ||
      (this.busy && path.length >= this.stack.length)) return
    const direction = changeDirection(this.stack.length, path.length)
    this.folderDirection = direction
    const child = direction > 0 && !this.drive ? this.session?.fork() : undefined
    if (direction > 0) {
      const valid = this.link.platform === 'github' ? (): boolean => true : AccountStore.watching(this.link.platform)
      this.history.remember(this.stack, this.items, this.searching ? 0 : this.scrollOffset, this.session, valid)
      this.session = undefined
    }
    if (direction !== 0) {
      this.folderStamp++
      this.scrollOffset = 0
    }
    const parent = direction < 0 ? this.history.take(path) : undefined
    this.driveRead++
    this.busy = false
    this.stopSearch()
    this.chosen = []
    this.picking = false
    this.batchMessage = ''
    this.pendingDownload = []
    if (parent) {
      this.session?.cancel()
      this.session = parent.session
      this.stack = path
      this.scrollOffset = parent.offset
      this.error = ''
      this.items = parent.rows
      return
    }
    if (this.drive) {
      await this.loadDrive(path)
      return
    }
    this.session?.cancel()
    this.stack = path
    this.query = ''
    this.error = ''
    this.busy = true
    this.items = []
    const current = child ?? new ShareSession(this.link)
    this.session = current
    try {
      const files = await current.list(path.length > 0 ? path[path.length - 1].id : '')
      if (this.session === current && !this.web) this.items = files
    } catch (err) {
      if (this.session === current && !this.web) {
        const reason = (err as Error).message ?? ''
        if (current.loginRequired && !afterLogin && this.nativeDrive()) this.requestLogin([], undefined, DriveLogin.expired(err as Error))
        this.error = /^[\u4e00-\u9fff]/.test(reason) && !reason.includes('://') ? reason : '无法获取目录，请检查网络或打开原网页。'
      }
    } finally {
      if (this.session === current) this.busy = false
    }
  }

  private async loginContext(legacy: boolean): Promise<boolean> {
    if (this.disposed || this.preparing) return false
    this.preparing = true
    try {
      this.isolated = !legacy
      if (this.isolated) await AccountStore.prepareLogin()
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
    if (signingIn && !await this.loginContext(legacy)) return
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
    this.batchMessage = ''
    this.pendingDownload = []
    this.session?.cancel()
    this.session = undefined
    this.account?.close()
    this.account = undefined
    this.items = []
    this.stack = []
    this.info = ''
    this.busy = false
    this.drive = false
    this.mode = ''
    this.stopSearch()
    this.web = true
  }

  private parent(): string {
    return this.stack.length > 0 ? this.stack[this.stack.length - 1].id : '0'
  }

  private nativeDrive(): boolean { return nativeManagement(this.link.platform) }

  private canShare(): boolean { return ['quark', 'uc', 'pan115'].includes(this.link.platform) }

  private filter(): void {
    this.visible = filterFiles(this.items, this.query, this.order, this.reverse)
  }

  private stopSearch(): void {
    this.query = ''
    this.searching = false
  }

  private downloadable(): boolean {
    return this.drive ? personalDownload(this.link.platform) : shareDownload(this.link.platform)
  }

  private selectable(): boolean {
    if (this.items.some((f: DriveFile) => f.space)) return false
    return this.drive || this.downloadable() || this.canShare() || this.link.platform === 'github' || this.items.some((file: DriveFile) => !!file.download)
  }

  private async enterDrive(adding: boolean = false): Promise<void> {
    if (this.busy || this.scanning || this.pending || this.disposed) return
    this.busy = true
    let account: Personal | undefined
    try {
      if (!adding) account = await DriveLogin.open(this.link.platform)
      if (this.disposed) { account?.close(); return }
      if (!account) {
        await this.showWeb(true, !adding && DriveLogin.legacyPage(this.link.platform))
        return
      }
      this.stopLogin()
      this.account?.close()
      this.account = account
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
    await this.loadDrive([])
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

  private async expired(account: Personal): Promise<void> {
    if (this.disposed || this.account !== account || this.web || this.preparing) return
    const id = this.link.platform
    this.history.clear()
    this.resumeSubject = AccountStore.active(id)?.subject ?? ''
    this.resumeStack = this.resumeSubject ? this.stack.slice() : []
    this.onPresence(id, Presence.Check)
    this.closeSheet()
    this.account = undefined
    account.close()
    this.items = []
    this.info = ''
    this.busy = true
    try { await AccountStore.expire(id) } catch {}
    if (this.disposed) return
    this.busy = false
    await this.showWeb(true)
  }

  private stopLogin(): void {
    this.login?.stop()
    this.login = undefined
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
    if (this.disposed || !this.web || this.login || !this.nativeDrive()) return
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
      this.onCapacity(this.link.platform, account.used, account.total)
      if (this.isolated) AccountStore.finishLogin()
      if (this.loginPage) {
        account.close()
        this.history.clear()
        const files = this.pendingDownload
        const preview = this.pendingPreview
        this.endLogin()
        if (preview) this.preview(preview, true)
        else if (files.length) this.downloadBatch(files, true)
        else this.load(this.stack, true)
        return
      }
      this.account?.close()
      this.account = account
      this.info = this.accountInfo(account)
      this.items = files
      this.stack = []
      this.query = ''
      this.error = ''
      this.busy = false
      this.drive = true
      this.web = false
      const previous = this.resumeStack
      this.resumeStack = []
      const same = this.resumeSubject && this.resumeSubject === AccountStore.active(this.link.platform)?.subject
      this.resumeSubject = ''
      if (same && previous.length) this.loadDrive(previous)
      else this.capacity(account)
    }, needsPage(this.link.platform) ? () => this.pageLogin() : undefined, this.isolated)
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

  private async loadDrive(path: DriveFile[]): Promise<void> {
    const account = this.account
    if (!account || this.busy || this.disposed) return
    const read = ++this.driveRead
    const active = (): boolean => read === this.driveRead && this.account === account && !this.disposed
    this.busy = true
    this.error = ''
    this.query = ''
    this.stack = path
    this.items = []
    try {
      if (!this.info) {
        await account.connect()
        if (!active()) return
        this.info = this.accountInfo(account)
      }
      const files = await account.list(this.parent())
      if (active()) {
        this.items = files
        this.onPresence(this.link.platform, Presence.Active)
        if (!path.length || !account.total) this.capacity(account)
      }
    } catch (err) {
      if (active()) {
        const reason = (err as Error).message || ''
        if (DriveLogin.expired(err as Error)) { await this.expired(account); return }
        if (!this.info) this.onPresence(this.link.platform, Presence.Check)
        this.error = /^[一-鿿]/.test(reason) && !reason.includes('://') ? reason : '目录读取失败，请稍后重试'
      }
    } finally { if (active()) this.busy = false }
  }

  private stopBatch(): void {
    this.job?.cancel()
    this.job = undefined
    this.scanSession?.cancel()
  }

  private toggleItem(id: string): void {
    this.chosen = this.chosen.includes(id) ? this.chosen.filter((s: string) => s !== id) : this.chosen.concat([id])
  }

  private requestLogin(roots: DriveFile[], preview?: DriveFile, expired: boolean = false): void {
    if (this.disposed || this.web || this.preparing || !this.nativeDrive()) return
    this.batchMessage = ''
    if (expired || AccountStore.expired(this.link.platform)) {
      this.beginLogin(roots, preview)
      return
    }
    const current = this.session
    const task = preview ? '预览文件' : roots.length ? '下载所选文件' : '打开此分享'
    this.getUIContext().showAlertDialog({
      title: '登录' + this.link.label + '？', message: '登录后将继续' + task + '。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '确认', action: () => {
        if (!this.disposed && !this.web && current === this.session) this.beginLogin(roots, preview)
      } }
    })
  }

  private async beginLogin(roots: DriveFile[], preview?: DriveFile): Promise<void> {
    if (!await this.loginContext(false) || this.disposed) return
    this.pendingDownload = roots.slice()
    this.pendingPreview = preview
    this.batchMessage = ''
    this.loginPage = true
    this.web = true
    this.percent = 0
  }

  private endLogin(): void {
    this.pendingDownload = []
    this.pendingPreview = undefined
    this.stopLogin()
    if (this.isolated) AccountStore.finishLogin()
    this.web = false
    this.loginPage = false
    this.domain = hostOf(this.link.url)
  }

  private async downloadBatch(roots: DriveFile[], afterLogin: boolean = false): Promise<void> {
    if (this.disposed || this.scanning || this.web || !roots.length) return
    const single = roots.length === 1 && !roots[0].folder
    const job = new FolderJob()
    const session = this.session?.fork() ?? new ShareSession(this.link)
    const drive = this.account
    this.pendingDownload = []
    this.job = job
    this.scanSession = session
    this.scanning = true
    this.batchMessage = single ? '正在获取下载地址…' : '正在读取目录…'
    let promptLogin = false
    let expired = false
    const title = roots.length === 1 ? roots[0].name : this.link.label + ' · ' + roots.length + ' 项'
    try {
      const current = drive ? roots : await session.prepareDownload(this.stack.length ? this.parent() : '', roots, afterLogin)
      if (this.job !== job || this.disposed) return
      const result = await job.start(util.generateRandomUUID(true), title, current,
        (row: DriveFile) => drive ? drive.list(row.id) : session.list(row.id),
        async (row: DriveFile, batch: Batch) => {
          const source = await this.resolveFile(row, session, drive)
          if (this.disposed || this.job !== job) throw new Error('已停止')
          await Queue.add(source.url, row.name, source.headers, single ? undefined : batch, row.exactBytes === false ? 0 : row.bytes, this.link.platform)
        }, (n: number) => { this.batchMessage = '已加入 ' + n + ' 个文件' })
      expired = !!result.reason && DriveLogin.expired(new Error(result.reason))
      if (single) {
        this.batchMessage = result.stopped ? '' : result.added ? '' :
          result.reason || '未能加入下载，请检查网络或打开原网页'
      } else {
        this.batchMessage = (result.stopped ? '已停止，' : '') + '加入 ' + result.added + ' 个文件，' +
          result.empty + ' 个空目录，' + result.failed + ' 项未加入' + (result.reason ? '。' + result.reason : '')
      }
      if (result.added && !this.disposed && this.job === job) touchFeedback()
      if (single && result.added) this.toast('已加入下载')
      promptLogin = !drive && session.loginRequired && !afterLogin && !result.added && !result.stopped
      this.picking = false
      this.chosen = []
    } catch (err) {
      if (!this.disposed && this.job === job) {
        expired = DriveLogin.expired(err as Error)
        const message = (err as Error).message ?? ''
        this.batchMessage = /^[\u4e00-\u9fff，。]+$/.test(message) ? message : '未能刷新分享，请检查登录和网络'
        promptLogin = !drive && session.loginRequired && !afterLogin
      }
    } finally {
      const active = this.job === job && !this.disposed
      session.cancel()
      this.scanning = false
      this.scanSession = undefined
      this.job = undefined
      if (active && expired && drive) this.expired(drive)
      else if (active && promptLogin) this.requestLogin(roots, undefined, expired)
    }
  }

  private toast(message: string): void {
    if (!this.disposed) this.getUIContext().getPromptAction().showToast({ message })
  }

  private failure(error: Error): void {
    if (this.account && DriveLogin.expired(error)) {
      const account = this.account
      this.getUIContext().postFrameCallback({ onIdle: () => {}, onFrame: () => { this.expired(account) } })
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

  private selectAll(): void {
    this.chosen = this.chosen.length === this.visible.length ? [] : this.visible.map((item: DriveFile) => fileKey(item))
  }

  private movable(items: DriveFile[]): boolean {
    return this.drive && (this.link.platform !== 'lanzou' || (items.length === 1 && !items[0].folder))
  }

  private closeSheet(): void {
    if (this.destinationOwner !== this.account) this.destinationOwner?.close()
    this.destinationOwner = undefined
    this.destinationBack = undefined
    this.mode = ''
  }

  private async mutate(operation: () => Promise<void>, success: string): Promise<void> {
    if (this.pending || this.disposed) return
    this.pending = true
    touchFeedback()
    try {
      this.history.clear()
      await operation()
      if (this.disposed) return
      this.closeSheet()
      this.clearSelection()
      this.toast(success)
      if (this.drive) await this.loadDrive(this.stack)
    } catch (err) {
      this.failure(err as Error)
    } finally { this.pending = false }
  }

  private async upload(): Promise<void> {
    const owner = this.account
    if (!this.drive || !owner || this.pending || this.busy || this.disposed ||
      this.scanning || this.picking || this.mode || this.web || this.error ||
      !PersonalUpload.supports(this.link.platform)) return
    const task = new PersonalUpload(this.link.platform, this.parent())
    this.uploadTask = task
    this.batchMessage = ''
    this.pending = true
    let changed = false
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const name = await task.pickAndUpload(context, (p: UploadProgress) => {
        if (this.uploadTask === task && !this.disposed && this.account === owner) this.uploadProgress = p
      })
      if (!name || this.disposed || this.account !== owner) return
      changed = true
      this.toast('已上传 ' + name)
      touchFeedback()
    } catch (err) {
      if (this.account === owner && !this.disposed) this.failure(err as Error)
    } finally {
      this.uploadTask = undefined
      this.uploadProgress = undefined
      this.pending = false
      if (changed && !this.disposed && this.account === owner) {
        this.history.clear()
        await this.loadDrive(this.stack)
        if (this.stack.length && this.account === owner) this.capacity(owner)
      }
    }
  }

  private nameItem(item?: DriveFile): void {
    const owner = this.account
    if (!owner || this.pending || item?.space || this.items.some((f: DriveFile) => f.space)) return
    const parent = this.parent()
    this.naming = new CustomDialogController({
      builder: NameDialog({ original: item?.name ?? '', folder: item?.folder ?? true,
        existing: this.items.map((entry: DriveFile) => entry.name),
        commit: (name: string) => {
          if (this.account === owner && parent === this.parent()) {
            this.mutate(() => owner.writeName(parent, name, item), item ? '已重命名' : '已新建文件夹')
          }
        } }),
      alignment: DialogAlignment.Center
    })
    this.naming.open()
  }

  private remove(items: DriveFile[]): void {
    const owner = this.account
    if (!owner || !items.length || this.pending) return
    this.getUIContext().showAlertDialog({
      title: items.length === 1 ? '删除“' + items[0].name + '”？' : '删除所选的 ' + items.length + ' 项？',
      message: items.some((f: DriveFile) => f.folder) ? '将从网盘删除所选项目及文件夹内的全部内容。' : '将从网盘删除所选文件。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', fontColor: $r('app.color.danger'), action: () => {
        if (owner === this.account) this.mutate(() => owner.remove(items), '已删除')
      } }
    })
  }

  private destination(items: DriveFile[]): void {
    if (this.pending || !items.length || (!this.account && !this.session)) return
    if (items.length > 100) { this.toast('每次最多选择 100 项'); return }
    this.targets = items
    this.beginSelection(items)
    this.destinationOwner = this.account ?? new Personal(this.link.platform)
    this.mode = '目标'
  }

  private async submitDestination(parent: string): Promise<void> {
    const owner = this.destinationOwner
    const session = this.session
    const items = this.targets
    if (!owner || this.mode !== '目标') return
    if (this.drive && owner === this.account) {
      await this.mutate(() => owner.move(items, parent), '已移动')
    } else if (!this.drive && session) {
      await this.mutate(() => owner.saveBatch(items, session.grant(), session.shareId,
        session.parent, this.link.code, parent), '已转存')
    }
  }

  private async sendShare(): Promise<void> {
    const account = this.account
    if (!account || this.pending) return
    this.pending = true
    try {
      const link = await account.shareBatch(this.targets, this.text, this.days)
      if (this.disposed) return
      this.onCopy(link)
      this.closeSheet()
      this.clearSelection()
    } catch (err) {
      this.failure(err as Error)
    } finally { this.pending = false }
  }

  private async resolveFile(file: DriveFile, session: ShareSession, drive?: Personal): Promise<FileSource> {
    if (drive) {
      const url = await drive.direct(file)
      return { url, headers: drive.downloadHeaders(url) }
    }
    if (shareDownload(this.link.platform)) return session.direct(file)
    if (!file.download || !file.download.startsWith('https://') || !hostOf(file.download)) {
      throw new Error('网盘没有返回可用的文件地址')
    }
    return { url: file.download, headers: {} }
  }

  private async preview(file: DriveFile, afterLogin: boolean = false): Promise<void> {
    if (this.pending || this.disposed || file.folder || this.web) return
    const session = this.session?.fork() ?? new ShareSession(this.link)
    const drive = this.account
    this.reader = session
    this.pending = true
    let login = false
    let expired = false
    try {
      const current = drive ? file :
        (await session.prepareDownload(this.stack.length ? this.parent() : '', [file], afterLogin))[0]
      if (this.reader !== session || !current || this.disposed) return
      const source = await this.resolveFile(current, session, drive)
      if (this.reader !== session || this.disposed || this.account !== drive) return
      this.onMedia(source.url, file.name, kind(file.name) === 'preview', source.headers, file.exactBytes === false ? 0 : file.bytes)
    } catch (err) {
      if (this.reader === session && !this.disposed) {
        login = !drive && session.loginRequired && !afterLogin
        expired = DriveLogin.expired(err as Error)
        if (!login) this.failure(err as Error)
      }
    } finally {
      session.cancel()
      if (this.reader === session) {
        this.reader = undefined
        this.pending = false
        if (login && !this.disposed) this.requestLogin([], file, expired)
      }
    }
  }

  private action(name: string, items: DriveFile[]): void {
    if (!items.length || this.pending || this.scanning || this.disposed || this.mode) return
    const item = items[0]
    if (item.space && !['打开', '详情', '复制名称', '原网页'].includes(name)) return
    if (name === '打开') {
      if (this.picking) this.toggleItem(fileKey(item))
      else if (item.folder) this.load(this.stack.concat([item]))
      else if (this.downloadable() || item.download) {
        if (kind(item.name) !== 'file') this.preview(item)
        else this.downloadBatch([item])
      } else if (!this.drive) this.showWeb()
      else this.action('详情', items)
    } else if (name === '多选') this.beginSelection(items)
    else if (name === '移动' || name === '转存') this.destination(items)
    else if (name === '下载') this.downloadBatch(items)
    else if (name === '重命名') this.nameItem(item)
    else if (name === '删除') this.remove(items)
    else if (name === '复制名称') this.onCopy(items.map((f: DriveFile) => f.name).join('\n'))
    else if (name === '播放' || name === '预览') this.preview(item)
    else if (name === '原网页') this.showWeb()
    else if (name === '详情' || name === '分享') {
      this.targets = items
      this.target = item
      this.text = ''
      this.days = 7
      this.mode = name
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
  private operations() {
    if (this.mode === '目标' && this.destinationOwner) {
      Destination({ platform: this.link.platform, owner: this.destinationOwner, selection: this.targets, source: this.drive ? this.parent() : '',
        title: this.link.label, commit: (id: string) => this.submitDestination(id),
        close: () => { if (!this.pending) this.closeSheet() },
        onBackReady: (back: () => boolean) => { this.destinationBack = back } })
    } else if (this.target) {
      Column({ space: 10 }) {
        Text(this.mode).fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
        Row({ space: 14 }) {
          Image(fileIcon(this.target.name, this.target.folder)).width(44).height(44).objectFit(ImageFit.Contain)
          Column({ space: 3 }) {
            Text(this.target.name).fontSize(16).fontWeight(FontWeight.Medium).maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.ink'))
            Text(this.targets.length > 1 ? this.targets.length + ' 项  ' + selectionSize(this.targets) : fileSummary(this.target))
              .fontSize(13).fontColor($r('app.color.muted'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        }.width('100%').padding({ top: 8, bottom: 8 })
        if (this.mode === '分享') {
          TextInput({ text: this.text, placeholder: '四位字母或数字提取码' }).maxLength(4)
            .onChange((v: string) => { this.text = v })
          Row({ space: 8 }) {
            Text('有效期').fontSize(14)
            ForEach([1, 7, 30], (day: number) => {
              Button(day + ' 天').attributeModifier(pressLight).fontSize(14).fontColor(this.days === day ? Color.White : $r('app.color.link'))
                .backgroundColor(this.days === day ? '#0A59F7' : $r('app.color.soft')).onClick(() => { this.days = day })
            })
          }
          Button('创建并复制链接').attributeModifier(pressLight).width('100%').height(44).enabled(/^[a-z0-9]{4}$/i.test(this.text))
            .onClick(() => { this.sendShare() })
        } else {
          this.property('位置', this.link.label + this.stack.map((f: DriveFile) => ' / ' + f.name).join(''))
          if (this.targets.length === 1) {
            this.property('类型', this.target.folder ? '文件夹' : (fileType(this.target.name).toUpperCase() || '普通') + ' 文件')
            if (this.target.modified) { this.property('修改时间', fileDate(this.target.modified)) }
          }
          Button('复制名称').attributeModifier(pressLight).width('100%').height(44)
            .onClick(() => { this.closeSheet(); this.action('复制名称', this.targets) })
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
      FileAction({ title: this.picking || this.searching ? '取消' : '返回',
        icon: this.picking || this.searching ? $r('sys.symbol.xmark') : $r('sys.symbol.chevron_left'),
        action: () => { this.previous() } })
      if (this.searching && !this.picking && !this.web) {
        Search({ placeholder: '搜索本目录', value: this.query }).height(40).defaultFocus(true)
          .backgroundColor($r('app.color.files_glass')).layoutWeight(1).id('directorySearch')
          .onChange((value: string) => { this.query = value })
      } else {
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
          FileAction({ icon: $r('sys.symbol.xmark'), title: '关闭', action: () => {
            if (this.loginPage) this.endLogin()
            else this.onClose()
          } })
        } else if (this.picking) {
          FileAction({ title: this.chosen.length && this.chosen.length === this.visible.length ? '取消全选' : '全选',
            pill: true, action: () => this.selectAll() })
        } else {
          if (this.selectable() && this.items.length && !this.error) {
            FileAction({ title: '多选', pill: true, active: !this.scanning && !this.pending,
              action: () => this.beginSelection([]) })
          }
          FileAction({ icon: $r('sys.symbol.magnifyingglass'), title: '搜索', active: !this.busy && !this.scanning && !this.pending,
            action: () => {
              this.searching = true
              this.getUIContext().postFrameCallback({ onIdle: () => {}, onFrame: () => {
                this.getUIContext().getFocusController().requestFocus('directorySearch')
              } })
            } })
        }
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
      if (this.drive && this.info && !this.picking) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(20).fontColor([$r('app.color.ink')])
        }.attributeModifier(pressLight).width(38).height(38).backgroundColor(Color.Transparent).accessibilityText('网盘账户和操作')
          .bindMenu(this.driveMenu())
      }
    }.width('100%').height(40).padding({ left: 16, right: this.drive && !this.picking ? 4 : 16 })
      .backgroundBlurStyle(BlurStyle.COMPONENT_THIN).backgroundColor($r('app.color.files_glass'))
      .borderRadius(20).enabled(!this.scanning && !this.pending)
  }

  @Builder
  private driveMenu() {
    Menu() {
      MenuItem({ content: this.info }).enabled(false)
      if (PersonalUpload.supports(this.link.platform) && !this.error) {
        MenuItem({ content: '上传文件' }).enabled(!this.busy && !this.pending).onClick(() => { this.upload() })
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
          })
      })
    }.width(224)
  }

  @Builder
  private fileToolbar() {
    Row() {
      if (this.drive && !this.items.some((f: DriveFile) => f.space)) {
        FileAction({ icon: $r('sys.symbol.folder_badge_plus'), title: '新建文件夹', action: () => this.nameItem() })
      } else {
        FileAction({ icon: $r('sys.symbol.rectangle_on_rectangle'), title: '原网页', action: () => this.showWeb() })
      }
      Blank()
      Button() {
        Row({ space: 4 }) {
          Text('按' + this.order + '排序').fontSize(16).maxFontScale(1.2).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.ink')).maxLines(1)
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('app.color.ink')])
        }
      }.attributeModifier(pressLight).height(40).padding({ left: 24, right: 24 }).backgroundBlurStyle(BlurStyle.COMPONENT_THIN)
        .backgroundColor($r('app.color.files_glass')).borderRadius(20)
        .bindMenu(this.orderMenu(), { placement: Placement.Top })
      Blank()
      FileAction({ icon: this.grid ? $r('sys.symbol.list_bullet') : $r('sys.symbol.square_grid_2x2'),
        title: this.grid ? '列表' : '网格', action: () => {
          this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => { this.grid = !this.grid })
        } })
    }.width('100%').padding({ left: 16, right: 16 }).height(40).hitTestBehavior(HitTestMode.Transparent)
      .transition(TransitionEffect.OPACITY.animation({ duration: 160 }))
  }

  @Builder
  private moreMenu() {
    Menu() {
      if (this.movable(this.selected())) {
        MenuItem({ content: '移动' }).onClick(() => this.destination(this.selected()))
      }
      if (this.drive && this.chosen.length === 1) {
        MenuItem({ content: '重命名' }).onClick(() => this.nameItem(this.selected()[0]))
      }
      MenuItem({ content: '复制名称' }).onClick(() => this.action('复制名称', this.selected()))
      MenuItem({ content: '详情' }).onClick(() => this.action('详情', this.selected()))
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
      if (this.canShare()) {
        this.multiButton(this.drive ? '分享' : '转存', this.drive ? $r('sys.symbol.share') : $r('sys.symbol.folder_badge_plus'))
      }
      if (this.downloadable() || (!this.drive && (this.link.platform === 'github' || this.items.some((file: DriveFile) => !!file.download)))) {
        this.multiButton('下载', $r('sys.symbol.arrow_down_circle'))
      }
      if (this.drive && (this.link.platform !== 'lanzou' || this.chosen.length === 1)) {
        this.multiButton('删除', $r('sys.symbol.trash'))
      }
      Column({ space: 2 }) {
        SymbolGlyph($r('sys.symbol.square_grid_2x2')).fontSize(22).fontColor([$r('app.color.ink')])
        Text('更多').fontSize(10).fontColor($r('app.color.ink'))
      }.width(60).height(52).borderRadius(20).attributeModifier(pressLight).justifyContent(FlexAlign.Center).accessibilityText('更多')
        .enabled(this.chosen.length > 0).bindMenu(this.moreMenu(), { placement: Placement.Top })
    }.height(56).padding({ left: 8, right: 8 }).borderRadius(28).margin({ bottom: 0 })
      .backgroundBlurStyle(BlurStyle.COMPONENT_THIN).backgroundColor($r('app.color.files_glass'))
      .border({ width: 0.5, color: $r('app.color.files_edge'), radius: 28 })
      .transition(TransitionEffect.move(TransitionEdge.BOTTOM).combine(TransitionEffect.OPACITY).animation({ duration: 190 }))
  }

  private directoryMotion(): TransitionEffect {
    if (!this.folderDirection) return TransitionEffect.OPACITY.animation({ duration: 100 })
    return TransitionEffect.asymmetric(
      TransitionEffect.translate({ x: this.folderDirection < 0 ? '-28%' : '55%' }).combine(TransitionEffect.OPACITY)
        .animation({ duration: 260, curve: Curve.EaseOut }),
      TransitionEffect.translate({ x: this.folderDirection > 0 ? '48%' : '-24%' }).combine(TransitionEffect.OPACITY)
        .animation({ duration: 180, curve: Curve.EaseOut }))
  }

  @Builder
  private directory() {
    Row() { this.pathBar() }.padding({ left: 16, right: 16, top: 8, bottom: 8 }).width('100%')
    if (this.link.platform === 'github' && !this.link.url.includes('/releases') && !this.link.url.includes('/blob/')) {
      RepoExport({ source: this.link.url, folder: this.stack.length > 0 ? this.parent() : '' })
    }
    if (this.uploadProgress) {
      Row({ space: 12 }) {
        Progress({ value: this.uploadProgress.done, total: this.uploadProgress.total, type: ProgressType.Ring })
          .width(32).height(32).color($r('app.color.link'))
        Column({ space: 4 }) {
          Text(this.uploadProgress.name).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor($r('app.color.ink')).fontSize(14)
          Text(this.uploadProgress.phase + '  ' + displaySize(this.uploadProgress.done) + ' / ' + displaySize(this.uploadProgress.total))
            .fontColor($r('app.color.muted')).fontSize(12).maxLines(1)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        FileAction({ icon: $r('sys.symbol.xmark'), title: '取消上传', action: () => this.uploadTask?.cancel() })
      }.width('100%').padding({ left: 16, right: 16, top: 8, bottom: 8 })
    } else if (this.scanning || this.batchMessage) {
      Row({ space: 8 }) {
        if (this.scanning) { LoadingProgress().width(20).height(20) }
        Text(this.batchMessage).fontColor($r('app.color.muted')).fontSize(13).layoutWeight(1)
        FileAction({ icon: $r('sys.symbol.xmark'), title: this.scanning ? '停止添加' : '关闭',
          action: () => { if (this.scanning) this.stopBatch(); else this.batchMessage = '' } })
      }.padding({ left: 16, right: 16 }).width('100%')
    }
    if (this.busy && !this.refreshing) {
      LoadingProgress().width(32).height(32).margin({ top: 60 })
      Blank()
    } else if (this.error) {
      Column({ space: 12 }) {
        EmptyList({ label: this.error, glyph: $r('sys.symbol.icloud') })
        Row({ space: 12 }) {
          Button('原网页').attributeModifier(pressLight).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft')).onClick(() => this.showWeb())
          Button('重新加载').attributeModifier(pressLight).onClick(() => { this.load(this.stack) })
        }
      }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
    } else {
      Stack({ alignContent: Alignment.Bottom }) {
        ForEach([this.folderStamp], (stamp: number) => {
          Refresh({ refreshing: $$this.refreshing }) {
            DirectoryList({ rows: $visible, grid: this.grid, picking: this.picking, chosen: this.chosen, drive: this.drive,
              restoreOffset: this.scrollOffset, onOffset: (value: number) => { if (stamp === this.folderStamp) this.scrollOffset = value },
              platform: this.link.platform, downloadable: this.downloadable(), share: this.canShare(),
              searched: !!this.query, selectable: this.selectable(),
              action: (name: string, item: DriveFile) => {
                if (stamp !== this.folderStamp) return
                const current = this.items.find((row: DriveFile) => fileKey(row) === fileKey(item))
                if (current && current.name === item.name && current.bytes === item.bytes) this.action(name, [current])
              } })
          }.width('100%').height('100%').enabled(!this.pending && !this.scanning)
            .pullToRefresh(!this.picking && !this.searching)
            .onRefreshing(() => { this.load(this.stack).finally(() => { this.refreshing = false }) })
            .transition(this.directoryMotion())
        }, (stamp: number) => String(stamp))
        if (!this.scanning && !this.pending) {
          if (this.picking) { this.multiTools() }
          else { this.fileToolbar() }
        }
      }.width('100%').layoutWeight(1).clip(true)
    }
  }

  build() {
    Column() {
      this.header()
      if (this.web) {
        if (this.link.platform !== 'github') {
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center,
            space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(6) } }) {
            if ((this.loginPage || this.accountPage) && canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
              WebCode({ revision: this.webRevision, controller: this.controller, platform: this.link.platform })
            }
            if (!this.loginPage && !this.accountPage && this.nativeDrive()) {
              Button('打开我的网盘').attributeModifier(pressLight).fontSize(14).backgroundColor('#0A59F7').onClick(() => this.openDrive())
            }
          }.width('100%')
        }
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
      } else {
        this.directory()
      }
    }.width('100%').height('100%').backgroundColor($r('app.color.files_background'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      .bindSheet(!!this.mode, this.operations(), {
        height: this.mode === '目标' ? SheetSize.LARGE : SheetSize.FIT_CONTENT,
        showClose: false, dragBar: this.mode !== '目标',
        onWillDismiss: (event: DismissSheetAction) => {
          if (this.pending || (event.reason === DismissReason.PRESS_BACK && this.destinationBack?.())) return
          event.dismiss()
        },
        onDisappear: () => this.closeSheet()
      })
  }
}
