import { hdsEffect } from '@kit.UIDesignKit'
import { deviceInfo } from '@kit.BasicServicesKit'

// ArkUI's pressed state handles release, gesture cancellation and nested scroll.
class TouchLight implements AttributeModifier<CommonAttribute> {
  private apply(target: CommonAttribute, pressed: boolean): void {
    if (deviceInfo.sdkApiVersion < 20 || !canIUse('SystemCapability.UIDesign.HDSComponent.Core')) return
    target.visualEffect(new hdsEffect.HdsEffectBuilder()
      .pressShadow(pressed ? hdsEffect.PressShadowType.BLEND_WHITE : hdsEffect.PressShadowType.NONE)
      .pointLight({
        sourceType: pressed ? hdsEffect.PointLightSourceType.BRIGHT : hdsEffect.PointLightSourceType.NONE,
        illuminatedType: hdsEffect.PointLightIlluminatedType.DEFAULT_FEATHERING_BORDER
      }).buildEffect())
  }

  applyNormalAttribute(target: CommonAttribute): void { this.apply(target, false) }
  applyPressedAttribute(target: CommonAttribute): void { this.apply(target, true) }
}

export const pressLight: AttributeModifier<CommonAttribute> = new TouchLight()
