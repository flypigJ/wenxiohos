import { vibrator } from '@kit.SensorServiceKit'

let lastTap = 0

// The "touch" usage follows the system haptic feedback switch.
export function touchFeedback(): void {
  const now = Date.now()
  if (now - lastTap < 115) return
  lastTap = now
  try {
    vibrator.startVibration({ type: 'preset', effectId: 'haptic.effect.soft', count: 1 },
      { usage: 'touch' }).catch(() => {})
  } catch {}
}
