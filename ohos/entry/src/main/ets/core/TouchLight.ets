import { hdsEffect } from '@kit.UIDesignKit'
import { deviceInfo } from '@kit.BasicServicesKit'

export function supportsPressLight(): boolean {
  return deviceInfo.sdkApiVersion >= 20 && deviceInfo.distributionOSApiVersion >= 60000 &&
    canIUse('SystemCapability.UIDesign.HDSComponent.Core')
}

// Keep the literal HarmonyOS 6 guard around the HDS symbols. A receiver
// accepts light from nearby fixed controls without becoming a source itself.
function illuminate(target: CommonAttribute, button: boolean, pressed: boolean = false): void {
  if (deviceInfo.distributionOSApiVersion >= 60000) {
    if (!supportsPressLight()) return
    const effect = new hdsEffect.HdsEffectBuilder()
    const light: hdsEffect.PointLightEffect = {
      illuminatedType: hdsEffect.PointLightIlluminatedType.DEFAULT_FEATHERING_BORDER
    }
    if (button) {
      effect.pressShadow(pressed ? hdsEffect.PressShadowType.BLEND_GRADIENT : hdsEffect.PressShadowType.NONE)
      light.sourceType = pressed ? hdsEffect.PointLightSourceType.BRIGHT : hdsEffect.PointLightSourceType.NONE
    }
    target.visualEffect(effect.pointLight(light).buildEffect())
  }
}

class FixedLight implements AttributeModifier<CommonAttribute> {
  applyNormalAttribute(target: CommonAttribute): void { illuminate(target, true) }
  applyPressedAttribute(target: CommonAttribute): void { illuminate(target, true, true) }
}

class LightReceiver implements AttributeModifier<CommonAttribute> {
  applyNormalAttribute(target: CommonAttribute): void { illuminate(target, false) }
}

// Buttons and rows that scroll need local feedback even without a receiver.
class LocalPress implements AttributeModifier<CommonAttribute> {
  applyNormalAttribute(target: CommonAttribute): void { target.colorBlend(Color.Transparent) }
  applyPressedAttribute(target: CommonAttribute): void { target.colorBlend($r('app.color.touch_tint')) }
}

export const pressLight: AttributeModifier<CommonAttribute> = new LocalPress()
export const rowPress: AttributeModifier<CommonAttribute> = pressLight
export const fixedLight: AttributeModifier<CommonAttribute> = new FixedLight()
export const receiveLight: AttributeModifier<CommonAttribute> = new LightReceiver()
