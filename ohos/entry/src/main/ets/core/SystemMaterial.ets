import { deviceInfo } from '@kit.BasicServicesKit'
import { uiMaterial } from '@kit.ArkUI'

// Reuse only the system material. Each trigger owns its options, placement and
// preview, and ArkUI adapts the material to the device and system settings.
let menuGlass: SystemUiMaterial | undefined
let sheetGlass: SystemUiMaterial | undefined

function surfaceMaterial(menu?: ContextMenuOptions): SystemUiMaterial | undefined {
  if (deviceInfo.sdkApiVersion < 26) return undefined
  try {
    if (deviceInfo.apiAvailable('26.0.0')) {
      if (menu) {
        if (!menuGlass) {
          if (!uiMaterial.isImmersiveMaterialSupported()) return undefined
          menuGlass = new uiMaterial.ImmersiveMaterial({
            style: uiMaterial.ImmersiveStyle.THICK, interactive: true, lightEffect: {}
          })
        }
        menu.systemMaterial = menuGlass
        return menuGlass
      }
      if (!sheetGlass) {
        if (!uiMaterial.isImmersiveMaterialSupported()) return undefined
        sheetGlass = new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.ULTRA_THICK })
      }
      return sheetGlass
    }
  } catch {
    // Some device images expose the SDK symbols without a material provider.
  }
  return undefined
}

export function longPressMenu(placement?: Placement, fallback?: () => BackgroundEffectOptions): ContextMenuOptions {
  const options: ContextMenuOptions = { preview: MenuPreviewMode.IMAGE, hapticFeedbackMode: HapticFeedbackMode.AUTO }
  if (placement !== undefined) options.placement = placement
  if (!surfaceMaterial(options) && fallback) {
    const effect = fallback()
    options.backgroundColor = effect.color
    options.backgroundEffect = effect
  }
  return options
}

export function sheetMaterial(): SystemUiMaterial | undefined {
  return surfaceMaterial()
}
