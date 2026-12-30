import { display, window } from '@kit.ArkUI'
import { deviceInfo } from '@kit.BasicServicesKit'

interface BrightnessOrigin {
  setting: number
  level: number
}

// One serial writer per Stage. Never send an old window's restore to a new
// Stage or block its brightness gestures behind an old, unresolved request.
class WindowLight {
  private readonly main: window.Window
  private origin?: BrightnessOrigin
  private requested?: number
  private applied?: number
  private restoring: boolean = false
  private writing: boolean = false
  private timer: number = -1

  constructor(main: window.Window) { this.main = main }

  private active(): boolean {
    try { return this.main.isWindowShowing() && this.main.isFocused() } catch { return false }
  }

  private read(): BrightnessOrigin | undefined {
    try {
      const props = this.main.getWindowProperties()
      const setting = props.brightness
      if (Number.isFinite(setting) && setting >= 0 && setting <= 1) return { setting, level: setting }
      if (setting !== -1) return undefined
      // Only API 26 exposes the slider position. Nits are not a slider value.
      if (deviceInfo.sdkApiVersion >= 26) {
        try {
          const level = display.getBrightnessInfo(props.displayId ?? 0).brightnessPosition
          if (level !== undefined && level >= 0 && level <= 1) return { setting, level }
        } catch {}
      }
      return { setting, level: 0.5 }
    } catch { return undefined }
  }

  level(): number | undefined {
    if (!this.active()) return undefined
    return this.requested ?? this.applied ?? this.origin?.level ?? this.read()?.level
  }

  request(value: number): boolean {
    if (!Number.isFinite(value) || value < 0 || value > 1 || !this.active()) return false
    if (!this.origin) this.origin = this.read()
    if (!this.origin) return false
    this.requested = value
    this.apply()
    return true
  }

  restore(): void {
    if (!this.origin) return
    clearTimeout(this.timer)
    this.timer = -1
    this.requested = undefined
    this.applied = undefined
    this.restoring = true
    this.apply()
  }

  private async apply(): Promise<void> {
    if (this.writing || !this.origin || this.timer !== -1) return
    const reset = this.restoring
    const value = reset ? this.origin.setting : this.requested
    if (value === undefined || (!reset && value === this.applied)) return
    if (!reset) {
      if (!this.active()) { this.requested = undefined; return }
      this.timer = setTimeout(() => { this.timer = -1; this.apply() }, 60)
    }
    this.writing = true
    let success = false
    for (let attempt = 0; attempt < (reset ? 2 : 1); attempt++) {
      try {
        await this.main.setWindowBrightness(value)
        success = true
        break
      } catch {}
    }
    this.writing = false
    // Restoring the exact setting (including -1) precedes any new player's
    // first adjustment. A late completion cannot reinstate the old value.
    if (reset) {
      this.restoring = false
      if (success && this.requested === undefined) this.origin = undefined
    } else if (!this.restoring) {
      if (success) this.applied = value
      else if (value === this.requested) this.requested = undefined
    }
    this.apply()
  }
}

// EntryAbility owns one main window. Keep changes ordered so a late hide or
// rotation cannot override the restore when a player is popped immediately.
export class WindowAppearance {
  private main?: window.Window
  private light?: WindowLight
  private night: boolean = false
  private serial: number = 0
  private player: number = 0
  private hidden: boolean = false
  private prior?: window.Orientation
  private desired?: window.Orientation
  private applied?: window.Orientation
  private appliedDark?: boolean
  private statusHidden: boolean = false
  private indicatorHidden: boolean = false
  private pending: Promise<void> = Promise.resolve()

  attach(main: window.Window): void {
    if (main === this.main) return
    this.light?.restore()
    this.light = new WindowLight(main)
    // Do not queue a new Stage behind an unresolved operation on the old one.
    this.pending = Promise.resolve()
    this.main = main
    this.appliedDark = undefined
    this.statusHidden = false
    this.indicatorHidden = false
    this.applied = undefined
    this.prior = undefined
    this.player = 0
    this.hidden = false
    this.desired = undefined
  }

  detach(main?: window.Window): void {
    if (this.main !== main) return
    this.light?.restore()
    this.light = undefined
    this.main = undefined
    this.player = 0
  }

  theme(night: boolean): void {
    this.night = night
    this.appliedDark = undefined
    this.update()
  }

  enter(): number {
    const main = this.main
    if (!main) return 0
    this.light?.restore()
    if (!this.player && this.prior === undefined && deviceInfo.deviceType === 'phone') {
      try {
        this.prior = main.getPreferredOrientation()
        this.applied = this.prior
      } catch {}
    }
    this.player = ++this.serial
    this.hidden = false
    this.desired = this.prior
    this.update()
    return this.player
  }

  brightness(player: number): number | undefined {
    if (!player || player !== this.player) return undefined
    return this.light?.level()
  }

  setBrightness(player: number, value: number): boolean {
    if (!player || player !== this.player) return false
    return this.light?.request(value) ?? false
  }

  controls(player: number, visible: boolean): void {
    if (!player || player !== this.player || this.hidden === !visible) return
    this.hidden = !visible
    this.update()
  }

  // Follow the original player's 2% square tolerance. Unknown dimensions
  // should never rotate the page while an episode is still being prepared.
  video(player: number, automatic: boolean, width: number, height: number): void {
    if (!player || player !== this.player || this.prior === undefined) return
    if (automatic && (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0)) return
    const next = !automatic || Math.abs(width - height) <= height * 0.02 ? this.prior :
      width > height ? window.Orientation.USER_ROTATION_LANDSCAPE : window.Orientation.USER_ROTATION_PORTRAIT
    if (this.desired === next) return
    this.desired = next
    this.update()
  }

  leave(player: number): void {
    if (!player || player !== this.player) return
    this.light?.restore()
    this.player = 0
    this.hidden = false
    this.desired = this.prior
    this.update()
  }

  // These two system operations can fail independently during a transition.
  // A failed restore must not be recorded as a visible bar.
  private async changeBar(main: window.Window, bar: window.SpecificSystemBar, hide: boolean): Promise<boolean> {
    for (let attempt = 0; attempt < (hide ? 1 : 2); attempt++) {
      if (main !== this.main || hide !== this.hidden) return false
      try {
        await main.setSpecificSystemBarEnabled(bar, !hide, bar === 'status')
        return main === this.main
      } catch {}
    }
    return false
  }

  private update(): void {
    const main = this.main
    if (!main) return
    this.pending = this.pending.then(async () => {
      if (main !== this.main) return
      const dark = !!this.player || this.night
      if (dark !== this.appliedDark) {
        const foreground = dark ? '#FFFFFF' : '#000000'
        try { main.setWindowBackgroundColor(dark ? '#000000' : '#F1F3F5') } catch {}
        try {
          await main.setWindowSystemBarProperties({
            statusBarColor: '#00000000', navigationBarColor: '#00000000',
            statusBarContentColor: foreground, navigationBarContentColor: foreground
          })
          if (main === this.main) this.appliedDark = dark
        } catch {}
      }
      if (main !== this.main) return
      const hide = this.hidden
      if (hide !== this.statusHidden && await this.changeBar(main, 'status', hide)) this.statusHidden = hide
      if (hide !== this.indicatorHidden && await this.changeBar(main, 'navigationIndicator', hide)) {
        this.indicatorHidden = hide
      }
      if (main !== this.main) return
      const next = this.desired
      if (next !== undefined && next !== this.applied) {
        try {
          await main.setPreferredOrientation(next)
          if (main === this.main) this.applied = next
        } catch {}
      }
      if (main === this.main && !this.player && this.applied === this.prior) this.prior = undefined
    })
  }
}

export const windowAppearance = new WindowAppearance()
