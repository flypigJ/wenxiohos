import { pressLight } from './TouchLight'
import { validShareCode } from './Links'
import { ColorMetrics, LengthMetrics, TabSegmentButtonV2, SegmentButtonV2Items, SegmentButtonV2ItemOptions } from '@kit.ArkUI'

@Component
export struct IconAction {
  @Prop glyph: Resource = $r('sys.symbol.chevron_left')
  @Prop label: string = '返回'
  action: () => void = () => {}

  build() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(this.glyph).fontSize(21).fontColor([$r('app.color.ink')])
    }.attributeModifier(pressLight).width(40).height(40).backgroundColor($r('app.color.surface'))
      .accessibilityText(this.label).onClick(() => this.action())
  }
}

@Component
export struct Sections {
  @Prop labels: string[] = []
  // Player controls sit on a dark surface even when app resources resolve in light mode.
  @Prop darkSurface: boolean = false
  @Prop selected: number = 0
  choose: (index: number) => void = () => {}

  private segments(): SegmentButtonV2Items {
    const items: SegmentButtonV2ItemOptions[] = []
    for (const label of this.labels) items.push({ text: label })
    return new SegmentButtonV2Items(items)
  }

  build() {
    TabSegmentButtonV2({ items: this.segments(), selectedIndex: this.selected,
      buttonMinHeight: LengthMetrics.vp(40), buttonPadding: LengthMetrics.vp(2),
      itemMinHeight: LengthMetrics.vp(36), itemMaxFontScale: 1.3,
      buttonBorderRadius: LengthMetrics.vp(22), itemBorderRadius: LengthMetrics.vp(20),
      itemFontSize: LengthMetrics.fp(14), itemSelectedFontSize: LengthMetrics.fp(14),
      itemSelectedFontWeight: FontWeight.Medium, itemFontWeight: FontWeight.Regular,
      itemFontColor: ColorMetrics.resourceColor(this.darkSurface ? '#B3B3B3' : $r('app.color.muted')),
      itemSelectedFontColor: ColorMetrics.resourceColor(this.darkSurface ? '#F1F3F5' : $r('app.color.ink')),
      buttonBackgroundColor: ColorMetrics.resourceColor(this.darkSurface ? '#242426' : $r('app.color.segment_track')),
      itemSelectedBackgroundColor: ColorMetrics.resourceColor(this.darkSurface ? '#545457' : $r('app.color.segment_selection')),
      $selectedIndex: (index: number) => this.choose(index) }).width('100%')
  }
}

@Component
export struct EmptyList {
  @Prop glyph: Resource = $r('sys.symbol.folder')
  @Prop label: string = ''

  build() {
    Column({ space: 12 }) {
      SymbolGlyph(this.glyph).fontColor([$r('app.color.muted')]).fontSize(44)
      Text(this.label).fontSize(15).fontColor($r('app.color.muted')).textAlign(TextAlign.Center)
    }.width('100%').padding({ top: 40, bottom: 40, left: 16, right: 16 })
  }
}

@CustomDialog
export struct ShareCodeDialog {
  controller?: CustomDialogController
  platform: string = ''
  label: string = ''
  original: string = ''
  commit: (code: string) => void = () => {}
  @State private draft: string = ''

  aboutToAppear(): void { this.draft = this.original }

  private valid(): boolean {
    const value = this.draft.trim()
    return !value || validShareCode(this.platform, value)
  }

  private submit(): void {
    if (!this.valid()) return
    this.controller?.close()
    this.commit(this.draft.trim())
  }

  build() {
    Column({ space: 8 }) {
      Text(this.label + '提取码').fontWeight(FontWeight.Bold).fontSize(20)
        .fontColor($r('app.color.ink')).margin({ top: 14, bottom: 8 })
      TextInput({ text: this.draft, placeholder: '请输入提取码' })
        .maxLength(129).defaultFocus(true).enableAutoFill(false).enterKeyType(EnterKeyType.Done)
        .width('86%').accessibilityText('分享提取码')
        .onChange((value: string) => { this.draft = value }).onSubmit(() => this.submit())
      Text(this.valid() ? '只修改这条解析结果，保留收藏中的提取码。' : '请核对提取码的长度和字符。')
        .width('86%').fontSize(13).fontColor(this.valid() ? $r('app.color.muted') : $r('app.color.danger'))
      Row() {
        Button('取消').attributeModifier(pressLight).fontSize(16).fontColor($r('app.color.link')).backgroundColor(Color.Transparent)
          .layoutWeight(1).onClick(() => this.controller?.close())
        Divider().vertical(true).height(20).color($r('app.color.files_edge'))
        Button(this.draft.trim() ? '确定' : '不使用提取码').attributeModifier(pressLight).fontSize(16)
          .fontColor($r('app.color.link')).backgroundColor(Color.Transparent)
          .layoutWeight(1).enabled(this.valid()).onClick(() => this.submit())
      }.height(44).width('100%')
    }.width('100%').padding({ bottom: 8, left: 8, right: 8 })
  }
}

@CustomDialog
export struct FavoriteNameDialog {
  controller?: CustomDialogController
  original: string = ''
  fallback: string = ''
  commit: (name: string) => void = () => {}
  @State private draft: string = ''

  aboutToAppear(): void { this.draft = this.original }

  private submit(): void {
    if (this.draft.trim() === this.original) return
    this.controller?.close()
    this.commit(this.draft.trim())
  }

  build() {
    Column({ space: 8 }) {
      Text('收藏名称').fontWeight(FontWeight.Bold).fontSize(20)
        .fontColor($r('app.color.ink')).margin({ top: 14, bottom: 8 })
      TextInput({ text: this.draft, placeholder: this.fallback })
        .showUnderline(true).maxLength(80).defaultFocus(true).enterKeyType(EnterKeyType.Done)
        .width('86%').backgroundColor(Color.Transparent).padding({ left: 0, right: 0 })
        .onChange((value: string) => { this.draft = value }).onSubmit(() => this.submit())
      Row() {
        Button('取消').attributeModifier(pressLight).fontSize(16).fontColor($r('app.color.link')).backgroundColor(Color.Transparent)
          .layoutWeight(1).onClick(() => this.controller?.close())
        Divider().vertical(true).height(20).color($r('app.color.files_edge'))
        Button(this.draft.trim() ? '保存' : '恢复默认').attributeModifier(pressLight).fontSize(16)
          .fontColor($r('app.color.link')).backgroundColor(Color.Transparent)
          .layoutWeight(1).enabled(this.draft.trim() !== this.original).onClick(() => this.submit())
      }.height(44).width('100%')
    }.width('100%').padding({ bottom: 8, left: 8, right: 8 })
  }
}
