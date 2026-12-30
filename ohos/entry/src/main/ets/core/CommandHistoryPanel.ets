import { longPressMenu } from './SystemMaterial'
import { common } from '@kit.AbilityKit'
import { CommandHistory, CommandRecord } from './CommandHistory'
import { EmptyList, IconAction } from './Controls'
import { driveIcon } from './DriveIcons'
import { Provider, providers } from './Providers'
import { pressLight, rowPress } from './TouchLight'

@Component
export struct CommandHistoryPanel {
  @Prop limit: number = 640
  close: () => void = () => {}
  use: (entry: CommandRecord) => void = () => {}
  copyToClipboard: (text: string) => void = () => {}
  @State private items: CommandRecord[] = []
  @State private busy: boolean = false
  @State private failed: boolean = false
  private active: boolean = false
  private revision: number = 0

  aboutToAppear(): void {
    this.active = true
    this.load()
  }

  aboutToDisappear(): void {
    this.active = false
    this.items = []
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext
  }

  private async load(): Promise<void> {
    this.busy = true
    this.failed = false
    this.revision = CommandHistory.revision()
    try {
      const items = await CommandHistory.list(this.context())
      if (this.active && this.revision === CommandHistory.revision()) this.items = items
    } catch {
      if (this.active) this.failed = true
    } finally {
      if (this.active) this.busy = false
    }
  }

  private current(item?: CommandRecord): boolean {
    return this.active && !this.busy && this.revision === CommandHistory.revision() &&
      (!item || this.items.some((row: CommandRecord) => row.id === item.id))
  }

  private confirmRemoval(item?: CommandRecord): void {
    if (!this.current(item)) return
    this.getUIContext().showAlertDialog({
      title: item ? '删除这条口令？' : '清空口令历史？',
      message: item ? '仅删除本机的这条口令记录。' : '将删除本机保存的全部口令记录。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: item ? '删除' : '清空', fontColor: $r('app.color.danger'), action: async () => {
        if (!this.current(item)) return
        this.busy = true
        try {
          await CommandHistory.clear(this.context(), item?.id)
          if (this.active) this.items = item ? this.items.filter((row: CommandRecord) => row.id !== item.id) : []
        } catch {
          if (this.active) this.getUIContext().getPromptAction().showToast({ message: '未能删除口令记录，请稍后重试' })
        } finally {
          this.revision = CommandHistory.revision()
          if (this.active) this.busy = false
        }
      } }
    })
  }

  private label(item: CommandRecord): string {
    const provider = providers.find((p: Provider) => p.id === item.platform)
    return (provider?.label ?? '网盘') + '  ' + item.count + ' 项'
  }

  private bodyLimit(): number {
    // Top and bottom insets, title and gap are outside the scrollable area.
    return Math.max(80, this.limit - 12 - 24 - 48 - 12)
  }

  @Builder
  private menu(item: CommandRecord) {
    Menu() {
      MenuItem({ content: '使用口令' }).onClick(() => { if (this.current(item)) this.use(item) })
      MenuItem({ content: '复制口令' }).onClick(() => { if (this.current(item)) this.copyToClipboard(item.text) })
      MenuItem({ content: '复制分享链接' }).onClick(() => {
        if (this.current(item)) this.copyToClipboard(item.url + (item.code ? '\n提取码：' + item.code : ''))
      })
      MenuItem({ content: '删除记录' }).contentFontColor($r('app.color.danger')).onClick(() => this.confirmRemoval(item))
    }.width(208)
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text('口令历史').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.items.length > 0) {
          Button('清空').attributeModifier(pressLight).height(40).fontSize(14).fontColor($r('app.color.danger'))
            .backgroundColor(Color.Transparent).onClick(() => this.confirmRemoval())
        }
        IconAction({ glyph: $r('sys.symbol.xmark'), label: '关闭口令历史', action: this.close })
      }.width('100%').height(48)
      List({ space: 8 }) {
        if (this.failed) {
          ListItem() { EmptyList({ glyph: $r('sys.symbol.clock'), label: '未能读取口令历史' }) }
          ListItem() {
            Button('重试').attributeModifier(pressLight).height(44).width('100%').onClick(() => this.load())
          }
        } else if (this.busy && this.items.length === 0) {
          ListItem() {
            Row() { LoadingProgress().width(32).height(32).accessibilityText('正在读取口令历史') }
              .width('100%').justifyContent(FlexAlign.Center)
          }
        } else if (this.items.length === 0) {
          ListItem() {
            EmptyList({ glyph: $r('sys.symbol.clock'), label: '暂无口令历史\n已打开的口令仅在本机加密保存' })
          }
        } else {
          ListItem() {
            Text('轻点填入口令，长按复制链接。\n跨设备粘贴遵循系统设置。')
              .fontSize(14).fontColor($r('app.color.muted')).width('100%')
          }
          ForEach(this.items, (item: CommandRecord) => {
            ListItem() {
              Row({ space: 4 }) {
                Row({ space: 10 }) {
                  Image(driveIcon(item.platform)).width(32).height(32).borderRadius(8).objectFit(ImageFit.Contain)
                    .draggable(false).accessibilityLevel('no')
                  Column({ space: 4 }) {
                    Text(this.label(item)).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(item.text.trim()).fontSize(14).fontColor($r('app.color.muted'))
                      .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(new Date(item.created).toLocaleString()).fontSize(12).fontColor($r('app.color.muted'))
                  }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                }.layoutWeight(1).accessibilityGroup(true).attributeModifier(rowPress)
                  .onClick(() => { if (this.current(item)) this.use(item) })
                  .bindContextMenu(this.menu(item), ResponseType.LongPress, longPressMenu())
                IconAction({ glyph: $r('sys.symbol.doc_text_on_doc_text'), label: '复制口令',
                  action: () => { if (this.current(item)) this.copyToClipboard(item.text) } })
                IconAction({ glyph: $r('sys.symbol.trash'), label: '删除这条口令', action: () => this.confirmRemoval(item) })
              }.width('100%').padding({ top: 12, bottom: 12, left: 12, right: 4 })
                .backgroundColor($r('app.color.surface')).borderRadius(16)
            }
          }, (item: CommandRecord) => 'command:' + item.id)
        }
      }.constraintSize({ maxHeight: this.bodyLimit() }).width('100%')
        .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
    }.width('100%').padding({ top: 12, bottom: 24, left: 16, right: 16 })
  }
}
