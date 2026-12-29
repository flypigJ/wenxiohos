import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { pasteboard } from '@kit.BasicServicesKit'
import { inbox, LanServer, LanFile, newId } from './LanServer'

const BLUE = '#235EDF'
const INK = '#18243D'
const GRAY = '#60718B'
const SOFT = '#EBF1FF'
const CANVAS = '#F4F6FA'

function span(bytes: number): string {
  if (bytes >= 1024 * 1024) {
    return (bytes / 1024 / 1024).toFixed(1) + ' MB'
  }
  return bytes < 1024 ? bytes.toString() + ' B' : (bytes / 1024).toFixed(1) + ' KB'
}

function multimedia(name: string): boolean {
  return /\.(mp4|m4a|mkv|mp3|mov|webm|flac|ts|wav|aac|ogg|opus)$/i.test(name)
}

@Component
export struct LanPanel {
  onClose: () => void = () => {}
  onPlay: (url: string, title: string) => void = () => {}
  onPreview: (path: string, title: string) => void = () => {}
  @State private link: string = ''
  @State private error: string = ''
  @State private note: string = ''
  @State private output: string = ''
  @State private opening: boolean = false
  @State private sent: LanFile[] = []
  @State private received: LanFile[] = []
  @State private texts: string[] = []
  @State private remaining: number = 0
  private service?: LanServer
  private dir: string = ''
  private timer: number = -1

  aboutToAppear(): void {
    const host = this.getUIContext().getHostContext()
    if (host) {
      this.dir = host.filesDir + '/lan-inbox'
      try {
        this.received = inbox(this.dir)
      } catch {
        this.error = '无法读取收件箱'
      }
    }
  }

  aboutToDisappear(): void {
    this.stop()
  }

  private stop(): void {
    this.service?.stop()
    this.service = undefined
    clearInterval(this.timer)
    this.link = ''
    this.sent = []
    this.output = ''
    this.note = ''
    this.remaining = 0
  }

  private async start(): Promise<void> {
    if (this.opening || this.link.length > 0 || !this.dir) {
      return
    }
    this.opening = true
    this.error = ''
    const service = new LanServer()
    this.service = service
    service.onFile = (item: LanFile) => {
      this.received = [item].concat(this.received)
      this.note = '收到文件 “' + item.name + '”'
    }
    service.onText = (text: string) => {
      this.texts = [text].concat(this.texts.slice(0, 29))
      this.note = '收到新消息'
    }
    service.onStop = () => {
      clearInterval(this.timer)
      this.link = ''
      this.sent = []
      this.output = ''
      this.note = '本次分享已结束'
    }
    try {
      const value = await service.start(this.dir)
      if (service !== this.service) {
        service.stop()
        return
      }
      this.link = value
      this.remaining = 900
      const end = Date.now() + 900000
      this.timer = setInterval(() => {
        this.remaining = Math.max(0, Math.ceil((end - Date.now()) / 1000))
        if (this.remaining === 0) {
          this.stop()
        }
      }, 1000)
    } catch (e) {
      this.stop()
      const reason = (e as Error).message
      this.error = /[\u4e00-\u9fff]/.test(reason) ? reason : '无法启动传输，请检查网络后重试'
    } finally {
      this.opening = false
    }
  }

  private async copy(value: string): Promise<void> {
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, value))
      this.note = '已复制'
    } catch {
      this.error = '无法写入剪贴板'
    }
  }

  private async shareFiles(): Promise<void> {
    const host = this.getUIContext().getHostContext()
    const service = this.service
    if (!host || !service) {
      return
    }
    try {
      const view = new picker.DocumentViewPicker(host)
      const options = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 30
      const selected = await view.select(options)
      const added: LanFile[] = []
      for (const uri of selected) {
        const file = await fs.open(uri, fs.OpenMode.READ_ONLY)
        try {
          const info = await fs.stat(file.fd)
          if (info.isFile()) {
            added.push({ id: newId(), name: file.name, size: info.size, path: uri })
          }
        } finally {
          await fs.close(file)
        }
      }
      if (this.service === service && this.link) {
        this.sent = this.sent.concat(added)
        service.files = this.sent
        this.note = '请在对端点击刷新查看文件'
      }
    } catch {
      this.error = '无法添加所选文件，请检查读取权限'
    }
  }

  private async save(item: LanFile): Promise<void> {
    const host = this.getUIContext().getHostContext()
    if (!host) {
      return
    }
    try {
      const view = new picker.DocumentViewPicker(host)
      const options = new picker.DocumentSaveOptions()
      options.newFileNames = [item.name]
      const selected = await view.save(options)
      if (selected.length > 0) {
        const file = await fs.open(selected[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
        try {
          await fs.copyFile(item.path, file.fd)
          this.note = '文件已导出'
        } finally {
          await fs.close(file)
        }
      }
    } catch {
      this.error = '导出文件失败'
    }
  }

  private remove(item: LanFile): void {
    this.getUIContext().showAlertDialog({
      title: '删除收件箱文件',
      message: '确认删除“' + item.name + '”？此操作不能撤销。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '删除', fontColor: '#B23131',
        action: () => {
          try {
            fs.unlinkSync(item.path)
            this.received = this.received.filter((row: LanFile) => row.id !== item.id)
          } catch {
            this.error = '无法删除文件'
          }
        }
      }
    })
  }

  @Builder
  private Session() {
    Column({ space: 12 }) {
      if (this.link) {
        QRCode(this.link).width(168).height(168).color(INK).backgroundColor(Color.White).margin(8)
        Text('同一局域网内扫码，或复制链接到另一台设备的浏览器')
          .fontSize(14).lineHeight(20).fontColor(GRAY).textAlign(TextAlign.Center)
        Text(Math.floor(this.remaining / 60).toString() + ':' + (this.remaining % 60).toString().padStart(2, '0') +
          ' 后自动关闭').fontColor(BLUE).fontWeight(FontWeight.Medium).fontSize(15)
        Row({ space: 12 }) {
          Button('复制链接').layoutWeight(1).backgroundColor(BLUE).onClick(() => this.copy(this.link))
          Button('关闭分享').layoutWeight(1).backgroundColor(SOFT).fontColor(BLUE).onClick(() => this.stop())
        }
      } else {
        Text('让同一网络里的设备通过浏览器收发文件和文字。')
          .fontSize(17).fontWeight(FontWeight.Medium).fontColor(INK).lineHeight(24)
        Text('仅在可信网络开启。HTTP 传输未加密，持有链接的设备均可访问分享内容。离开页面或满 15 分钟后自动关闭。')
          .fontSize(14).fontColor(GRAY).lineHeight(22)
        Button(this.opening ? '正在开启…' : '开启临时分享').width('100%').backgroundColor(BLUE)
          .enabled(!this.opening).onClick(() => this.start())
      }
    }.padding(18).width('100%').backgroundColor(Color.White).borderRadius(20)
  }

  @Builder
  private Shared() {
    Column({ space: 12 }) {
      Row() {
        Text('分享给对端').fontSize(18).fontColor(INK).fontWeight(FontWeight.Bold).layoutWeight(1)
        Button('添加文件').backgroundColor(SOFT).fontColor(BLUE).fontSize(14).onClick(() => this.shareFiles())
      }
      TextArea({ text: this.output, placeholder: '文字或链接' }).maxLength(4000).height(76)
        .onChange((text: string) => this.output = text)
      Button(this.output.trim() ? '更新分享文字' : '清空分享文字')
        .width('100%').fontColor(BLUE).backgroundColor(SOFT)
        .onClick(() => {
          if (this.service) {
            this.service.text = this.output.trim()
            this.note = '请在对端刷新查看'
          }
        })
      ForEach(this.sent, (item: LanFile) => {
        Row({ space: 12 }) {
          Text(item.name + '  ' + span(item.size)).fontColor(INK).fontSize(14).layoutWeight(1)
          Button('撤回').backgroundColor(CANVAS).fontColor(BLUE).fontSize(14)
            .onClick(() => {
              this.sent = this.sent.filter((row: LanFile) => row.id !== item.id)
              if (this.service) {
                this.service.files = this.sent
              }
            })
        }
      }, (item: LanFile) => item.id)
    }.padding(16).backgroundColor(Color.White).borderRadius(18)
  }

  @Builder
  private Incoming(item: LanFile) {
    Row({ space: 10 }) {
      Column({ space: 4 }) {
        Text(item.name).fontSize(15).fontColor(INK).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(span(item.size)).fontSize(12).fontColor(GRAY)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Button(multimedia(item.name) ? '播放' : '预览').fontSize(14).fontColor(BLUE).backgroundColor(SOFT)
        .onClick(() => {
          this.stop()
          if (multimedia(item.name)) {
            this.onPlay(item.path, item.name)
          } else {
            this.onPreview(item.path, item.name)
          }
        })
      Button('更多').fontSize(14).fontColor(INK).backgroundColor(CANVAS)
        .bindMenu([
          { value: '保存到文件', action: () => this.save(item) },
          { value: '从收件箱删除', action: () => this.remove(item) }
        ])
    }.padding(14).backgroundColor(Color.White).borderRadius(16).width('100%')
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        Button('返回').fontSize(15).fontColor(BLUE).backgroundColor(Color.White).onClick(() => {
          this.stop()
          this.onClose()
        })
        Text('局域网互传').fontSize(22).fontColor(INK).fontWeight(FontWeight.Bold)
      }.width('100%')
      if (this.error || this.note) {
        Text(this.error || this.note).fontSize(14).fontColor(this.error ? '#B23131' : BLUE)
          .maxLines(2).onClick(() => { this.error = ''; this.note = '' })
      }
      List({ space: 12 }) {
        ListItem() { this.Session() }
        if (this.link) {
          ListItem() { this.Shared() }
        }
        ListItem() {
          Text('收件箱').fontSize(19).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 4 })
        }
        if (this.texts.length === 0 && this.received.length === 0) {
          ListItem() { Text('还没有收到文件或消息').fontSize(14).fontColor(GRAY) }
        }
        ForEach(this.texts, (text: string) => {
          ListItem() {
            Row({ space: 12 }) {
              Text(text).fontColor(INK).fontSize(15).maxLines(6).layoutWeight(1).copyOption(CopyOptions.LocalDevice)
              Button('复制').fontSize(14).fontColor(BLUE).backgroundColor(SOFT).onClick(() => this.copy(text))
            }.padding(14).width('100%').borderRadius(16).backgroundColor(Color.White)
          }
        }, (text: string, index: number) => index.toString() + text)
        ForEach(this.received, (item: LanFile) => {
          ListItem() { this.Incoming(item) }
        }, (item: LanFile) => item.id)
      }.layoutWeight(1).width('100%')
    }.width('100%').height('100%').backgroundColor(CANVAS).padding(16)
  }
}
