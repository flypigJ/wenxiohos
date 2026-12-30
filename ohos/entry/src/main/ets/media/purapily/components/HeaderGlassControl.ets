// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 PuraPily contributors
// aryue/PuraPily@da6cedceb1937bf0603ef1deb164baf1e2642994
// entry/src/main/ets/components/HeaderGlassControl.ets
// Includes the dark control surface from components/NativeGlassSurface.ets
// and utils/GlassMaterial.ets at the same revision.
// Modified for Wenxi on 2026-12-31. Use one native button with a system glyph
// and HDS lighting in the player's content overlay, without a nested Navigation.

import { fixedLight, receiveLight, supportsPressLight } from '../../../core/TouchLight'

@Component
export struct HeaderGlassControl {
  @Prop label: string
  @Prop glyph: Resource
  @Prop selected: boolean = false
  @Prop diameter: number = 40
  @Prop glyphSize: number = 21
  action: () => void = () => {}

  build() {
    Button({ type: ButtonType.Circle, stateEffect: !supportsPressLight() }) {
      Stack({ alignContent: Alignment.Center }) {
        // A painted border on the receiver would cover its HDS light.
        Row().width(this.diameter - 1).height(this.diameter - 1)
          .border({ width: 0.5, color: this.selected ? '#80FFFFFF' : '#40FFFFFF', radius: this.diameter / 2 })
          .hitTestBehavior(HitTestMode.None)
        SymbolGlyph(this.glyph).fontSize(this.glyphSize).fontColor([Color.White])
      }.width(this.diameter).height(this.diameter).borderRadius(this.diameter / 2)
        .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THIN, { colorMode: ThemeColorMode.DARK })
        .backgroundColor(this.selected ? '#BD225BA5' : '#80202528')
        .attributeModifier(receiveLight).hitTestBehavior(HitTestMode.None)
    }.width(this.diameter).height(this.diameter).padding(0).backgroundColor(Color.Transparent)
      .attributeModifier(fixedLight)
      .accessibilityText(this.label).accessibilitySelected(this.selected)
      .onClick(() => this.action())
  }
}
