import { UIAbility, Want, Configuration, ConfigurationConstant } from '@kit.AbilityKit'
import { window, display } from '@kit.ArkUI'
import { systemShare } from '@kit.ShareKit'

export default class EntryAbility extends UIAbility {
  private sequence: number = 0
  private main?: window.Window

  private full: boolean = false

  private insets = (): void => {
    if (!this.main || !this.full) return
    try {
      const scale = display.getDefaultDisplaySync().densityPixels || 1
      const system = this.main.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM)
      const bottom = this.main.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR)
      const cut = this.main.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT)
      AppStorage.setOrCreate('edgeTop', Math.max(system.topRect.height, cut.topRect.height) / scale)
      AppStorage.setOrCreate('edgeBottom', Math.max(bottom.bottomRect.height, system.bottomRect.height) / scale)
      AppStorage.setOrCreate('edgeLeft', Math.max(system.leftRect.width, cut.leftRect.width) / scale)
      AppStorage.setOrCreate('edgeRight', Math.max(system.rightRect.width, cut.rightRect.width) / scale)
    } catch {}
  }

  private updateBars(config: Configuration): void {
    const dark = config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
    AppStorage.setOrCreate('nightMode', dark)
    this.insets()
    try { this.main?.setWindowBackgroundColor(dark ? '#000000' : '#F1F3F5') } catch {}
    const foreground = dark ? '#FFFFFF' : '#000000'
    try {
      this.main?.setWindowSystemBarProperties({
        statusBarColor: '#00000000', navigationBarColor: '#00000000',
        statusBarContentColor: foreground, navigationBarContentColor: foreground
      }).catch(() => {})
    } catch {}
  }

  onConfigurationUpdate(config: Configuration): void { this.updateBars(config) }

  onWindowStageDestroy(): void {
    try { this.main?.off('avoidAreaChange', this.insets) } catch {}
    this.full = false
    this.main = undefined
  }

  private async receive(want: Want): Promise<void> {
    const current = ++this.sequence
    if (want.action !== 'ohos.want.action.sendData') return
    const fields: string[] = []
    if (canIUse('SystemCapability.Collaboration.SystemShare')) {
      try {
        const records = (await systemShare.getSharedData(want)).getRecords()
        for (const record of records.slice(0, 100)) {
          if (record.content) fields.push(record.content.slice(0, 32768))
          if (record.uri && /^(https?:\/\/|magnet:|ed2k:)/i.test(record.uri)) fields.push(record.uri.slice(0, 32768))
          if (record.description) fields.push(record.description.slice(0, 2048))
        }
      } catch {
        // Legacy senders may populate only the Want parameters.
      }
    }
    if (current !== this.sequence) return
    const fallback = want.parameters?.['ohos.extra.param.key.text'] ?? want.parameters?.['ability.params.shareContent'] ??
      want.parameters?.['ohos.extra.param.key.shareUrl'] ?? want.uri
    const text = fields.join('\n').trim() || (typeof fallback === 'string' ? fallback : '')
    if (text) AppStorage.setOrCreate('sharedText', text.slice(0, 32768))
  }

  onCreate(want: Want): void { this.receive(want) }
  onNewWant(want: Want): void { this.receive(want) }
  async onWindowStageCreate(stage: window.WindowStage): Promise<void> {
    this.main = stage.getMainWindowSync()
    try {
      await this.main.setWindowLayoutFullScreen(true)
      this.full = true
      this.insets()
      this.main.on('avoidAreaChange', this.insets)
    } catch {}
    await stage.loadContent('pages/Index')
    this.updateBars(this.context.config)
  }
}
