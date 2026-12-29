import { vibrator } from '@kit.SensorServiceKit'

let lastTap = 0
let supported: boolean | undefined

// The "touch" usage follows the system haptic feedback switch.
export function touchFeedback(): void {
  const now = Date.now()
  if (now - lastTap < 75) return
  lastTap = now
  try {
    const effectId = vibrator.HapticFeedback.EFFECT_HARD
    if (supported === undefined) supported = vibrator.isSupportEffectSync(effectId)
    if (!supported) return
    vibrator.startVibration({ type: 'preset', effectId, count: 1 },
      { usage: 'touch' }).catch(() => {})
  } catch {}
}
