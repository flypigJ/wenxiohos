import { pressLight, fixedLight, supportsPressLight } from '../core/TouchLight'

// By-value @Builder arguments would freeze the button label and selection on
// first render. Each control tracks its own one-way props, including in ForEach.
@Component
export struct MediaAction {
  @Prop label: string = '重试'
  action: () => void = () => {}

  build() {
    Button(this.label, { type: ButtonType.Capsule })
      .attributeModifier(supportsPressLight() ? fixedLight : pressLight)
      .backgroundColor('#0A59F7').fontColor(Color.White).height(44).fontSize(16)
      .padding({ left: 24, right: 24 }).constraintSize({ minWidth: 124 })
      .onClick(() => this.action())
  }
}

@Component
export struct MediaNotice {
  @Prop message: string
  @Prop document: boolean = false
  @Prop glyph: Resource = $r('sys.symbol.exclamationmark_circle')
  @Prop actionLabel: string = '重试'
  @Prop busy: boolean = false
  @BuilderParam field: () => void = this.noField
  action: () => void = () => {}

  @Builder
  private noField() {}

  build() {
    Scroll() {
      Column({ space: 16 }) {
        SymbolGlyph(this.glyph).fontSize(44)
          .fontColor([this.document ? $r('app.color.muted') : '#B3FFFFFF']).accessibilityLevel('no')
        Text(this.message).fontSize(16).textAlign(TextAlign.Center)
          .fontColor(this.document ? $r('app.color.ink') : '#F2FFFFFF')
        this.field()
        if (this.actionLabel) {
          MediaAction({ label: this.actionLabel, action: this.action }).enabled(!this.busy)
        }
      }.width('100%').constraintSize({ maxWidth: 372 }).padding({ left: 16, right: 16, top: 12, bottom: 12 })
    }.scrollBar(BarState.Auto).align(Alignment.Center).width('100%').height('100%')
  }
}

@Component
export struct PlayerLabel {
  @Prop label: string
  @Prop selected: boolean = false
  action: () => void = () => {}

  build() {
    Button(this.label, { type: ButtonType.Capsule }).height(44).constraintSize({ minWidth: 44 })
      .fontColor(this.selected ? '#98BBFF' : Color.White).fontSize(14).fontWeight(FontWeight.Medium)
      .padding({ left: 8, right: 8 }).backgroundColor(Color.Transparent)
      .attributeModifier(supportsPressLight() ? fixedLight : pressLight)
      .accessibilityText(this.label).accessibilitySelected(this.selected).onClick(() => this.action())
  }
}

@Component
export struct PlayerIcon {
  @Prop label: string
  @Prop glyph: Resource
  @Prop selected: boolean = false
  @Prop available: boolean = true
  @Prop fixed: boolean = false
  action: () => void = () => {}

  build() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(this.glyph).fontSize(22).fontColor([Color.White])
    }.attributeModifier(this.fixed && supportsPressLight() ? fixedLight : pressLight).width(44).height(44)
      .accessibilityText(this.label + (this.selected ? '，已选中' : ''))
      .backgroundColor(this.selected ? '#0A59F7' : Color.Transparent)
      .enabled(this.available).onClick(() => this.action())
  }
}
