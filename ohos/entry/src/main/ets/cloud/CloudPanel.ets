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
  private session?: ShareSession
  private controller: webview.WebviewController = new webview.WebviewController()
  private back: () => boolean = () => this.previous()

  aboutToAppear(): void {
    this.domain = hostOf(this.link.url)
    AppStorage.setOrCreate('cloudBack', this.back)
    if (!this.web) this.load([])
  }

  aboutToDisappear(): void {
    AppStorage.delete('cloudBack')
    this.session?.cancel()
  }

  private previous(): boolean {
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
    this.session?.cancel()
    this.web = true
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
      if (item.folder) {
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
      else if (!item.download) this.showWeb()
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
        if (this.percent < 100) {
          Progress({ value: this.percent, total: 100 }).color('#235EDF').width('100%')
        }
        Web({ src: this.link.url, controller: this.controller })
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
          }.layoutWeight(1).width('100%').padding({ left: 14, right: 14, bottom: 12 })
        }
      }
    }.width('100%').height('100%').backgroundColor('#F4F6FA')
  }
}
