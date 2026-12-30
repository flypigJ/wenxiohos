import { pressLight, fixedLight, supportsPressLight } from '../core/TouchLight'

// By-value @Builder arguments would freeze the button label and selection on
// first render. Each control tracks its own one-way props, including in ForEach.
@Component
export struct PlayerChip {
  @Prop label: string
  @Prop selected: boolean = false
  action: () => void = () => {}

  build() {
    Button(this.label).attributeModifier(pressLight)
      .backgroundColor(this.selected ? '#0A59F7' : '#303033').fontColor(Color.White)
      .height(40).fontSize(14).padding({ left: 14, right: 14 })
      .accessibilityText(this.label + (this.selected ? '，已选中' : ''))
      .onClick(() => this.action())
  }
}

@Component
export struct PlayerLabel {
  @Prop label: string
  action: () => void = () => {}

  build() {
    Button(this.label, { type: ButtonType.Capsule }).height(44).constraintSize({ minWidth: 44 })
      .fontColor(Color.White).fontSize(14).fontWeight(FontWeight.Medium)
      .padding({ left: 8, right: 8 }).backgroundColor(Color.Transparent)
      .attributeModifier(supportsPressLight() ? fixedLight : pressLight)
      .accessibilityText(this.label).onClick(() => this.action())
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
