import { common } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'
import { image } from '@kit.ImageKit'
import { detectBarcode, scanCore, scanBarcode } from '@kit.ScanKit'
import { photoAccessHelper } from '@kit.MediaLibraryKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { Bounds, cropCode, grayFrame } from './CodePixels'

function bounds(code: scanBarcode.ScanResult): Bounds | undefined {
  if (code.scanCodeRect) return code.scanCodeRect
  const points = code.cornerPoints
  if (!points || points.length < 4) return undefined
  const xs = points.map(p => p.x)
  const ys = points.map(p => p.y)
  return { left: Math.min(...xs), top: Math.min(...ys), right: Math.max(...xs), bottom: Math.max(...ys) }
}

@Component
export struct WebCode {
  @Prop @Watch('dismiss') revision: number = 0
  @State private reading: boolean = false
  @State private saving: boolean = false
  @State private visible: boolean = false
  @State private index: number = 0
  @State private codes: image.PixelMap[] = []
  private closed: boolean = false

  aboutToDisappear(): void {
    this.closed = true
    this.dismiss()
  }

  private dismiss(): void {
    this.visible = false
    if (!this.saving) this.releaseCodes()
  }

  private releaseCodes(): void {
    for (const code of this.codes) code.release().catch(() => {})
    this.codes = []
    this.index = 0
  }

  private async extract(): Promise<void> {
    if (this.saving || this.reading || this.visible) return
    this.reading = true
    const revision = this.revision
    const maps: image.PixelMap[] = []
    try {
      const ui = this.getUIContext()
      const ctx = ui.getHostContext() as common.UIAbilityContext
      const win = await window.getLastWindow(ctx)
      const rect = ui.getComponentUtils().getRectangleById('cloudWeb')
      const frame = await win.snapshot()
      let gray: ArrayBuffer
      let width = 0
      let height = 0
      try {
        const info = await frame.getImageInfo()
        const x = Math.max(0, Math.ceil(rect.windowOffset.x))
        const y = Math.max(0, Math.ceil(rect.windowOffset.y))
        width = Math.min(Math.floor(rect.size.width), info.size.width - x) & ~1
        height = Math.min(Math.floor(rect.size.height), info.size.height - y) & ~1
        if (width < 32 || height < 32 || width * height > 12000000) throw new Error()
        const pixels = new ArrayBuffer(width * height * 4)
        await frame.readPixels({ pixels, offset: 0, stride: width * 4, region: { x, y, size: { width, height } } })
        gray = grayFrame(pixels, width, height)
      } finally {
        await frame.release()
      }
      const detection = await detectBarcode.decodeImage({ byteBuffer: gray, width, height,
        format: detectBarcode.ImageFormat.NV21 }, { scanTypes: [scanCore.ScanType.QR_CODE], enableMultiMode: true })
      for (const result of detection.scanResults) {
        if (this.closed || this.revision !== revision || maps.length >= 4) break
        const box = bounds(result)
        if (!box) continue
        const code = cropCode(gray, width, height, box)
        if (!code) continue
        // Do not offer a clipped, unreadable or different code for saving.
        try {
          const verified = await detectBarcode.decodeImage({ byteBuffer: grayFrame(code.rgba, code.side, code.side),
            width: code.side, height: code.side, format: detectBarcode.ImageFormat.NV21 },
            { scanTypes: [scanCore.ScanType.QR_CODE] })
          if (!result.originalValue || verified.scanResults.length !== 1 ||
            verified.scanResults[0].originalValue !== result.originalValue) continue
        } catch { continue }
        maps.push(await image.createPixelMap(code.rgba, { size: { width: code.side, height: code.side },
          srcPixelFormat: image.PixelMapFormat.RGBA_8888, pixelFormat: image.PixelMapFormat.RGBA_8888 }))
      }
      if (!maps.length) throw new Error()
      if (!this.closed && revision === this.revision) {
        this.codes = maps.splice(0)
        this.visible = true
      }
    } catch {
      if (!this.closed && revision === this.revision) {
        this.getUIContext().getPromptAction().showToast({ message: '未识别到二维码，请放大后重试' })
      }
    } finally {
      for (const map of maps) map.release().catch(() => {})
      this.reading = false
    }
  }

  private async save(): Promise<void> {
    const code = this.codes[this.index]
    if (!code || this.saving || !this.visible) return
    this.saving = true
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
      const library = photoAccessHelper.getPhotoAccessHelper(ctx)
      const uri = await library.createAsset(photoAccessHelper.PhotoType.IMAGE, 'png')
      const file = await fs.open(uri, fs.OpenMode.WRITE_ONLY)
      try {
        const packer = image.createImagePacker()
        try {
          await packer.packToFile(code, file.fd, { format: 'image/png', quality: 100 })
        } finally { await packer.release() }
      } finally { await fs.close(file) }
      this.visible = false
    } catch {
      if (!this.closed) this.getUIContext().getPromptAction().showToast({ message: '未能保存二维码' })
    } finally {
      this.saving = false
      if (!this.visible) this.releaseCodes()
    }
  }

  @Builder
  private preview() {
    Column({ space: 16 }) {
      Text('网页二维码').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
      if (this.codes.length) {
        Image(this.codes[this.index]).width(232).height(232).objectFit(ImageFit.Contain).borderRadius(16)
          .accessibilityText('二维码 ' + (this.index + 1))
        if (this.codes.length > 1) {
          Button('下一个  ' + (this.index + 1) + ' / ' + this.codes.length).enabled(!this.saving)
            .backgroundColor($r('app.color.soft')).fontColor($r('app.color.link'))
            .onClick(() => { this.index = (this.index + 1) % this.codes.length })
        }
        SaveButton({ icon: SaveIconStyle.FULL_FILLED, text: SaveDescription.SAVE_IMAGE, buttonType: ButtonType.Capsule })
          .height(44).enabled(!this.saving).onClick((_event: ClickEvent, result: SaveButtonOnClickResult) => {
            if (result === SaveButtonOnClickResult.SUCCESS) this.save()
          })
      }
    }.padding({ top: 12, bottom: 28 }).width('100%')
  }

  build() {
    Button() {
      Row({ space: 6 }) {
        SymbolGlyph($r('sys.symbol.qrcode')).fontSize(18).fontColor([$r('app.color.link')])
        Text(this.reading ? '识别中' : '提取二维码').fontSize(14).fontColor($r('app.color.link'))
      }
    }.backgroundColor($r('app.color.surface')).height(40).enabled(!this.reading && !this.saving)
      .onClick(() => this.extract())
      .bindSheet($$this.visible, this.preview(), { height: SheetSize.FIT_CONTENT, showClose: true,
        onDisappear: () => this.dismiss() })
  }
}
