import { sheetMaterial } from '../core/SystemMaterial'
import { pressLight } from '../core/TouchLight'
import { webview } from '@kit.ArkWeb'
import { util } from '@kit.ArkTS'
import { ScanTarget, loginCode, loginOrigin, loginQrScript, frameBox } from './LoginQr'
import { common } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'
import { image } from '@kit.ImageKit'
import { detectBarcode, scanCore, scanBarcode } from '@kit.ScanKit'
import { photoAccessHelper } from '@kit.MediaLibraryKit'
import { Bounds, cropCode, grayFrame } from './CodePixels'

function bounds(code: scanBarcode.ScanResult): Bounds | undefined {
  if (code.scanCodeRect) return code.scanCodeRect
  const points = code.cornerPoints
  if (!points || points.length < 4) return undefined
  const xs = points.map(p => p.x)
  const ys = points.map(p => p.y)
  return { left: Math.min(...xs), top: Math.min(...ys), right: Math.max(...xs), bottom: Math.max(...ys) }
}

interface LoginFrame {
  origin: string
  revision: number
  stamp: string
  deadline: number
}

@Component
export struct WebCode {
  controller: webview.WebviewController = new webview.WebviewController()
  @Prop platform: string = ''
  private expiry: number = -1
  private poll: number = -1
  private frame?: LoginFrame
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
    if (this.expiry !== -1) clearTimeout(this.expiry)
    if (this.poll !== -1) clearTimeout(this.poll)
    this.expiry = -1
    this.poll = -1
    this.frame = undefined
    this.visible = false
    if (!this.saving) this.releaseCodes()
  }

  private releaseCodes(): void {
    for (const code of this.codes) code.release().catch(() => {})
    this.codes = []
    this.index = 0
  }

  private async inspect(gray: ArrayBuffer, width: number, height: number, maps: image.PixelMap[]): Promise<void> {
    const result = await detectBarcode.decodeImage({ byteBuffer: gray, width, height,
      format: detectBarcode.ImageFormat.NV21 }, { scanTypes: [scanCore.ScanType.QR_CODE], enableMultiMode: true })
    // An ambiguous sign-in frame could also contain an app installation code.
    if (this.closed || result.scanResults.length !== 1) return
    const found = result.scanResults[0]
    const box = bounds(found)
    if (!box || !found.originalValue || !loginCode(this.platform, found.originalValue)) return
    const code = cropCode(gray, width, height, box)
    if (!code) return
    const checked = await detectBarcode.decodeImage({ byteBuffer: grayFrame(code.rgba, code.side, code.side),
      width: code.side, height: code.side, format: detectBarcode.ImageFormat.NV21 },
      { scanTypes: [scanCore.ScanType.QR_CODE] })
    if (this.closed || checked.scanResults.length !== 1 || checked.scanResults[0].originalValue !== found.originalValue) return
    maps.push(await image.createPixelMap(code.rgba, { size: { width: code.side, height: code.side },
      srcPixelFormat: image.PixelMapFormat.RGBA_8888, pixelFormat: image.PixelMapFormat.RGBA_8888 }))
  }

  private async fromImage(encoded: string, maps: image.PixelMap[]): Promise<void> {
    if (encoded.length > 800000 || !/^data:image\/png;base64,[A-Za-z0-9+/=]+$/.test(encoded)) return
    const bytes = new util.Base64Helper().decodeSync(encoded.slice(22))
    const source = image.createImageSource(bytes.buffer as ArrayBuffer)
    try {
      const info = await source.getImageInfo()
      if (info.size.width < 40 || info.size.height < 40 || info.size.width > 1536 || info.size.height > 1536) return
      const frame = await source.createPixelMap({ desiredPixelFormat: image.PixelMapFormat.RGBA_8888 })
      try {
        const width = info.size.width & ~1
        const height = info.size.height & ~1
        const data = new ArrayBuffer(width * height * 4)
        await frame.readPixels({ pixels: data, offset: 0, stride: width * 4, region: { x: 0, y: 0, size: { width, height } } })
        await this.inspect(grayFrame(data, width, height), width, height, maps)
      } finally { await frame.release() }
    } finally { await source.release() }
  }

  private async fromPage(box: Bounds, maps: image.PixelMap[]): Promise<void> {
    const ui = this.getUIContext()
    const ctx = ui.getHostContext() as common.UIAbilityContext
    const win = await window.getLastWindow(ctx)
    const rect = ui.getComponentUtils().getRectangleById('cloudWeb')
    const area = frameBox(box, rect.size.width, rect.size.height)
    if (!area || this.closed) return
    const frame = await win.snapshot()
    try {
      const info = await frame.getImageInfo()
      const x = Math.max(0, Math.ceil(rect.windowOffset.x + area.left))
      const y = Math.max(0, Math.ceil(rect.windowOffset.y + area.top))
      const width = Math.min(Math.floor(area.right - area.left), info.size.width - x) & ~1
      const height = Math.min(Math.floor(area.bottom - area.top), info.size.height - y) & ~1
      if (width < 40 || height < 40 || width * height > 6000000) return
      const pixels = new ArrayBuffer(width * height * 4)
      await frame.readPixels({ pixels, offset: 0, stride: width * 4, region: { x, y, size: { width, height } } })
      await this.inspect(grayFrame(pixels, width, height), width, height, maps)
    } finally { await frame.release() }
  }

  private async target(origin: string, version: number, canOpen: boolean, canScan: boolean,
    checking: boolean): Promise<ScanTarget | undefined> {
    const raw = await this.controller.runJavaScript(loginQrScript(origin, canOpen, canScan, checking))
    if (this.closed || this.revision !== version || !raw || raw.length > 825000 ||
      loginOrigin(this.platform, this.controller.getUrl()) !== origin) return undefined
    const value = JSON.parse(raw) as Object
    return (typeof value === 'string' ? JSON.parse(value) : value) as ScanTarget
  }

  private current(frame: LoginFrame): boolean {
    return !this.closed && this.frame === frame && this.revision === frame.revision && Date.now() < frame.deadline &&
      loginOrigin(this.platform, this.controller.getUrl()) === frame.origin
  }

  // The page can expire, consume or replace a QR without navigating. This
  // check neither clicks a control nor takes a snapshot behind the sheet.
  private async verify(frame: LoginFrame): Promise<boolean> {
    try {
      if (!this.current(frame)) return false
      const fresh = await this.target(frame.origin, frame.revision, false, false, true)
      return this.current(frame) && !!fresh?.box && fresh.stamp === frame.stamp
    } catch { return false }
  }

  private watchCode(frame: LoginFrame): void {
    this.poll = setTimeout(async () => {
      const valid = await this.verify(frame)
      if (this.frame !== frame || !this.visible) return
      if (!valid) this.dismiss()
      else this.watchCode(frame)
    }, 2000)
  }

  private async scan(canOpen: boolean, canScan: boolean, maps: image.PixelMap[]): Promise<string> {
    const origin = loginOrigin(this.platform, this.controller.getUrl())
    if (!origin) return ''
    const version = this.revision
    const target = await this.target(origin, version, canOpen, canScan, false)
    if (!target) return ''
    if (target.action) return target.action
    if (!target.box || !target.stamp) return ''
    let confirmed = false
    try {
      if (target.png) {
        try { await this.fromImage(target.png, maps) } catch {}
      }
      if (!maps.length && !this.closed && this.revision === version) await this.fromPage(target.box, maps)
      if (!maps.length) return ''
      // A cross-origin frame hides its internal state. Keep only a brief
      // preview of it and require the same official frame at save time.
      const frame: LoginFrame = { origin, revision: version, stamp: target.stamp,
        deadline: Date.now() + (target.frame ? 15000 : 60000) }
      this.frame = frame
      confirmed = await this.verify(frame)
    } finally {
      if (!confirmed) {
        this.frame = undefined
        for (const map of maps.splice(0)) map.release().catch(() => {})
      }
    }
    return ''
  }

  private async extract(): Promise<void> {
    if (this.saving || this.reading || this.visible || this.closed) return
    this.reading = true
    const maps: image.PixelMap[] = []
    try {
      let open = true
      let scan = true
      const deadline = Date.now() + 10000
      for (let i = 0; !this.closed && i < 22 && Date.now() < deadline; i++) {
        try {
          const action = await this.scan(open, scan, maps)
          if (action === 'open') open = false
          if (action === 'scan') scan = false
        } catch {}
        if (maps.length || this.closed) break
        await new Promise<void>((resolve) => setTimeout(resolve, 420))
      }
      if (this.closed) return
      const frame = this.frame
      if (!maps.length || !frame) {
        this.getUIContext().getPromptAction().showToast({ message: '官网未提供可用的登录二维码' })
        return
      }
      this.codes = maps.splice(0)
      this.visible = true
      this.expiry = setTimeout(() => { if (this.frame === frame) this.dismiss() }, Math.max(0, frame.deadline - Date.now()))
      this.watchCode(frame)
    } finally {
      for (const map of maps) map.release().catch(() => {})
      this.reading = false
    }
  }

  private async save(): Promise<void> {
    const code = this.codes[this.index]
    const frame = this.frame
    if (!code || !frame || this.saving || !this.visible || this.closed) return
    this.saving = true
    try {
      if (!this.current(frame)) { this.dismiss(); return }
      const packer = image.createImagePacker()
      let png: ArrayBuffer
      try {
        png = await packer.packToData(code, { format: 'image/png', quality: 100 })
      } finally { await packer.release() }
      // Do not reserve an album entry until the whole image is ready and the
      // login page still shows the same code. A failed encode leaves no file.
      if (!await this.verify(frame) || !this.visible) { this.dismiss(); return }
      if (!png.byteLength) throw new Error('empty PNG')
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
      const library = photoAccessHelper.getPhotoAccessHelper(ctx)
      const request = photoAccessHelper.MediaAssetChangeRequest.createAssetRequest(
        ctx, photoAccessHelper.PhotoType.IMAGE, 'png')
      request.addResource(photoAccessHelper.ResourceType.IMAGE_RESOURCE, png)
      await library.applyChanges(request)
      this.dismiss()
    } catch {
      if (!this.closed && this.visible) this.getUIContext().getPromptAction().showToast({ message: '未能保存二维码' })
    } finally {
      this.saving = false
      if (!this.visible) this.releaseCodes()
    }
  }

  @Builder
  private preview() {
    Column({ space: 16 }) {
      Text('扫码登录').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
      if (this.codes.length) {
        Image(this.codes[this.index]).width(232).height(232).objectFit(ImageFit.Contain).interpolation(ImageInterpolation.None)
          .backgroundColor(Color.White).draggable(false)
          .accessibilityText('二维码 ' + (this.index + 1))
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
        Text(this.reading ? '正在获取登录码' : '提取二维码').fontSize(14).fontColor($r('app.color.link'))
      }
    }.attributeModifier(pressLight).backgroundColor($r('app.color.surface')).height(40).enabled(!this.reading && !this.saving)
      .onClick(() => this.extract())
      .bindSheet($$this.visible, this.preview(), { systemMaterial: sheetMaterial(), height: SheetSize.FIT_CONTENT, showClose: true,
        onDisappear: () => this.dismiss() })
  }
}
