import { IconAction } from '../core/Controls'
import { driveIcon } from '../core/DriveIcons'
import { touchFeedback } from '../core/Feedback'
import { Provider, providers } from '../core/Providers'
import { pressLight } from '../core/TouchLight'
import { arrangedDrives, DriveLayout, moveDrive, readLayout } from './DriveLayout'

@Component
export struct DriveLayoutEditor {
  layout: DriveLayout = { order: [], hidden: [] }
  close: () => void = () => {}
  save: (layout: DriveLayout) => void = () => {}
  @State private rows: Provider[] = []
  @State private hidden: string[] = []

  aboutToAppear(): void {
    this.rows = arrangedDrives(providers, this.layout, true)
    this.hidden = this.layout.hidden.slice()
  }

  private move(from: number, to: number): void {
    const next = moveDrive(this.rows, from, to)
    if (next === this.rows) return
    this.rows = next
    touchFeedback()
  }

  private rowIndex(id: string): number {
    return this.rows.findIndex((p: Provider) => p.id === id)
  }

  private toggle(id: string): void {
    this.hidden = this.hidden.includes(id) ? this.hidden.filter((key: string) => key !== id) : this.hidden.concat([id])
  }

  private restore(): void {
    this.rows = arrangedDrives(providers, readLayout(providers, ''), true)
    this.hidden = []
    touchFeedback()
  }

  @Builder
  private actions(id: string) {
    Menu() {
      MenuItem({ content: '移到顶部' }).enabled(this.rowIndex(id) > 0)
        .onClick(() => this.move(this.rowIndex(id), 0))
      MenuItem({ content: '上移' }).enabled(this.rowIndex(id) > 0)
        .onClick(() => this.move(this.rowIndex(id), this.rowIndex(id) - 1))
      MenuItem({ content: '下移' }).enabled(this.rowIndex(id) < this.rows.length - 1)
        .onClick(() => this.move(this.rowIndex(id), this.rowIndex(id) + 1))
      MenuItem({ content: '移到底部' }).enabled(this.rowIndex(id) < this.rows.length - 1)
        .onClick(() => this.move(this.rowIndex(id), this.rows.length - 1))
    }.width(192)
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        IconAction({ glyph: $r('sys.symbol.xmark'), label: '取消', action: this.close })
        Text('排序与隐藏').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
        Button('完成').height(40).fontSize(15).attributeModifier(pressLight)
          .onClick(() => this.save({ order: this.rows.map((p: Provider) => p.id), hidden: this.hidden.slice() }))
      }.width('100%').height(64)
      Row({ space: 6 }) {
        Text('长按拖动，组内按此顺序显示').fontSize(13).fontColor($r('app.color.muted')).layoutWeight(1)
        Button('恢复默认').fontSize(14).fontColor($r('app.color.link')).height(40)
          .backgroundColor(Color.Transparent).attributeModifier(pressLight).onClick(() => this.restore())
      }.width('100%').padding({ left: 12, bottom: 4 })
      List() {
        ForEach(this.rows, (p: Provider) => {
          ListItem() {
            Row({ space: 10 }) {
              Image(driveIcon(p.id)).width(32).height(32).objectFit(ImageFit.Contain).draggable(false)
                .borderRadius(8).opacity(this.hidden.includes(p.id) ? 0.48 : 1).accessibilityLevel('no')
              Text(p.label).fontSize(16).maxLines(2).layoutWeight(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .fontColor(this.hidden.includes(p.id) ? $r('app.color.muted') : $r('app.color.ink'))
              Button({ type: ButtonType.Circle }) {
                SymbolGlyph(this.hidden.includes(p.id) ? $r('sys.symbol.eye_slash') : $r('sys.symbol.eye'))
                  .fontSize(21).fontColor([this.hidden.includes(p.id) ? $r('app.color.muted') : $r('app.color.link')])
              }.width(40).height(40).backgroundColor(Color.Transparent).attributeModifier(pressLight)
                .accessibilityText((this.hidden.includes(p.id) ? '显示' : '隐藏') + p.label).onClick(() => this.toggle(p.id))
              Button({ type: ButtonType.Circle }) {
                SymbolGlyph($r('sys.symbol.line_3_horizontal')).fontSize(21).fontColor([$r('app.color.muted')])
              }.width(40).height(40).backgroundColor(Color.Transparent).attributeModifier(pressLight)
                .accessibilityText('调整' + p.label + '顺序').bindMenu(this.actions(p.id))
            }.width('100%').constraintSize({ minHeight: 58 }).padding({ left: 16, right: 8 })
          }.backgroundColor($r('app.color.surface'))
        }, (p: Provider) => p.id)
          .onMove((from: number, to: number) => this.move(from, to))
      }.width('100%').layoutWeight(1).borderRadius(20).clip(true)
        .divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 58, endMargin: 16 })
    }.height('100%').width('100%').padding({ left: 16, right: 16, bottom: 16 })
      .backgroundColor($r('app.color.files_sheet'))
  }
}
