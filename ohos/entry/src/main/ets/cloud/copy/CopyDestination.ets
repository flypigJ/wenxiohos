import { common } from '@kit.AbilityKit'
import { rowPress } from '../../core/TouchLight'
import { touchFeedback } from '../../core/Feedback'
import { driveIcon } from '../../core/DriveIcons'
import { providers } from '../../core/Providers'
import { Queue } from '../../transfers/Queue'
import { Link } from '../../core/Links'
import { createShareCopy } from './ShareCopy'
import { AccountStore, CopyBinding } from '../AccountStore'
import { Destination } from '../Destination'
import { SpaceChooser } from '../SpaceChooser'
import { DriveLogin } from '../DriveLogin'
import { FileAction, selectionSize } from '../FileControls'
import { DriveFile } from '../Files'
import { Personal } from '../Personal'
import { UploadQueue } from '../uploads/UploadQueue'
import { DriveCopy } from './DriveCopy'
import { CopyTree } from './CopyTree'
import { CopySource } from './CopySource'
import { copySelection, familyCopyPath } from './CopyPolicy'

interface TargetAccount {
  platform: string
  label: string
  name: string
  id: string
  selected: boolean
  current: () => boolean
}

interface TargetVisit {
  select: (row: DriveFile) => void
  back: (handler: () => boolean) => void
  close: () => void
  error: (err: Error) => void
  verify: (owner: Personal) => Promise<void>
  commit: (id: string, directory?: DriveFile, path?: DriveFile[]) => Promise<void>
}

@Component
export struct CopyDestination {
  platform: string = ''
  parent: string = ''
  share?: Link
  sharePath: DriveFile[] = []
  sourcePaths: DriveFile[][] = []
  familyCurrent: () => boolean = () => false
  selection: DriveFile[] = []
  close: () => void = () => {}
  onQueued: (count: number) => void = () => {}
  onPending: (pending: boolean) => void = () => {}
  onBrowse: (large: boolean) => void = () => {}
  onBackReady: (handler: () => boolean) => void = () => {}
  @State private entries: TargetAccount[] = []
  @State private opening: string = ''
  @State private browsing: boolean = false
  @State private choosingSpace: boolean = false
  private owner?: Personal
  private target?: TargetAccount
  private binding?: CopyBinding
  private source: () => boolean = () => false
  private family: boolean = false
  private back?: () => boolean
  private visit?: TargetVisit
  private openRound: number = 0
  private disposed: boolean = false
  private submitting: boolean = false

  aboutToAppear(): void {
    const platform = this.platform
    const owner = AccountStore.ownerId(platform)
    const current = AccountStore.watching(platform)
    const share = !!this.share && this.share.platform === platform
    this.family = !this.share && this.parent.startsWith('@')
    const listing = this.family ? this.familyCurrent : () => true
    this.source = (): boolean => (share || !!owner) && current() && AccountStore.ownerId(platform) === owner &&
      !!listing && listing()
    const options: TargetAccount[] = []
    for (const p of providers) {
      if (this.family && p.id === platform) continue
      if (!UploadQueue.supports(p.id)) continue
      const accounts = AccountStore.copyRows(p.id, platform, share)
      for (const row of accounts) {
        options.push({ platform: p.id, label: p.label, name: row.title, id: row.id, selected: row.selected,
          current: AccountStore.watching(p.id) })
      }
    }
    this.entries = options
    this.onBackReady((): boolean => {
      if (this.disposed) return false
      if (this.submitting || this.back?.()) return true
      if (!this.browsing && !this.opening) return false
      const target = this.target
      if (!this.choosingSpace && target?.platform === 'ctfile' && this.owner &&
        this.binding?.ownerId === target.id && this.source() && target.current() && this.binding.valid()) {
        if (this.owner.uploadSpace()) this.showTarget(true)
        else {
          // Root verification can still be reconnecting, with its workspace
          // temporarily cleared. Retire that reader before opening the list.
          this.reset()
          this.choose(target)
        }
        return true
      }
      this.reset()
      return true
    })
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.visit = undefined
    this.back = undefined
    this.owner?.close()
  }

  private reset(): void {
    if (this.submitting || this.disposed) return
    this.openRound++
    this.opening = ''
    this.visit = undefined
    this.back = undefined
    this.owner?.close()
    this.owner = undefined
    this.target = undefined
    this.binding = undefined
    this.browsing = false
    this.choosingSpace = false
    this.onBrowse(false)
  }

  // The same reader may browse a different space next. Retire the entire
  // child callback set together, including delayed root errors and commits.
  private showTarget(spaces: boolean): void {
    let visit: TargetVisit
    const active = (): boolean => !this.disposed && this.visit === visit
    visit = {
      select: (row: DriveFile) => { if (active() && spaces) this.selectSpace(row) },
      back: (handler: () => boolean) => { if (active() && !spaces) this.back = handler },
      close: () => { if (active()) this.reset() },
      error: (err: Error) => {
        if (!active()) return
        if (spaces) { this.notify('未能读取目标空间'); return }
        if (err.message === 'space') this.notify('请选择本人可写的网盘空间')
        else if (err.message === 'account') this.notify('无法核实目标账号，请重新登录')
        else if (DriveLogin.expired(err)) this.notify('目标网盘登录已过期')
        else return
        this.reset()
      },
      verify: async (owner: Personal): Promise<void> => {
        if (!active() || spaces) throw new Error('account')
        await this.verify(owner)
        if (!active()) throw new Error('account')
      },
      commit: async (id: string, directory?: DriveFile, path?: DriveFile[]): Promise<void> => {
        if (active() && !spaces) await this.submit(id, directory, path)
      }
    }
    this.back = undefined
    this.visit = visit
    this.choosingSpace = spaces
    this.onBrowse(!spaces)
  }

  private notify(message: string): void {
    if (!this.disposed) this.getUIContext().getPromptAction().showToast({ message })
  }

  private async choose(target: TargetAccount): Promise<void> {
    if (this.disposed || this.browsing || this.opening) return
    const round = ++this.openRound
    const current = (): boolean => !this.disposed && this.openRound === round
    this.opening = target.platform + ':' + target.id
    try {
      if (!this.source() || !target.current()) throw new Error('account')
      const binding = AccountStore.bindCopy(target.platform, target.id, this.platform, !!this.share)
      const owner = await DriveLogin.open(target.platform, binding)
      if (!current() || !this.source() || !target.current() || !binding.valid()) {
        owner?.close()
        throw new Error('account')
      }
      if (!owner) throw new Error('login')
      if (target.platform === 'ctfile') {
        try {
          await owner.connect()
          if (!current() || !this.source() || !target.current() || !binding.valid()) throw new Error('account')
        } catch (err) {
          owner.close()
          throw err as Error
        }
      }
      this.owner = owner
      this.binding = binding
      this.target = target
      this.showTarget(target.platform === 'ctfile')
      this.browsing = true
    } catch {
      if (current()) this.notify('请重新登录网盘后再复制')
    } finally {
      if (current()) this.opening = ''
    }
  }

  private async selectSpace(space: DriveFile): Promise<void> {
    const owner = this.owner
    const binding = this.binding
    const id = space.spaceId
    if (this.submitting || !this.choosingSpace || this.disposed || !owner || binding?.platform !== 'ctfile') return
    if (!space.space || !space.folder || space.readOnly || !id || space.id !== '@ctfile:' + id) {
      this.notify('请选择本人可写的网盘空间')
      return
    }
    this.submitting = true
    this.onPending(true)
    try {
      if (!this.source() || !binding.valid() || !this.target?.current()) throw new Error('account')
      await owner.connect(false, id)
      if (owner.uploadSpace() !== id) throw new Error('space')
      await this.verify(owner)
      if (this.disposed || this.owner !== owner || !this.source() || !this.target?.current() || !binding.valid()) {
        throw new Error('account')
      }
      this.showTarget(false)
    } catch {
      this.notify('未能确认目标空间，请重新选择网盘')
      this.submitting = false
      this.reset()
    } finally {
      this.submitting = false
      if (!this.disposed) this.onPending(false)
    }
  }

  private async verify(owner: Personal): Promise<void> {
    const binding = this.binding
    if (this.disposed || !binding || this.owner !== owner || !binding.valid()) throw new Error('account')
    if (binding.platform === 'ctfile' && !owner.uploadSpace()) throw new Error('space')
    if (this.target?.selected) return
    const subject = await owner.identify()
    if (this.binding !== binding || this.disposed || !AccountStore.verifyCopy(binding, subject)) {
      throw new Error('account')
    }
  }

  private validFamily(): boolean {
    return this.family && !this.share && this.source() && this.selection.length > 0 &&
      this.sourcePaths.length === this.selection.length && this.selection.every((file: DriveFile, index: number) => {
        const path = this.sourcePaths[index]
        return !!path && familyCopyPath(this.platform, path) && copySelection(file, this.platform, path) &&
          (path[0].id === this.parent || this.parent.startsWith(path[0].id + ':d:'))
      })
  }

  // Destination checks proposed names against the chosen writable directory.
  // It never receives an actionable family locator. Submit uses the original
  // read-only rows and revalidates their exact account, space and ancestry.
  private destinationNames(): DriveFile[] {
    if (!this.family) return this.selection
    if (!this.validFamily()) return []
    return this.selection.map((file: DriveFile): DriveFile =>
      ({ id: '', name: file.name, bytes: file.bytes, folder: file.folder, download: '' }))
  }

  private async submit(destination: string, directory?: DriveFile, trail?: DriveFile[]): Promise<void> {
    const owner = this.owner
    const target = this.target
    const binding = this.binding
    if (this.disposed || this.submitting || this.choosingSpace || !owner || !target || !binding) return
    if (!this.source() || !target.current() || !binding.valid()) {
      this.notify('账号已变更，请重新选择文件')
      this.close()
      return
    }
    this.submitting = true
    this.onPending(true)
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const wifi = Queue.options().wifi
      const share = this.share
      if (share && (share.platform !== this.platform || target.platform === this.platform)) throw new Error('请重新选择网盘')
      if (this.sourcePaths.length && this.sourcePaths.length !== this.selection.length) throw new Error('请重新选择原文件')
      if (this.family && (this.platform === target.platform || !this.validFamily())) {
        throw new Error('请重新选择家庭空间文件')
      }
      const sources = this.selection.map((file: DriveFile, index: number): CopySource => {
        const path = this.sourcePaths[index]
        if (share) return createShareCopy(context, share, path ?? this.sharePath, file, Queue.options(), this.source, binding)
        const parent = path ? (path.length ? path[path.length - 1].id : '0') : this.parent
        if (this.family) {
          return file.folder ? new CopyTree(context, this.platform, parent, file, wifi, this.source, binding, undefined, path) :
            new DriveCopy(context, this.platform, parent, file, wifi, this.source, binding, undefined, path)
        }
        return file.folder ? new CopyTree(context, this.platform, parent, file, wifi, this.source, binding) :
          new DriveCopy(context, this.platform, parent, file, wifi, this.source, binding)
      })
      const count = await UploadQueue.copy(context, target.platform, destination, sources, owner.uploadSpace(directory), binding, trail)
      if (count && !this.disposed) {
        touchFeedback()
        this.onQueued(count)
      }
    } catch (err) {
      this.notify((err as Error).message || '无法创建复制任务')
    } finally {
      this.submitting = false
      if (!this.disposed) this.onPending(false)
    }
  }

  build() {
    if (this.browsing && this.owner && this.target && this.visit && this.choosingSpace) {
      SpaceChooser({ owner: this.owner, platform: this.target.platform,
        onSelect: this.visit.select, close: this.visit.close, onError: this.visit.error })
    } else if (this.browsing && this.owner && this.target && this.visit) {
      Destination({ owner: this.owner, platform: this.target.platform, copying: true, selection: this.destinationNames(),
        verifyTarget: this.visit.verify,
        title: this.target.label + (this.target.name ? ' · ' + this.target.name : ''),
        close: this.visit.close, commit: this.visit.commit, onError: this.visit.error, onBackReady: this.visit.back })
    } else {
      Column() {
        Row({ space: 8 }) {
          FileAction({ title: '取消', icon: $r('sys.symbol.xmark'), action: () => {
            if (this.disposed || this.submitting || this.browsing) return
            this.reset()
            this.close()
          } })
          Text('选择目标账号').fontSize(20).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.ink')).layoutWeight(1)
        }.width('100%').height(68)
        Text(this.selection.length + ' 项  ' + (this.selection.some((item: DriveFile) => item.folder) ?
          '合并同名文件夹，跳过同名文件。未能秒传的文件会逐个缓存到本机后上传。' :
          selectionSize(this.selection) + '，未能秒传时会缓存到本机后上传。'))
          .fontColor($r('app.color.muted')).fontSize(14).width('100%').padding({ left: 12, right: 12, bottom: 12 })
        if (!this.entries.length) {
          Text(this.share ? '请先登录其他网盘，再选择目标账号。' : this.platform === 'xunlei' || this.platform === 'c139' ?
            '此网盘暂不支持同盘账号间复制，请先登录其他网盘。' :
            '没有可用的目标账号。请先在“网盘”中登录其他账号。').fontSize(15)
            .fontColor($r('app.color.muted')).margin(24)
        } else {
          List() {
            ForEach(this.entries, (row: TargetAccount) => {
              ListItem() {
                Row({ space: 12 }) {
                  Image(driveIcon(row.platform)).width(36).height(36).borderRadius(8).objectFit(ImageFit.Contain)
                    .accessibilityLevel('no')
                  Column({ space: 2 }) {
                    Text(row.label).fontColor($r('app.color.ink')).fontSize(16)
                    if (row.name) {
                      Text(row.name).fontSize(13).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                        .fontColor($r('app.color.muted'))
                    }
                  }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                  if (this.opening === row.platform + ':' + row.id) {
                    LoadingProgress().width(20).height(20)
                  } else {
                    SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([$r('app.color.files_chevron')])
                  }
                }.width('100%').height(68).padding({ left: 12, right: 12 }).borderRadius(16)
                  .attributeModifier(rowPress).accessibilityGroup(true).onClick(() => this.choose(row))
              }
            }, (row: TargetAccount) => row.platform + ':' + row.id)
          }.width('100%').height(Math.min(this.entries.length, 5) * 68).enabled(!this.opening)
            .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
            .divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 60, endMargin: 12 })
        }
      }.width('100%').padding({ left: 16, right: 16, bottom: 20 })
        .backgroundColor($r('app.color.files_sheet'))
    }
  }
}
