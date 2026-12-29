import { pressLight } from './TouchLight'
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
      itemFontColor: ColorMetrics.resourceColor($r('app.color.muted')),
      itemSelectedFontColor: ColorMetrics.resourceColor($r('app.color.ink')),
      buttonBackgroundColor: ColorMetrics.resourceColor($r('app.color.segment_track')),
      itemSelectedBackgroundColor: ColorMetrics.resourceColor($r('app.color.segment_selection')),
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
