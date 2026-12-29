import { UIAbility, Want, Configuration, ConfigurationConstant } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'
import { systemShare } from '@kit.ShareKit'

export default class EntryAbility extends UIAbility {
  private sequence: number = 0
  private main?: window.Window

  private updateBars(config: Configuration): void {
    const dark = config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
    const foreground = dark ? '#FFFFFF' : '#000000'
    try {
      this.main?.setWindowSystemBarProperties({
        statusBarColor: '#00000000', navigationBarColor: '#00000000',
        statusBarContentColor: foreground, navigationBarContentColor: foreground
      }).catch(() => {})
    } catch {}
  }

  onConfigurationUpdate(config: Configuration): void { this.updateBars(config) }

  onWindowStageDestroy(): void { this.main = undefined }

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
  onWindowStageCreate(stage: window.WindowStage): void {
    this.main = stage.getMainWindowSync()
    this.updateBars(this.context.config)
    stage.loadContent('pages/Index')
  }
}
