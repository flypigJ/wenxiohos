import { UIAbility, Want } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'

export default class EntryAbility extends UIAbility {
  private receive(want: Want): void {
    const text = want.parameters?.['ohos.extra.param.key.text'] ?? want.parameters?.['ability.params.shareContent'] ?? want.uri
    if (typeof text === 'string' && text.length > 0) {
      AppStorage.setOrCreate('sharedText', text.slice(0, 32768))
    }
  }
  onCreate(want: Want): void { this.receive(want) }
  onNewWant(want: Want): void { this.receive(want) }
  onWindowStageCreate(stage: window.WindowStage): void {
    stage.loadContent('pages/Index')
  }
}
