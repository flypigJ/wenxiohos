import { common } from '@kit.AbilityKit'
import { Backdrop, backdropOf, cardTint, Crop, cropOf, dragCrop, sceneOf, WallAsset, wallAssets, wallFrame, WallScene, zoomCrop } from './Backdrop'
import { BackdropLayer, cardEffect } from './BackdropLayer'
import { WallpaperFile } from './WallpaperFile'
import { IconAction, Sections } from './Controls'
import { pressLight } from './TouchLight'
import { touchFeedback } from './Feedback'

@Component
export struct BackdropEditor {
  initial: Backdrop = backdropOf()
  initialDark: boolean = false
  @Prop screenWidth: number = 360
  @Prop screenHeight: number = 780
  apply: (value: Backdrop) => boolean = () => false
  close: () => void = () => {}
  @State private draft: Backdrop = backdropOf()
  @State private dark: boolean = false
  @State private source: string = ''
  @State private choosing: boolean = false
  @State private failed: boolean = false
  @State private previewWidth: number = 0
  @State private previewHeight: number = 0
  private base: Crop = cropOf()
  private context?: common.UIAbilityContext
  private temporary: WallAsset[] = []
  private decoded: Map<string, boolean> = new Map()
  private closed: boolean = false

  aboutToAppear(): void {
    this.context = this.getUIContext().getHostContext() as common.UIAbilityContext
    this.draft = backdropOf(this.initial)
    this.select(this.initialDark)
  }

  aboutToDisappear(): void {
    this.closed = true
    this.discardUnused([])
  }

  private discardUnused(keep: WallAsset[]): void {
    const context = this.context
    if (!context) return
    for (const file of this.temporary) {
      if (!keep.some((item: WallAsset) => item.name === file.name)) WallpaperFile.remove(context, file)
    }
    this.temporary = this.temporary.filter((file: WallAsset) => keep.some((item: WallAsset) => item.name === file.name))
  }

  private scene(): WallScene { return this.dark ? this.draft.night : this.draft.day }
  private wide(): boolean { return this.screenWidth >= 720 }
  private crop(): Crop { return this.wide() ? this.scene().wide : this.scene().phone }

  private select(dark: boolean): void {
    if (this.choosing) return
    this.dark = dark
    const image = this.scene().image
    this.source = image && this.context ? WallpaperFile.uri(this.context, image) : ''
    this.failed = !!image && (!this.source || this.decoded.get(this.source) === false)
  }

  private update(scene: WallScene): void {
    this.draft = { day: this.dark ? this.draft.day : scene, night: this.dark ? scene : this.draft.night,
      material: this.draft.material, opacity: this.draft.opacity }
  }

  private replace(image?: WallAsset): void {
    const scene = sceneOf()
    scene.image = image
    this.update(scene)
    this.discardUnused(wallAssets(this.draft))
    this.select(this.dark)
  }

  private async choose(): Promise<void> {
    const context = this.context
    if (this.choosing || this.closed || !context) return
    this.choosing = true
    try {
      const image = await WallpaperFile.choose(context)
      if (!image) return
      if (this.closed) { WallpaperFile.remove(context, image); return }
      this.temporary.push(image)
      this.choosing = false
      this.replace(image)
    } catch (error) {
      if (!this.closed) this.getUIContext().getPromptAction().showToast({ message: (error as Error).message || '图片读取失败' })
    } finally { if (!this.closed) this.choosing = false }
  }

  private imageResult(uri: string, success: boolean): void {
    if (this.closed) return
    this.decoded.set(uri, success)
    if (uri === this.source) this.failed = !success
  }

  private save(): void {
    const context = this.context
    if (this.closed || this.choosing || !context) return
    for (const file of wallAssets(this.draft)) {
      const uri = WallpaperFile.uri(context, file)
      const result = this.decoded.get(uri)
      if (!uri || result === false || (!result && this.temporary.some((item: WallAsset) => item.name === file.name))) {
        const mode = this.draft.day.image?.name === file.name ? '浅色' : '深色'
        const warning = !uri || result === false ? '请更换或移除' + mode + '背景' : '请等待' + mode + '背景预览加载完成'
        this.getUIContext().getPromptAction().showToast({ message: warning })
        return
      }
    }
    if (!this.apply(backdropOf(this.draft))) return
    this.closed = true
    this.temporary = []
    touchFeedback()
    this.close()
  }

  private adjust(crop: Crop): void {
    if (!this.source || this.choosing || this.failed) return
    const scene = sceneOf(this.scene())
    if (this.wide()) scene.wide = crop
    else scene.phone = crop
    this.update(scene)
  }

  private zoom(start: Crop, scale: number): void {
    const frame = wallFrame(this.previewWidth, this.previewHeight, this.scene().image, start)
    this.adjust(zoomCrop(start, frame, this.previewWidth, this.previewHeight, scale))
  }

  private drag(event: GestureEvent): void {
    const frame = wallFrame(this.previewWidth, this.previewHeight, this.scene().image, this.base)
    this.adjust(dragCrop(this.base, frame, this.previewWidth, this.previewHeight, event.offsetX, event.offsetY))
  }

  private controls(value: number, material: number): void {
    this.draft = { day: this.draft.day, night: this.draft.night, opacity: Math.round(value), material }
  }

  private translucent(): boolean {
    return this.draft.material === 1 || (this.draft.material === 0 && !!this.source && !this.failed)
  }

  private aspect(): number {
    return this.screenHeight > 0 && this.screenWidth > 0 ? this.screenWidth / this.screenHeight : 0.46
  }

  @Builder
  private sample() {
    Stack({ alignContent: Alignment.Bottom }) {
      BackdropLayer({ scene: this.scene(), uri: this.source, dark: this.dark, wide: this.wide(),
        fullWidth: this.screenWidth, decoded: (url: string) => this.imageResult(url, true),
        failed: (url: string) => this.imageResult(url, false) })
      Column({ space: 10 }) {
        Text('网盘').fontSize(18).fontWeight(FontWeight.Bold).fontColor(this.dark ? '#F1F3F5' : '#191919')
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.folder')).fontSize(18).fontColor([this.dark ? '#8DB7FF' : '#0A59F7'])
          Text('我的资源').fontSize(12).maxLines(1).fontColor(this.dark ? '#F1F3F5' : '#191919')
        }.width('100%').height(40).padding({ left: 10, right: 6 }).borderRadius(12)
          .backgroundColor(cardTint(this.dark, this.translucent() ? this.draft.opacity : 100))
          .backgroundEffect(cardEffect(this.draft.material === 1 && this.draft.opacity < 100))
      }.alignItems(HorizontalAlign.Start).width('100%').padding(10).hitTestBehavior(HitTestMode.None)
      if (this.choosing) { LoadingProgress().width(32).height(32).margin({ bottom: 96 }) }
    }.width(Math.min(266 * this.aspect(), 300)).aspectRatio(this.aspect())
      .borderRadius(22).clip(true).border({ width: 0.5, color: $r('app.color.files_edge') })
      .accessibilityText(this.dark ? '深色背景预览' : '浅色背景预览')
      .onAreaChange((_old: Area, next: Area) => {
        this.previewWidth = Number(next.width)
        this.previewHeight = Number(next.height)
      }).gesture(GestureGroup(GestureMode.Exclusive,
        PinchGesture().onActionStart(() => { this.base = this.crop() })
          .onActionUpdate((event: GestureEvent) => this.zoom(this.base, this.base.zoom * event.scale)),
        PanGesture({ fingers: 1 }).onActionStart(() => { this.base = this.crop() })
          .onActionUpdate((event: GestureEvent) => this.drag(event))))
  }

  @Builder
  private slider(label: string, read: () => number, min: number, max: number, unit: string, change: (n: number) => void) {
    Row({ space: 8 }) {
      Text(label).fontColor($r('app.color.ink')).fontSize(15).maxFontScale(1.3)
      Slider({ value: read(), min, max, step: 1 }).layoutWeight(1).height(42).selectedColor($r('app.color.link'))
        .accessibilityText(label).onChange((n: number) => change(n))
      Text(Math.round(read()) + unit).fontColor($r('app.color.muted')).fontSize(13).textAlign(TextAlign.End)
        .width(48).maxLines(1).maxFontScale(1.2)
    }.width('100%')
  }

  @Builder
  private picture() {
    Column({ space: 12 }) {
      this.sample()
      if (this.failed) {
        Text('图片已不可用，请重新选择').fontColor($r('app.color.danger')).fontSize(13)
      }
      Row({ space: 10 }) {
        Button(this.scene().image ? '更换图片' : '选择图片').height(40).fontSize(15)
          .backgroundColor($r('app.color.soft')).fontColor($r('app.color.link')).attributeModifier(pressLight)
          .onClick(() => { this.choose() })
        if (this.scene().image) {
          IconAction({ glyph: $r('sys.symbol.trash'), label: '移除背景', action: () => this.replace() })
        }
      }.enabled(!this.choosing)
    }.width('100%')
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 10 }) {
        IconAction({ label: '取消', action: () => { this.closed = true; this.close() } })
        Text('背景与材质').layoutWeight(1).fontSize(20).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.ink')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        IconAction({ glyph: $r('sys.symbol.checkmark'), label: '保存', action: () => this.save() }).enabled(!this.choosing)
      }.width('100%').height(48)
      Sections({ labels: ['浅色背景', '深色背景'], selected: this.dark ? 1 : 0, choose: (i: number) => this.select(i === 1) })
      Scroll() {
        Column({ space: 12 }) {
          this.picture()
          if (this.source && !this.failed) {
            Column() {
              this.slider('缩放', () => this.crop().zoom * 100, 100, 300, '%', (v: number) => this.zoom(this.crop(), v / 100))
              this.slider('亮度', () => this.scene().brightness, 30, 150, '%', (v: number) => {
                const scene = sceneOf(this.scene())
                scene.brightness = Math.round(v)
                this.update(scene)
              })
              this.slider('模糊', () => this.scene().blur, 0, 40, '', (v: number) => {
                const scene = sceneOf(this.scene())
                scene.blur = Math.round(v)
                this.update(scene)
              })
              Button('重置构图').height(36).fontSize(14).fontColor($r('app.color.link')).backgroundColor(Color.Transparent)
                .attributeModifier(pressLight).onClick(() => this.adjust(cropOf()))
            }.width('100%').backgroundColor($r('app.color.surface')).borderRadius(20).padding({ left: 16, right: 16, top: 6, bottom: 6 })
          }
          Column({ space: 8 }) {
            Text('卡片材质').fontColor($r('app.color.ink')).fontSize(16).fontWeight(FontWeight.Medium)
            Sections({ labels: ['光感', '磨砂', '实色'], selected: this.draft.material,
              choose: (i: number) => this.controls(this.draft.opacity, i) })
            if (this.translucent()) {
              this.slider('不透明度', () => this.draft.opacity, 55, 100, '%', (v: number) => this.controls(v, this.draft.material))
            }
          }.alignItems(HorizontalAlign.Start).backgroundColor($r('app.color.surface')).borderRadius(20).padding(16).width('100%')
        }.width('100%').padding({ top: 4, bottom: 24 })
      }.layoutWeight(1).width('100%').scrollBar(BarState.Off)
    }.width('100%').height('100%').constraintSize({ maxWidth: 660 }).padding({ left: 16, right: 16, top: 8 })
  }
}
