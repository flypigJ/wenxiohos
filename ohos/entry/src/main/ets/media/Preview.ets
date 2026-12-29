import { pressLight } from '../core/TouchLight'
import { fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { IconAction } from '../core/Controls'
import { common, wantConstant } from '@kit.AbilityKit'
import { http } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { pdfViewManager, PdfView, pdfService } from '@kit.PDFKit'
import { mimeOf, extension } from './MediaFormat'

export function online(path: string): boolean {
  return path.startsWith('https://') || path.startsWith('http://')
}

export function displayUri(path: string): string {
  return path.startsWith('/') ? fileUri.getUriFromPath(path) : path
}

export async function openOutside(context: common.UIAbilityContext, path: string, type: string): Promise<void> {
  await context.startAbility({
    action: 'ohos.want.action.viewData',
    uri: displayUri(path),
    type: type,
    flags: online(path) ? 0 : wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION
  })
}

export function decodeBytes(bytes: Uint8Array): string {
  let encoding = 'utf-8'
  if (bytes.length >= 2 && bytes[0] === 255 && bytes[1] === 254) {
    encoding = 'utf-16le'
  } else if (bytes.length >= 2 && bytes[0] === 254 && bytes[1] === 255) {
    encoding = 'utf-16be'
  }
  return util.TextDecoder.create(encoding).decodeToString(bytes)
}

export async function readBytes(path: string, cap: number): Promise<Uint8Array> {
  const file = await fs.open(path, fs.OpenMode.READ_ONLY)
  try {
    const size = Math.min(cap, (await fs.stat(file.fd)).size)
    if (size === 0) {
      return new Uint8Array(0)
    }
    const buf = new ArrayBuffer(size)
    const length = await fs.read(file.fd, buf)
    return new Uint8Array(buf, 0, length)
  } finally {
    await fs.close(file)
  }
}

@Component
export struct DocumentPreview {
  @Prop url: string
  @Prop title: string
  onClose: () => void = () => {}
  @State private mime: string = ''
  @State private text: string = ''
  @State private status: string = ''
  @State private imageZoom: number = 1
  @State private loading: boolean = false
  @State private font: number = 16
  private startScale: number = 1
  private pdf: pdfViewManager.PdfController = new pdfViewManager.PdfController()
  private request?: http.HttpRequest
  private tmp: string = ''
  private disposed: boolean = false

  aboutToAppear(): void {
    this.mime = mimeOf(extension(this.title, this.url))
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.request?.destroy()
    if (this.mime === 'application/pdf') {
      try { this.pdf.releaseDocument() } catch (_) {}
    }
    this.clearTemporary()
  }

  private clearTemporary(): void {
    if (this.tmp.length > 0) {
      fs.unlink(this.tmp).catch(() => {})
      this.tmp = ''
    }
  }

  private async load(): Promise<void> {
    if (this.mime !== 'text/plain' && this.mime !== 'application/pdf') {
      return
    }
    this.loading = true
    const asText = this.mime === 'text/plain'
    const limit = asText ? 1024 * 1024 : 24 * 1024 * 1024
    try {
      let path = this.url
      let data: Uint8Array | undefined
      if (online(this.url)) {
        const client = http.createHttp()
        this.request = client
        const headers: Record<string, string> = {}
        if (asText) {
          headers['Range'] = 'bytes=0-1048575'
        }
        const reply = await client.request(this.url, {
          expectDataType: http.HttpDataType.ARRAY_BUFFER,
          maxLimit: limit,
          header: headers,
          connectTimeout: 10000,
          readTimeout: 30000
        })
        if (reply.responseCode !== 200 && reply.responseCode !== 206) {
          throw new Error('HTTP ' + reply.responseCode.toString())
        }
        data = new Uint8Array(reply.result as ArrayBuffer)
      } else if (asText) {
        data = await readBytes(path, limit)
      }
      if (this.disposed) {
        return
      }
      if (asText && data !== undefined) {
        this.text = decodeBytes(data) + (data.length === limit ? '\n\n仅显示前 1 MiB' : '')
      } else if (!asText) {
        if (data !== undefined || path.startsWith('file://')) {
          this.tmp = (this.getUIContext().getHostContext() as common.UIAbilityContext).cacheDir +
            '/wenxi_' + Date.now().toString() + '.pdf'
          if (data !== undefined) {
            const file = await fs.open(this.tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC)
            try {
              await fs.write(file.fd, data.buffer)
            } finally {
              await fs.close(file)
            }
          } else {
            const src = await fs.open(path, fs.OpenMode.READ_ONLY)
            try {
              await fs.copyFile(src.fd, this.tmp)
            } finally {
              await fs.close(src)
            }
          }
          path = this.tmp
        }
        if (!this.disposed) {
          const result = await this.pdf.loadDocument(path)
          if (result !== pdfService.ParseResult.PARSE_SUCCESS) {
            this.status = result === pdfService.ParseResult.PARSE_ERROR_PASSWORD ?
              '此文档需要密码，请用其他应用打开' : 'PDF 载入失败'
          }
        }
      }
    } catch (_) {
      if (!this.disposed) {
        this.status = online(this.url) ? '在线预览失败，请下载后打开' : '无法读取文件，请检查访问权限'
      }
    } finally {
      if (!this.disposed) {
        this.request?.destroy()
        this.request = undefined
        this.loading = false
      } else {
        this.clearTemporary()
      }
    }
  }

  build() {
    Column() {
      Row({ space: 10 }) {
        IconAction({ action: () => this.onClose() })
        Text(this.title).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          .fontWeight(FontWeight.Bold).fontSize(20).fontColor($r('app.color.ink')).layoutWeight(1)
        Button('其他应用').attributeModifier(pressLight).fontSize(14).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft'))
          .onClick(() => {
            this.getUIContext().showAlertDialog({ title: '允许其他应用读取此文件？', message: this.title,
              primaryButton: { value: '取消', action: () => {} },
              secondaryButton: { value: '打开', action: () => {
                openOutside(this.getUIContext().getHostContext() as common.UIAbilityContext, this.url, this.mime)
                  .catch(() => this.getUIContext().getPromptAction().showToast({ message: '未找到可打开该文件的应用' }))
              } } })
          })
      }.width('100%').padding(12)
      Stack() {
        if (this.mime === 'application/pdf') {
          PdfView({ controller: this.pdf, pageLayout: pdfService.PageLayout.LAYOUT_SINGLE,
            isContinuous: true, pageFit: pdfService.PageFit.FIT_WIDTH, showScroll: true })
            .width('100%').height('100%')
        } else if (this.mime.startsWith('image/')) {
          Image(displayUri(this.url)).width('100%').height('100%').objectFit(ImageFit.Contain)
            .scale({ x: this.imageZoom, y: this.imageZoom })
            .onError(() => { this.status = '图片读取失败' })
            .gesture(GestureGroup(GestureMode.Exclusive,
              PinchGesture().onActionStart(() => { this.startScale = this.imageZoom })
                .onActionUpdate((e: GestureEvent) => { this.imageZoom = Math.max(1, Math.min(5, e.scale * this.startScale)) }),
              TapGesture({ count: 2 }).onAction(() => { this.imageZoom = this.imageZoom > 1 ? 1 : 2 })
            ))
        } else if (this.mime === 'text/plain') {
          Column() {
            Scroll() {
              Text(this.text).fontSize(this.font).fontColor($r('app.color.ink')).width('100%').padding(18)
                .lineHeight(this.font * 1.65).copyOption(CopyOptions.LocalDevice)
            }.layoutWeight(1).align(Alignment.TopStart)
            Row({ space: 14 }) {
              Button('缩小').attributeModifier(pressLight).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft')).onClick(() => {
                this.font = Math.max(12, this.font - 2)
              })
              Text(this.font.toString()).fontColor($r('app.color.ink'))
              Button('放大').attributeModifier(pressLight).fontColor($r('app.color.link')).backgroundColor($r('app.color.soft')).onClick(() => {
                this.font = Math.min(32, this.font + 2)
              })
            }.padding(12)
          }.height('100%')
        } else {
          Text('该格式请用其他应用打开').fontColor($r('app.color.muted'))
        }
        if (this.loading) {
          LoadingProgress().width(38).height(38).color('#0A59F7')
        } else if (this.status.length > 0) {
          Text(this.status).padding(18).fontColor($r('app.color.ink')).backgroundColor($r('app.color.start_window_background')).borderRadius(16)
        }
      }.layoutWeight(1).width('100%').clip(true).backgroundColor($r('app.color.surface'))
    }.width('100%').height('100%').backgroundColor($r('app.color.start_window_background'))
    .onAppear(() => { this.load() })
  }
}
