import { PdfControls } from './PdfControls'
import { displaySize } from '../transfers/TransferModel'
import { TextPreview } from './TextPreview'
import { MediaNotice } from './PlayerControls'
import { fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { IconAction } from '../core/Controls'
import { common, wantConstant, ApplicationStateChangeCallback } from '@kit.AbilityKit'
import { filePreview } from '@kit.PreviewKit'
import { OnlineReader, privateSource, previewError } from './OnlineReader'
import { util } from '@kit.ArkTS'
import { pdfViewManager, PdfView, pdfService } from '@kit.PDFKit'
import { DocumentProgress, DocumentReceipt, INLINE_DOCUMENT_LIMIT, MediaRefresh, MediaSourceTicket, mimeOf, extension, officeFormat, textDocumentName } from './MediaFormat'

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
  onOriginal: (document: DocumentReceipt) => Promise<void> = async () => {}
  document?: DocumentReceipt
  private receipt: DocumentReceipt = {}
  @State private localPath: string = ''
  private followTimer: number = -1
  private foreground: boolean = true
  private stopRenewal?: () => void
  @State private following: boolean = false
  @State private progress: number = 0
  @State private total: number = 0
  @State private nextAction: 'retry' | 'save' | 'open' | 'close' = 'retry'
  @State private pdfReady: boolean = false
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
    onApplicationForeground: () => {
      this.foreground = true
      if (this.following && !this.loading) this.follow()
    },
    onApplicationBackground: () => {
      this.foreground = false
      clearTimeout(this.followTimer)
      this.generation++
      this.cancelRenewal()
      this.reader?.cancel()
    }
  }

  private cancelRenewal(): void {
    const cancel = this.stopRenewal
    this.stopRenewal = undefined
    try { cancel?.() } catch {}
  }

  aboutToAppear(): void {
    const ext = extension(this.title, this.url)
    this.mime = textDocumentName(this.title) ? 'text/plain' : mimeOf(ext)
    this.office = this.mime !== 'text/plain' && officeFormat(ext)
    if (this.document) this.receipt = this.document
    if ((this.receipt.pending || this.receipt.read) && !online(this.url)) this.following = true
    if (online(this.url) || this.document) {
      try { this.context().getApplicationContext().on('applicationStateChange', this.lifecycle) } catch {}
    }
  }

  aboutToDisappear(): void {
    this.disposed = true
    try { this.context().getApplicationContext().off('applicationStateChange', this.lifecycle) } catch {}
    this.cancelRenewal()
    this.reader?.close()
    clearTimeout(this.followTimer)
    this.receipt = {}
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
    if (!this.foreground) throw new Error('cancelled')
    if (this.localPath && this.readReceipt()?.path !== path) throw new Error('changed')
    await filePreview.openPreview(context, { uri, title: this.title, mimeType: this.mime })
    if (this.disposed || !this.valid()) {
      await filePreview.closePreview(context).catch(() => {})
      return
    }
    this.officeOpen = true
    this.watchOffice(context, false, 0)
  }

  private async loadPdf(path: string): Promise<void> {
    this.pdfReady = false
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
    else this.pdfReady = true
  }

  private showDocument(bytes: Uint8Array, partial: boolean): void {
    const document = previewDocument(bytes, partial)
    this.text = document.text
    this.encoding = document.encoding
    this.truncated = document.partial
  }

  private readReceipt(): DocumentProgress | undefined {
    try { return this.receipt.read?.() } catch { return undefined }
  }

  // The transfer belongs to the queue. Leaving this page only ends the
  // observation. Never start or resume a paused task from a timer.
  private follow(): void {
    clearTimeout(this.followTimer)
    if (this.disposed || !this.foreground || !this.following || !this.valid()) return
    const current = this.readReceipt()
    if (current?.state === 'running' || !current && this.receipt.pending) {
      this.progress = current?.received ?? 0
      this.total = current?.total ?? 0
      this.followTimer = setTimeout(() => this.follow(), 600)
      return
    }
    this.following = false
    if (current?.state === 'ready' && current.path) {
      this.localPath = current.path
      this.load()
      return
    }
    this.nextAction = 'close'
    this.status = current?.state === 'paused' ? '下载已暂停，可在传输页继续' :
      current?.state === 'failed' ? '下载失败，可在传输页重试' : '文件或下载任务已变更'
  }

  private async save(open: boolean): Promise<void> {
    if (this.disposed || !this.valid() || !this.canDownload || this.saving || this.following) return
    if (!open && this.receipt.read) {
      const progress = this.readReceipt()
      const feedback = progress?.state === 'paused' ? '下载已暂停，可在传输页继续' :
        progress?.state === 'failed' ? '下载失败，可在传输页重试' :
          progress?.state === 'ready' ? '已下载，可在传输页打开' : progress ? '已加入下载列表' : '文件或下载任务已变更'
      this.getUIContext().getPromptAction().showToast({ message: feedback })
      return
    }
    if (!this.receipt.read && !this.added) {
      try { await this.onOriginal(this.receipt) } catch { return }
    }
    if (this.disposed || !this.valid() || !this.receipt.read) return
    if (open) {
      this.status = ''
      this.following = true
      this.follow()
    } else if (this.nextAction === 'save') this.nextAction = 'close'
  }

  private loadFailure(reason: string): void {
    this.password = ''
    this.passwordRequired = false
    this.status = reason === 'cancelled' ? '预览已暂停' : previewError(reason)
    const canFetch = this.canDownload && (online(this.url) || !this.url && this.cloud) && !this.localPath
    if ((reason === 'limit' || reason === 'range') && canFetch) {
      this.nextAction = this.added && !this.receipt.read ? 'close' : 'open'
      this.status = this.nextAction === 'close' ? '已加入下载列表，可在传输页查看' :
        '需先下载完整文件' + (this.bytes > 0 ? '（' + displaySize(this.bytes) + '）' : '')
    } else if (['office', 'binary', 'archive', 'encoding', 'limit', 'range', 'changed'].includes(reason)) {
      this.nextAction = canFetch && !this.added && reason !== 'changed' ? 'save' : 'close'
    }
  }

  private async load(retry: boolean = false): Promise<void> {
    if (this.loading || this.disposed || this.officeOpen || !this.valid()) return
    const asText = this.mime === 'text/plain'
    const asPdf = this.mime === 'application/pdf'
    const asImage = this.mime.startsWith('image/')
    if (!asText && !asPdf && !asImage && !this.office) return
    this.loading = true
    this.status = ''
    this.nextAction = 'retry'
    let renewed: MediaSourceTicket | undefined = undefined
    const limit = asText ? 2 * 1024 * 1024 : INLINE_DOCUMENT_LIMIT
    try {
      if (this.office && !canIUse('SystemCapability.FileManagement.FilePreview.Core')) throw new Error('office')
      let path = this.localPath || this.url
      if (!path) throw new Error('limit')
      if (this.localPath && this.readReceipt()?.path !== path) throw new Error('changed')
      if (asPdf && this.passwordRequired) {
        await this.loadPdf(this.tmp || path)
        return
      }
      this.clearTemporary()
      if (online(path)) {
        if (!asText && this.bytes > limit) throw new Error('limit')
        const serial = ++this.generation
        const current = (): boolean => !this.disposed && serial === this.generation && this.valid()
        let ticket: MediaSourceTicket = { url: this.url, headers: this.headers, bytes: this.bytes }
        if (retry && this.cloud && this.refresh) {
          renewed = await OnlineReader.renew(this.refresh, current, this.bytes, (cancel: () => void) => {
            if (current()) this.stopRenewal = cancel
            else cancel()
          })
          this.stopRenewal = undefined
          if (!current()) throw new Error('cancelled')
          ticket = renewed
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
        if (!current()) { this.clearTemporary(); throw new Error('cancelled') }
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
      if (!this.disposed) this.loadFailure((err as Error).message)
    } finally {
      this.stopRenewal = undefined
      this.reader?.close()
      try { renewed?.release?.() } catch {}
      this.reader = undefined
      if (!this.disposed) this.loading = false
      else this.clearTemporary()
    }
  }

  private imageFailed(): void {
    if (this.disposed || !this.imagePath) return
    // A local retry can resolve synchronously to the same URI. Remove the
    // failed Image now so the next attempt creates a fresh decoder.
    this.imagePath = ''
    this.zoomTo(1, 0, 0)
    this.status = '图片读取失败'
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
        if (this.canDownload && !this.following && this.nextAction !== 'open' && this.nextAction !== 'save') {
          IconAction({ glyph: this.added ? $r('sys.symbol.checkmark_circle') : $r('sys.symbol.arrow_down_circle'),
            label: this.added ? '已加入下载' : '下载原件', action: () => this.save(false) })
            .enabled(!this.saving && !this.added)
        }
        if (this.localPath || (this.url && (!privateSource(this.url, this.headers, this.cloud) || !online(this.url)))) {
          IconAction({ glyph: $r('sys.symbol.share'), label: '其他应用', action: () => {
            this.getUIContext().showAlertDialog({ title: '允许其他应用读取此文件？', message: this.title,
              primaryButton: { value: '取消', action: () => {} },
              secondaryButton: { value: '打开', action: () => {
                if (this.disposed || !this.valid()) return
                if (this.localPath && this.readReceipt()?.path !== this.localPath) {
                  this.getUIContext().getPromptAction().showToast({ message: '文件或下载任务已变更' })
                  return
                }
                openOutside(this.getUIContext().getHostContext() as common.UIAbilityContext, this.localPath || this.url, this.mime)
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
            .onError(() => this.imageFailed())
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
        } else if (!this.office && !this.mime.startsWith('image/') && !this.loading && !this.status && !this.following) {
          MediaNotice({ document: true, message: '该格式请用其他应用打开', glyph: $r('sys.symbol.doc_text'),
            actionLabel: '' })
        }
        if (this.following) {
          Column({ space: 16 }) {
            if (this.total > 0) {
              Stack() {
                Progress({ value: this.progress, total: this.total, type: ProgressType.Ring })
                  .width(64).height(64).color($r('app.color.link'))
                SymbolGlyph($r('sys.symbol.arrow_down')).fontSize(26).fontColor([$r('app.color.link')])
                  .accessibilityLevel('no')
              }
              Text(displaySize(this.progress) + ' / ' + displaySize(this.total))
                .fontSize(14).fontColor($r('app.color.muted')).textAlign(TextAlign.Center)
            } else {
              LoadingProgress().width(42).height(42).color($r('app.color.link'))
            }
          }.width('80%').constraintSize({ maxWidth: 320 })
        } else if (this.loading || (this.officeOpen && !this.status)) {
          LoadingProgress().width(38).height(38).color($r('app.color.link'))
        } else if (this.status.length > 0) {
          MediaNotice({ message: this.status, document: true, busy: this.saving,
            glyph: this.passwordRequired ? $r('sys.symbol.lock') : this.nextAction === 'open' ?
              $r('sys.symbol.arrow_down_circle') : $r('sys.symbol.exclamationmark_circle'),
            field: this.passwordField,
            actionLabel: this.passwordRequired ? '打开' : this.nextAction === 'open' ? '下载并预览' :
              this.nextAction === 'save' ? '下载原件' : this.nextAction === 'close' ? '返回' : '重试',
            action: () => {
              if (this.nextAction === 'open' || this.nextAction === 'save') this.save(this.nextAction === 'open')
              else if (this.nextAction === 'close') this.onClose()
              else this.load(true)
            } })
            .backgroundColor($r('app.color.surface'))
        }
      }.layoutWeight(1).width('100%').clip(true).backgroundColor($r('app.color.surface'))
      if (this.pdfReady && !this.status) {
        PdfControls({ controller: this.pdf, valid: () => !this.disposed && this.valid() })
      }
    }.width('100%').height('100%').backgroundColor($r('app.color.start_window_background'))
    .onAppear(() => {
      if (this.following) this.follow()
      else this.load()
    })
  }

  @LocalBuilder
  private passwordField() {
    if (this.passwordRequired) {
      TextInput({ text: this.password, placeholder: '文档密码' }).type(InputType.Password)
        .width('100%').height(48).backgroundColor($r('app.color.soft'))
        .enterKeyType(EnterKeyType.Done).accessibilityText('文档密码')
        .maxLength(512).enableAutoFill(false).onChange((text: string) => { this.password = text })
        .onSubmit(() => { this.load() })
    }
  }
}
