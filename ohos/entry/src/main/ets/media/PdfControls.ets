import { pdfService, pdfViewManager } from '@kit.PDFKit'
import { IconAction } from '../core/Controls'
import { pressLight } from '../core/TouchLight'

// API 18 has no unregister method. The controller retains this bridge only,
// so detaching it also invalidates a queued event after the page is reopened.
class PdfEvents {
  page?: (index: number) => void
  scale?: (zoom: number) => void

  listen(controller: pdfViewManager.PdfController): void {
    controller.registerPageChangedListener((index: number) => { this.page?.(index) })
    controller.registerScaleChangedListener((zoom: number) => { this.scale?.(zoom) })
  }
}

@Component
export struct PdfControls {
  controller?: pdfViewManager.PdfController
  valid: () => boolean = () => true
  private events?: PdfEvents
  private editing: boolean = false
  private changed: boolean = false
  @State private count: number = 0
  @State private page: number = 1
  @State private draft: string = '1'
  @State private zoom: number = 1
  @State private fitted: number = 1

  aboutToAppear(): void {
    const controller = this.controller
    if (!controller || !this.valid()) return
    const events = new PdfEvents()
    this.events = events
    events.page = (index: number) => {
      if (!this.valid() || !Number.isInteger(index) || index < 0 || index >= this.count) return
      this.page = index + 1
      if (!this.editing) this.draft = String(this.page)
    }
    events.scale = (zoom: number) => this.observeZoom(zoom)
    try {
      this.count = controller.getPageCount()
      events.page(controller.getPageIndex())
      this.observeZoom(controller.getPageZoom())
      events.listen(controller)
    } catch {
      this.count = 0
      this.detach()
    }
  }

  aboutToDisappear(): void {
    this.detach()
  }

  private detach(): void {
    if (this.events) {
      this.events.page = undefined
      this.events.scale = undefined
      this.events = undefined
    }
    this.editing = false
    this.changed = false
  }

  private go(value: number): void {
    if (!this.events || !this.controller || !this.valid() || !this.count) return
    const target = Math.max(1, Math.min(this.count, value))
    if (Number.isSafeInteger(target) && target !== this.page) {
      const previous = this.page
      this.page = target
      try {
        this.controller.goToPage(target - 1)
      } catch { this.page = previous }
    }
    this.changed = false
    this.draft = String(this.page)
  }

  private edit(value: string): void {
    this.changed = true
    this.draft = value
  }

  private submit(): void {
    if (!this.events || !this.valid()) return
    if (this.changed && /^\d+$/.test(this.draft)) this.go(Number(this.draft))
    else {
      this.changed = false
      this.draft = String(this.page)
    }
  }

  private observeZoom(zoom: number): void {
    if (!this.events || !this.valid() || !Number.isFinite(zoom) || zoom < 0.1 || zoom > 10) return
    // The parent can release the document before this child's disappearance.
    try {
      if (this.controller?.getPageFit() === pdfService.PageFit.FIT_WIDTH) this.fitted = zoom
      this.zoom = zoom
    } catch {}
  }

  private minimum(): number { return Math.max(0.1, this.fitted * 0.5) }
  private maximum(): number { return Math.min(10, this.fitted * 5) }

  private resize(direction: number): void {
    const controller = this.controller
    if (!this.events || !controller || !this.valid()) return
    try {
      if (direction === 0) {
        controller.setPageFit(pdfService.PageFit.FIT_WIDTH)
      } else {
        // The buttons step in quarters of fit width. Pinching can move
        // outside that range, so never reverse the requested direction.
        const next = Math.max(this.minimum(), Math.min(this.maximum(), this.zoom + direction * this.fitted / 4))
        if ((next - this.zoom) * direction <= 0) return
        controller.setPageZoom(next)
      }
      this.observeZoom(controller.getPageZoom())
    } catch {}
  }

  build() {
    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceAround, alignItems: ItemAlign.Center }) {
      if (this.count > 0) {
        Row({ space: 4 }) {
          IconAction({ label: '上一页', glyph: $r('sys.symbol.chevron_left'), action: () => this.go(this.page - 1) })
            .enabled(this.page > 1)
          TextInput({ text: this.draft }).type(InputType.Number).selectAll(true).enterKeyType(EnterKeyType.Done)
            .enableAutoFill(false).maxLength(10).textAlign(TextAlign.Center).fontSize(15).maxFontScale(1.4)
            .width(Math.min(88, Math.max(44, 12 * String(this.count).length + 12))).height(36)
            .padding({ left: 5, right: 5 }).fontColor($r('app.color.ink')).backgroundColor($r('app.color.soft'))
            .accessibilityText('跳转页码，共' + this.count + '页')
            .onChange((value: string) => this.edit(value)).onSubmit(() => this.submit())
            .onEditChange((editing: boolean) => {
              this.editing = editing
              if (!editing) this.submit()
            })
          Text('/ ' + this.count).fontSize(14).maxFontScale(1.4).fontColor($r('app.color.muted'))
            .maxLines(1).accessibilityLevel('no')
          IconAction({ label: '下一页', glyph: $r('sys.symbol.chevron_right'), action: () => this.go(this.page + 1) })
            .enabled(this.page < this.count)
        }.height(44)
        Row({ space: 4 }) {
          IconAction({ label: '缩小', glyph: $r('sys.symbol.minus_magnifyingglass'), action: () => this.resize(-1) })
            .enabled(this.zoom > this.minimum())
          IconAction({ label: '放大', glyph: $r('sys.symbol.plus_magnifyingglass'), action: () => this.resize(1) })
            .enabled(this.zoom < this.maximum())
          Button('适宽').attributeModifier(pressLight).height(40).padding({ left: 10, right: 10 })
            .fontSize(15).maxFontScale(1.4).fontColor($r('app.color.link')).backgroundColor(Color.Transparent)
            .accessibilityText('适应宽度').onClick(() => this.resize(0))
        }.height(44)
      }
    }.width('100%').padding({ left: 8, right: 8, top: 2, bottom: 2 })
  }
}
