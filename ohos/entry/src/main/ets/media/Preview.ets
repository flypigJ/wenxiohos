import { TextPreview } from './TextPreview'
import { pressLight } from '../core/TouchLight'
import { fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { IconAction } from '../core/Controls'
import { common, wantConstant, ApplicationStateChangeCallback } from '@kit.AbilityKit'
import { filePreview } from '@kit.PreviewKit'
import { OnlineReader, privateSource, previewError } from './OnlineReader'
import { util } from '@kit.ArkTS'
import { pdfViewManager, PdfView, pdfService } from '@kit.PDFKit'
import { MediaRefresh, MediaSourceTicket, mimeOf, extension, officeFormat, textDocumentName } from './MediaFormat'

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
  // Sidecar subtitles have their own byte budget and must not be clipped
  // at the limits used for the interactive document view.
  return decodeText(bytes, false).text
}

interface ReadableText {
  text: string
  encoding: string
  partial: boolean
}

function archiveBytes(bytes: Uint8Array): boolean {
  if (bytes[0] === 0x1f && bytes[1] === 0x8b) return true
  if (bytes.length < 4) return false
  const signature = new DataView(bytes.buffer, bytes.byteOffset, 4).getUint32(0)
  return [0x504b0304, 0x504b0506, 0x504b0708, 0x52617221, 0x377abcaf].includes(signature)
}

function decodeText(bytes: Uint8Array, partial: boolean): ReadableText {
  if (archiveBytes(bytes)) throw new Error('archive')
  const decode = (label: string): string => {
    if (!bytes.length) return ''
    return util.TextDecoder.create(label, { fatal: true, ignoreBOM: false })
      .decodeToString(bytes, { stream: partial })
  }
  let encoding = 'UTF-8'
  let content = ''
  const little = bytes[0] === 0xff && bytes[1] === 0xfe
  if (little || (bytes[0] === 0xfe && bytes[1] === 0xff)) {
    if (!partial && bytes.length % 2 !== 0) throw new Error('encoding')
    encoding = little ? 'UTF-16 LE' : 'UTF-16 BE'
    try { content = decode(little ? 'utf-16le' : 'utf-16be') }
    catch { throw new Error('encoding') }
  } else {
    if (bytes.includes(0)) throw new Error('binary')
    try { content = decode('utf-8') }
    catch {
      encoding = 'GBK'
      try { content = decode('gbk') }
      catch { throw new Error('encoding') }
    }
  }
  if (/[\x00-\x08\x0b\x0e-\x1f\x7f]/.test(content)) throw new Error('binary')
  return { text: content.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n'), encoding, partial }
}

function previewDocument(bytes: Uint8Array, partial: boolean): ReadableText {
  const result = decodeText(bytes, partial)
  const value = result.text
  let end = Math.min(250000, value.length)
  let start = 0
  let lines = 1
  for (let i = 0; i < end; i++) {
    if (value.charCodeAt(i) === 10) {
      if (lines === 10000) { end = i; break }
      lines++
      start = i + 1
    } else if (i - start === 12000) {
      end = i
      break
    }
  }
  if (end < value.length) {
    const last = value.charCodeAt(end - 1)
    if (last >= 0xd800 && last <= 0xdbff) end--
    result.text = value.slice(0, end)
    result.partial = true
  }
  return result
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
  headers: Record<string, string> = {}
  bytes: number = 0
  cloud: boolean = false
  valid: () => boolean = () => true
  refresh?: MediaRefresh
  onClose: () => void = () => {}
  @Prop canDownload: boolean = false
  @Prop saving: boolean = false
  @Prop added: boolean = false
  onOriginal: () => void = () => {}
  @State private mime: string = ''
  @State private text: string = ''
  @State private encoding: string = ''
  @State private truncated: boolean = false
  @State private status: string = ''
  @State private imagePath: string = ''
  @State private passwordRequired: boolean = false
  @State private password: string = ''
  @State private imageZoom: number = 1
  @State private shiftX: number = 0
  @State private shiftY: number = 0
  private imageWidth: number = 0
  private imageHeight: number = 0
  private startX: number = 0
  private startY: number = 0
  @State private loading: boolean = false
  onCopyText: (content: string) => void = () => {}
  private startScale: number = 1
  private pdf: pdfViewManager.PdfController = new pdfViewManager.PdfController()
  private pdfStarted: boolean = false
  private reader?: OnlineReader
  private office: boolean = false
  private officeOpen: boolean = false
  private officeTimer: number = -1
  private tmp: string = ''
  private disposed: boolean = false
  private generation: number = 0
  private lifecycle: ApplicationStateChangeCallback = {
    onApplicationForeground: () => {},
    onApplicationBackground: () => {
      this.generation++
      this.reader?.cancel()
    }
  }

  aboutToAppear(): void {
    const ext = extension(this.title, this.url)
    this.mime = textDocumentName(this.title) ? 'text/plain' : mimeOf(ext)
    this.office = this.mime !== 'text/plain' && officeFormat(ext)
    if (online(this.url)) {
      try { this.context().getApplicationContext().on('applicationStateChange', this.lifecycle) } catch {}
    }
  }

  aboutToDisappear(): void {
    this.disposed = true
    try { this.context().getApplicationContext().off('applicationStateChange', this.lifecycle) } catch {}
    this.reader?.close()
    clearTimeout(this.officeTimer)
    this.password = ''
    if (this.officeOpen) filePreview.closePreview(this.context()).catch(() => {})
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

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext
  }

  private async temporary(data?: ArrayBuffer): Promise<string> {
    const ext = extension(this.title, this.url)
    if (!/^[a-z0-9]{1,8}$/.test(ext)) throw new Error('format')
    const path = this.context().cacheDir + '/wenxi-preview-' + util.generateRandomUUID(true) + '.' + ext
    try {
      if (data !== undefined) {
        const file = await fs.open(path, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
        try {
          if (await fs.write(file.fd, data) !== data.byteLength) throw new Error('storage')
        } finally { await fs.close(file) }
      } else {
        const src = await fs.open(this.url, fs.OpenMode.READ_ONLY)
        try {
          const limit = (this.office ? 32 : 256) * 1024 * 1024
          if ((await fs.stat(src.fd)).size > limit) throw new Error('limit')
          await fs.copyFile(src.fd, path)
        } finally { await fs.close(src) }
      }
      if (this.disposed || !this.valid()) throw new Error('cancelled')
      this.tmp = path
      return path
    } catch (err) {
      await fs.unlink(path).catch(() => {})
      throw new Error((err as Error).message)
    }
  }

  private watchOffice(context: common.UIAbilityContext, shown: boolean, attempts: number): void {
    if (this.disposed) return
    this.officeTimer = setTimeout(() => {
      if (this.disposed) return
      filePreview.hasDisplayed(context).then((visible: boolean) => {
        if (this.disposed) return
        if (visible) this.watchOffice(context, true, 0)
        else if (!shown && attempts < 3) this.watchOffice(context, false, attempts + 1)
        else {
          this.officeOpen = false
          if (shown) this.onClose()
          else this.status = previewError('office')
        }
      }).catch(() => {
        if (!this.disposed) {
          this.officeOpen = false
          this.status = previewError('office')
        }
      })
    }, 500)
  }

  private async openOffice(path: string): Promise<void> {
    const context = this.context()
    const uri = displayUri(path)
    if (!await filePreview.canPreview(context, uri)) throw new Error('office')
    if (this.disposed || !this.valid()) return
    await filePreview.openPreview(context, { uri, title: this.title, mimeType: this.mime })
    if (this.disposed || !this.valid()) {
      await filePreview.closePreview(context).catch(() => {})
      return
    }
    this.officeOpen = true
    this.watchOffice(context, false, 0)
  }

  private async loadPdf(path: string): Promise<void> {
    const password = this.password
    this.password = ''
    this.passwordRequired = false
    if (this.pdfStarted) {
      try { this.pdf.releaseDocument() } catch {}
    }
    this.pdfStarted = true
    const result = await this.pdf.loadDocument(path, password)
    if (this.disposed || !this.valid()) {
      try { this.pdf.releaseDocument() } catch {}
      return
    }
    if (result === pdfService.ParseResult.PARSE_ERROR_PASSWORD) {
      this.passwordRequired = true
      this.status = password ? '密码不正确，请重试' : '请输入文档密码'
    } else if (result !== pdfService.ParseResult.PARSE_SUCCESS) this.status = '无法打开此 PDF'
  }

  private showDocument(bytes: Uint8Array, partial: boolean): void {
    const document = previewDocument(bytes, partial)
    this.text = document.text
    this.encoding = document.encoding
    this.truncated = document.partial
  }

  private async load(retry: boolean = false): Promise<void> {
    if (this.loading || this.disposed || this.officeOpen || !this.valid()) return
    const asText = this.mime === 'text/plain'
    const asPdf = this.mime === 'application/pdf'
    const asImage = this.mime.startsWith('image/')
    if (!asText && !asPdf && !asImage && !this.office) return
    this.loading = true
    this.status = ''
    const limit = (asText ? 2 : 32) * 1024 * 1024
    try {
      if (this.office && !canIUse('SystemCapability.FileManagement.FilePreview.Core')) throw new Error('office')
      if (asPdf && this.passwordRequired) {
        await this.loadPdf(this.tmp || this.url)
        return
      }
      this.clearTemporary()
      let path = this.url
      if (online(this.url)) {
        const serial = ++this.generation
        const current = (): boolean => !this.disposed && serial === this.generation && this.valid()
        let ticket: MediaSourceTicket = { url: this.url, headers: this.headers, bytes: this.bytes }
        if (retry && this.cloud && this.refresh) {
          ticket = await OnlineReader.renew(this.refresh, current, this.bytes)
          if (!current()) throw new Error('cancelled')
        }
        const reader = new OnlineReader(ticket.url, ticket.headers, this.cloud, current)
        this.reader = reader
        const block = await reader.read(limit, ticket.bytes, asText ? 0 : -1)
        if (!current()) throw new Error('cancelled')
        if (block.type === 'text/html' && !['html', 'htm'].includes(extension(this.title, this.url))) throw new Error('denied')
        if (asText) {
          this.showDocument(new Uint8Array(block.data), block.total > block.data.byteLength)
          return
        }
        if (!block.data.byteLength) throw new Error('empty')
        path = await this.temporary(block.data)
      } else if (asText) {
        const bytes = await readBytes(path, limit + 1)
        if (!this.disposed && this.valid()) this.showDocument(bytes.subarray(0, limit), bytes.byteLength > limit)
        return
      } else if (!asImage && path.startsWith('file://')) path = await this.temporary()
      if (this.disposed || !this.valid()) return
      if (asImage) this.imagePath = displayUri(path)
      else if (asPdf) await this.loadPdf(path)
      else if (this.office) await this.openOffice(path)
    } catch (err) {
      if (!this.disposed) {
        const reason = (err as Error).message
        this.status = reason === 'cancelled' ? '预览已暂停' : previewError(reason)
      }
    } finally {
      this.reader?.close()
      this.reader = undefined
      if (!this.disposed) this.loading = false
      else this.clearTemporary()
    }
  }

  private zoomTo(scale: number, left: number, top: number): void {
    this.imageZoom = Math.max(1, Math.min(5, scale))
    const dx = this.imageWidth * (this.imageZoom - 1) / 2
    const dy = this.imageHeight * (this.imageZoom - 1) / 2
    this.shiftX = Math.max(-dx, Math.min(dx, left))
    this.shiftY = Math.max(-dy, Math.min(dy, top))
  }

  build() {
    Column() {
      Row({ space: 10 }) {
        IconAction({ action: () => this.onClose() })
        Text(this.title).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          .fontWeight(FontWeight.Bold).fontSize(20).fontColor($r('app.color.ink')).layoutWeight(1)
        if (this.canDownload) {
          IconAction({ glyph: this.added ? $r('sys.symbol.checkmark_circle') : $r('sys.symbol.arrow_down_circle'),
            label: this.added ? '已加入下载' : '下载原件', action: () => this.onOriginal() })
            .enabled(!this.saving && !this.added)
        }
        if (!privateSource(this.url, this.headers, this.cloud) || !online(this.url)) {
          IconAction({ glyph: $r('sys.symbol.share'), label: '其他应用', action: () => {
            this.getUIContext().showAlertDialog({ title: '允许其他应用读取此文件？', message: this.title,
              primaryButton: { value: '取消', action: () => {} },
              secondaryButton: { value: '打开', action: () => {
                openOutside(this.getUIContext().getHostContext() as common.UIAbilityContext, this.url, this.mime)
                  .catch(() => this.getUIContext().getPromptAction().showToast({ message: '未找到可打开该文件的应用' }))
              } } })
          } })
        }
      }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 8 })
      Stack() {
        if (this.mime === 'application/pdf') {
          PdfView({ controller: this.pdf, pageLayout: pdfService.PageLayout.LAYOUT_SINGLE,
            isContinuous: true, pageFit: pdfService.PageFit.FIT_WIDTH, showScroll: true })
            .width('100%').height('100%')
        } else if (this.mime.startsWith('image/') && this.imagePath) {
          Image(this.imagePath).width('100%').height('100%').objectFit(ImageFit.Contain).draggable(false)
            .scale({ x: this.imageZoom, y: this.imageZoom }).translate({ x: this.shiftX, y: this.shiftY })
            .onAreaChange((_old: Area, area: Area) => {
              this.imageWidth = Number(area.width)
              this.imageHeight = Number(area.height)
            })
            .onError(() => { this.status = '图片读取失败' })
            .gesture(GestureGroup(GestureMode.Exclusive,
              PinchGesture().onActionStart(() => { this.startScale = this.imageZoom })
                .onActionUpdate((e: GestureEvent) => this.zoomTo(e.scale * this.startScale, this.shiftX, this.shiftY)),
              PanGesture().onActionStart(() => { this.startX = this.shiftX; this.startY = this.shiftY })
                .onActionUpdate((e: GestureEvent) => this.zoomTo(this.imageZoom, this.startX + e.offsetX, this.startY + e.offsetY)),
              TapGesture({ count: 2 }).onAction(() => this.zoomTo(this.imageZoom > 1 ? 1 : 2, 0, 0))
            ))
        } else if (this.mime === 'text/plain') {
          if (this.encoding && !this.loading && !this.status) {
            TextPreview({ title: this.title, content: this.text, encoding: this.encoding,
              truncated: this.truncated, copy: (content: string) => { if (this.valid()) this.onCopyText(content) } })
          }
        } else if (!this.office && !this.mime.startsWith('image/')) {
          Text('该格式请用其他应用打开').fontColor($r('app.color.muted'))
        }
        if (this.loading || (this.officeOpen && !this.status)) {
          LoadingProgress().width(38).height(38).color($r('app.color.link'))
        } else if (this.status.length > 0) {
          Column({ space: 12 }) {
            Text(this.status).fontColor($r('app.color.ink')).textAlign(TextAlign.Center)
            if (this.passwordRequired) {
              TextInput({ text: this.password, placeholder: '文档密码' }).type(InputType.Password)
                .maxLength(512).enableAutoFill(false).onChange((text: string) => { this.password = text })
                .onSubmit(() => { this.load() })
            }
            Button(this.passwordRequired ? '打开' : '重试').attributeModifier(pressLight)
              .onClick(() => { this.load(true) })
          }.padding(18).margin(16).constraintSize({ maxWidth: 400 })
            .backgroundColor($r('app.color.start_window_background')).borderRadius(16)
        }
      }.layoutWeight(1).width('100%').clip(true).backgroundColor($r('app.color.surface'))
    }.width('100%').height('100%').backgroundColor($r('app.color.start_window_background'))
    .onAppear(() => { this.load() })
  }
}
