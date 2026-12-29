import { Personal } from './Personal'
import { RepoExport } from './RepoExport'
import { webview } from '@kit.ArkWeb'
import { picker } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { displaySize } from '../transfers/TransferModel'
import { Link, hostOf, leaf, kind } from '../core/Links'
import { DriveFile, filterFiles } from './Files'
import { ShareSession } from './ShareSession'

@Component
export struct CloudPanel {
  @Prop link: Link
  @Prop web: boolean = false
  onClose: () => void = () => {}
  onDownload: (url: string, name: string) => void = () => {}
  onMedia: (url: string, name: string, preview: boolean) => void = () => {}
  onCopy: (value: string) => void = () => {}
  @State private items: DriveFile[] = []
  @State private stack: DriveFile[] = []
  @State private error: string = ''
  @State private query: string = ''
  @State private domain: string = ''
  @State private busy: boolean = false
  @State private sizeOrder: boolean = false
  @State private reverse: boolean = false
  @State private percent: number = 0
  @State private drive: boolean = false
  @State private info: string = ''
  @State private pending: boolean = false
  @State private mode: string = ''
  @State private text: string = ''
  @State private target?: DriveFile = undefined
  @State private moving?: DriveFile = undefined
  private account?: Personal
  private session?: ShareSession
  private controller: webview.WebviewController = new webview.WebviewController()
  private back: () => boolean = () => this.previous()

  aboutToAppear(): void {
    this.domain = hostOf(this.link.url)
    AppStorage.setOrCreate('cloudBack', this.back)
    if (!this.web) this.load([])
  }

  aboutToDisappear(): void {
    this.account?.close()
    AppStorage.delete('cloudBack')
    this.session?.cancel()
  }

  private previous(): boolean {
    if (this.pending) return true
    if (this.mode) { this.mode = ''; return true }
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
    this.onClose()
    return true
  }

  private async load(path: DriveFile[]): Promise<void> {
    if (this.pending || this.mode) return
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
    const current = new ShareSession(this.link)
    this.session = current
    try {
      const files = await current.list(path.length > 0 ? path[path.length - 1].id : '')
      if (this.session === current && !this.web) this.items = files
    } catch (err) {
      if (this.session === current && !this.web) {
        const reason = (err as Error).message ?? ''
        this.error = /^[\u4e00-\u9fff]/.test(reason) && !reason.includes('://') ? reason : '无法获取目录，请检查网络或打开原网页。'
      }
    } finally {
      if (this.session === current) this.busy = false
    }
  }

  private showWeb(): void {
    if (this.pending) return
    this.session?.cancel()
    this.session = undefined
    this.account?.close()
    this.account = undefined
    this.busy = false
    this.drive = false
    this.mode = ''
    this.moving = undefined
    this.web = true
  }

  private parent(): string {
    return this.stack.length > 0 ? this.stack[this.stack.length - 1].id : '0'
  }

  private nativeDrive(): boolean { return this.link.platform === 'quark' || this.link.platform === 'uc' }

  private openDrive(): void {
    this.account?.close()
    this.account = new Personal(this.link.platform)
    this.web = false
    this.drive = true
    this.stack = []
    this.info = ''
    this.loadDrive([])
  }

  private async loadDrive(path: DriveFile[]): Promise<void> {
    const account = this.account
    if (!account || this.busy) return
    this.busy = true
    this.error = ''
    this.query = ''
    this.stack = path
    this.items = []
    try {
      if (!this.info) {
        await account.connect()
        if (this.account !== account) return
        this.info = (account.name || this.link.label) + (account.total ? '   ' + displaySize(account.used) +
          ' / ' + displaySize(account.total) : '')
      }
      const files = await account.list(this.parent())
      if (this.account === account) this.items = files
    } catch {
      if (this.account === account) this.error = '请在原网页完成登录后重试，或直接在网页管理文件。'
    } finally { if (this.account === account) this.busy = false }
  }

  private prompt(mode: string, target?: DriveFile): void {
    if (this.pending) return
    this.target = target
    this.mode = mode
    this.text = mode === '重命名' && target ? target.name : ''
  }

  private async apply(): Promise<void> {
    if (this.pending) return
    const file = this.target
    const action = this.mode
    const account = this.account
    this.pending = true
    try {
      if (action === '转存' && file && this.session) {
        const dest = new Personal(this.link.platform)
        try { await dest.save(file, this.session.grant(), this.session.shareId, this.session.parent) }
        finally { dest.close() }
        this.getUIContext().getPromptAction().showToast({ message: '已转存到网盘根目录' })
      } else if (account) {
        if (action === '新建文件夹' || action === '重命名') {
          await account.writeName(this.parent(), this.text, file)
        } else if (action === '分享' && file) {
          this.onCopy(await account.share(file, this.text))
        } else if (action === '删除' && file) {
          await account.remove(file)
        } else if (action === '移到这里' && this.moving) {
          await account.move(this.moving, this.parent())
          this.moving = undefined
        } else if (file && (action === '下载' || action === '播放')) {
          const url = await account.direct(file)
          if (action === '播放') this.onMedia(url, file.name, false)
          else this.onDownload(url, file.name)
        }
        if (['新建文件夹', '重命名', '删除', '移到这里'].includes(action)) await this.loadDrive(this.stack)
      }
      this.mode = ''
    } catch (err) {
      const detail = (err as Error).message ?? ''
      this.getUIContext().getPromptAction().showToast({ message: /^[一-鿿]/.test(detail) && !detail.includes('://') ?
        detail : '未能完成操作，请在原网页登录并核对状态' })
    } finally { this.pending = false }
  }

  @Builder
  private operations() {
    Column({ space: 10 }) {
      Text((this.mode === '菜单' ? '' : this.mode + '  ') + (this.target?.name ?? ''))
        .fontSize(15).fontWeight(FontWeight.Medium).maxLines(2)
      if (this.mode === '菜单' && this.target) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(['重命名', '分享', '删除'], (action: string) => {
            Button(action).fontSize(13).backgroundColor(action === '删除' ? '#AD3232' : '#235EDF')
              .margin(4).onClick(() => this.prompt(action, this.target))
          })
          if (!this.target.folder) {
            Button('下载').fontSize(13).margin(4).onClick(() => { this.mode = '下载'; this.apply() })
            if (kind(this.target.name) === 'media') {
              Button('播放').fontSize(13).margin(4).onClick(() => { this.mode = '播放'; this.apply() })
            }
            Button('移动').fontSize(13).margin(4).onClick(() => { this.moving = this.target; this.mode = '' })
          }
        }
      } else if (this.mode === '新建文件夹' || this.mode === '重命名' || this.mode === '分享') {
        TextInput({ text: this.text, placeholder: this.mode === '分享' ? '设置四位提取码，链接 7 天后失效' : '输入名称' })
          .maxLength(this.mode === '分享' ? 4 : 200).onChange((v: string) => { this.text = v })
      } else if (this.mode === '转存') {
        Text('保存到当前网页登录账号的网盘根目录。').fontSize(14)
      } else if (this.mode === '删除') {
        Text('将从个人网盘删除此项及其内容。').fontSize(14).fontColor('#AD3232')
      }
      Row({ space: 12 }) {
        Button('取消').fontColor('#235EDF').backgroundColor('#EFF3FB').onClick(() => { this.mode = '' })
        if (this.mode !== '菜单') {
          Button(this.mode === '分享' ? '创建并复制链接' : '确认' + this.mode).backgroundColor('#235EDF')
            .onClick(() => this.apply())
        }
      }
    }.padding(14).backgroundColor(Color.White).borderRadius(16).width('95%').enabled(!this.pending)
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

  @Builder
  private fileRow(item: DriveFile) {
    Row({ space: 10 }) {
      Text(item.folder ? '目录' : kind(item.name) === 'media' ? '影音' : '文件')
        .fontSize(12).fontColor('#235EDF').padding(9).backgroundColor('#ECF2FF').borderRadius(10)
      Column({ space: 4 }) {
        Text(item.name).fontSize(15).fontColor('#17243A').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (!item.folder) {
          Text(displaySize(item.bytes)).fontSize(12).fontColor('#69768C')
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (this.drive && !this.moving) {
        Button('操作').fontSize(13).fontColor('#235EDF').backgroundColor('#EFF3FB')
          .onClick(() => this.prompt('菜单', item))
      } else if (item.grant) {
        Button('转存').fontSize(13).backgroundColor('#235EDF').onClick(() => this.prompt('转存', item))
      } else if (item.folder) {
        Text('›').fontSize(25).fontColor('#7D879B')
      } else if (item.download) {
        Button('下载').fontSize(13).fontColor('#235EDF').backgroundColor('#E9F0FF')
          .onClick(() => this.onDownload(item.download, item.name))
      } else {
        Button('网页').fontSize(13).backgroundColor('#235EDF').onClick(() => this.showWeb())
      }
    }.padding(13).borderRadius(16).backgroundColor(Color.White).width('100%')
    .onClick(() => {
      if (item.folder) this.load(this.stack.concat([item]))
      else if (this.drive) {
        if (!this.moving) this.prompt('菜单', item)
      } else if (!item.download) this.showWeb()
      else if (kind(item.name) !== 'file') this.onMedia(item.download, item.name, kind(item.name) === 'preview')
      else this.offerDownload(item.download)
    })
  }

  build() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Button('返回').fontColor('#235EDF').backgroundColor(Color.White).onClick(() => this.previous())
        Column({ space: 3 }) {
          Text(this.web ? this.domain : (this.stack.length === 0 ? this.link.label : this.stack[this.stack.length - 1].name))
            .fontSize(16).fontWeight(FontWeight.Bold).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.link.code) {
            Text('复制提取码  ' + this.link.code).fontColor('#235EDF').fontSize(13)
              .onClick(() => this.onCopy(this.link.code))
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        if (this.web) {
          Button('关闭').fontColor('#235EDF').backgroundColor(Color.White).onClick(() => this.onClose())
        } else {
          Button('原网页').fontColor('#235EDF').backgroundColor(Color.White).onClick(() => this.showWeb())
        }
      }.width('100%').padding({ left: 14, right: 14, top: 10 })
      if (this.web) {
        if (this.nativeDrive()) {
          Button('使用当前网页登录状态打开个人网盘').fontSize(13).backgroundColor('#235EDF')
            .onClick(() => this.openDrive())
        }
        if (this.percent < 100) {
          Progress({ value: this.percent, total: 100 }).color('#235EDF').width('100%')
        }
        Web({ src: this.link.url.replace(/^http:\/\//i, 'https://'), controller: this.controller })
          .layoutWeight(1).width('100%').domStorageAccess(true).fileAccess(false).javaScriptAccess(true)
          .mixedMode(MixedMode.None)
          .onProgressChange((event) => { if (event) this.percent = event.newProgress })
          .onPageBegin((event) => { if (event) this.domain = hostOf(event.url) })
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
        if (this.mode) {
          this.operations()
        } else if (this.drive) {
          Row({ space: 6 }) {
            Text(this.moving ? '选择目标目录' : this.info).layoutWeight(1).fontSize(13).fontColor('#63738A')
            if (this.moving) {
              Button('取消').fontSize(13).onClick(() => { this.moving = undefined })
              Button('移到这里').fontSize(13).onClick(() => this.prompt('移到这里', this.moving))
            } else {
              Button('新建文件夹').fontSize(13).onClick(() => this.prompt('新建文件夹'))
            }
          }.width('92%').enabled(!this.busy && !this.pending)
        } else if (this.link.platform === 'github' && !this.link.url.includes('/releases') && !this.link.url.includes('/blob/')) {
          RepoExport({ source: this.link.url, folder: this.stack.length > 0 ? this.parent() : '' })
        }
        Row({ space: 8 }) {
          TextInput({ placeholder: '搜索本目录', text: this.query }).backgroundColor(Color.White).layoutWeight(1)
            .onChange((value: string) => { this.query = value })
          Button(this.sizeOrder ? '大小' : '名称').fontSize(13).backgroundColor('#235EDF')
            .onClick(() => { this.sizeOrder = !this.sizeOrder })
          Button(this.reverse ? '降序' : '升序').fontSize(13).fontColor('#235EDF').backgroundColor(Color.White)
            .onClick(() => { this.reverse = !this.reverse })
        }.padding({ left: 14, right: 14 })
        if (this.busy) {
          LoadingProgress().width(32).height(32).margin({ top: 60 })
        } else if (this.error) {
          Text(this.error).fontSize(15).fontColor('#5A6881').padding(22)
          Button('重新加载').onClick(() => this.load(this.stack))
        } else if (this.items.length === 0) {
          Text('目录为空').fontColor('#69768C').padding(24)
        } else {
          List({ space: 8 }) {
            ForEach(filterFiles(this.items, this.query, this.sizeOrder, this.reverse), (item: DriveFile) => {
              ListItem() { this.fileRow(item) }
            }, (item: DriveFile) => item.id)
          }.enabled(!this.mode && !this.pending).layoutWeight(1).width('100%').padding({ left: 14, right: 14, bottom: 12 })
        }
      }
    }.width('100%').height('100%').backgroundColor('#F4F6FA')
  }
}
