import { SymbolGlyphModifier } from '@kit.ArkUI'
import { pressLight } from '../core/TouchLight'
import { DriveFile, fileDate } from './Files'
import { FileGlyph } from './FileIcons'
import { ThumbnailSession } from './ThumbnailSession'
import { displaySize } from '../transfers/TransferModel'

// A tint and a fine rim keep the control distinct even when the system
// reduces blur. Custom file controls sit outside the system title and tab bars.
export function fileMaterial(): BackgroundEffectOptions {
  return { radius: 18, saturation: 1.08, brightness: 1.02,
    color: $r('app.color.files_glass'), adaptiveColor: AdaptiveColor.DEFAULT }
}

export function fileSummary(item: DriveFile): string {
  if (item.space) return item.readOnly ? '只读空间' : '网盘空间'
  const date = fileDate(item.modified)
  const size = !item.folder && item.bytes > 0 ? displaySize(item.bytes) : ''
  if (date && size) return date + '  ' + size
  return date || size || (item.folder ? '文件夹' : '文件')
}

// Keep a non-interactive summary distinct from the actionable row. A snapshot
// of a grid cell also includes the download button and can obscure the name.
@Builder
export function fileMenuPreview(item: DriveFile, previews?: ThumbnailSession) {
  Row({ space: 14 }) {
    FileGlyph({ name: item.name, folder: item.folder, extent: 34, thumbnail: item.thumbnail ?? '', previews })
    Column({ space: 3 }) {
      Text(item.name).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
      Text(fileSummary(item)).fontSize(12).fontColor($r('app.color.muted'))
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.alignItems(HorizontalAlign.Start).layoutWeight(1)
  }.width('100%').constraintSize({ minHeight: 57, maxWidth: 388 })
    .padding({ left: 8, right: 14, top: 7, bottom: 7 }).borderRadius(16)
    .backgroundColor($r('app.color.files_glass')).backgroundEffect(fileMaterial())
    .border({ width: 0.5, radius: 16, color: $r('app.color.files_edge') }).hitTestBehavior(HitTestMode.None)
}

export function fileMenuOptions(preview: CustomBuilder): ContextMenuOptions {
  return { preview, placement: Placement.BottomLeft, layoutRegionMargin: { top: 12, bottom: 12, left: 26, right: 26 },
    backgroundColor: $r('app.color.files_glass'), backgroundEffect: fileMaterial(),
    previewAnimationOptions: { scale: [0.94, 1] }, hapticFeedbackMode: HapticFeedbackMode.AUTO }
}

export function selectionSize(items: DriveFile[]): string {
  const measured = items.filter((f: DriveFile) => !f.folder && f.bytes > 0)
  const size = measured.reduce((sum: number, f: DriveFile) => sum + f.bytes, 0)
  if (!measured.length) return ''
  return (measured.length === items.length ? '共 ' : '已知大小 ') + displaySize(size)
}

@Component
export struct FileAction {
  @Prop icon: Resource = $r('sys.symbol.chevron_left')
  @Prop title: string = '返回'
  @Prop pill: boolean = false
  @Prop active: boolean = true
  action: () => void = () => {}

  build() {
    Button({ type: ButtonType.Capsule }) {
      if (this.pill) {
        Text(this.title).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .maxLines(1).maxFontScale(1.25).padding({ left: 16, right: 16 })
      } else {
        SymbolGlyph(this.icon).fontSize(24).fontColor([$r('app.color.ink')])
      }
    }.attributeModifier(pressLight).constraintSize({ minWidth: this.pill ? 60 : 40 }).height(40).padding(0)
      .backgroundColor($r('app.color.files_glass')).backgroundEffect(fileMaterial())
      .border({ width: 0.5, radius: 20, color: $r('app.color.files_edge') })
      .accessibilityText(this.title).enabled(this.active).onClick(() => this.action())
  }
}

@Component
export struct ActionTile {
  @Prop icon: Resource
  @Prop title: string
  @Prop active: boolean = true
  @Prop menu: boolean = false
  action: () => void = () => {}

  build() {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 2 }) {
        SymbolGlyph(this.icon).fontSize(this.menu ? 20 : 24).fontColor([$r('app.color.ink')])
        Text(this.title).fontSize(this.menu ? 12 : 10).maxFontScale(1.2).fontWeight(FontWeight.Medium).maxLines(1)
          .fontColor($r('app.color.ink'))
      }.justifyContent(FlexAlign.Center)
    }.attributeModifier(pressLight).padding(0).borderRadius(18).height(52).backgroundColor(Color.Transparent).width('100%')
      .accessibilityText(this.title).enabled(this.active).onClick(() => this.action())
  }
}

export function fileCommandIcon(name: string, icon: Resource): SymbolGlyphModifier {
  const symbol = new SymbolGlyphModifier(icon)
  symbol.fontSize(20).fontColor([name === '删除' ? $r('app.color.danger') : $r('app.color.ink')])
  return symbol
}

@CustomDialog
export struct NameDialog {
  controller?: CustomDialogController
  original: string = ''
  folder: boolean = true
  existing: string[] = []
  commit: (name: string) => void = () => {}
  @State private draft: string = ''
  private control: TextInputController = new TextInputController()
  private focused: boolean = false

  aboutToAppear(): void {
    this.draft = this.original || '新建文件夹'
    if (!this.original) {
      let suffix = 1
      while (this.existing.includes(this.draft)) this.draft = '新建文件夹 (' + suffix++ + ')'
    }
  }

  private errorText(): string {
    const name = this.draft.trim()
    if (!name || name === '.' || name === '..' || /[\\/\x00-\x1f]/.test(name)) return '请输入有效名称'
    if (name !== this.original && this.existing.includes(name)) return '已存在同名项目'
    return ''
  }

  private submit(): void {
    if (this.errorText() || this.draft.trim() === this.original) return
    this.controller?.close()
    this.commit(this.draft.trim())
  }

  build() {
    Column({ space: 8 }) {
      Text(this.original ? '重命名' : '新建文件夹').fontWeight(FontWeight.Bold).fontSize(20)
        .fontColor($r('app.color.ink')).margin({ top: 14, bottom: 8 })
      TextInput({ text: this.draft, controller: this.control })
        .width('86%').backgroundColor(Color.Transparent).padding({ left: 0, right: 0 })
        .showUnderline(true).maxLength(200).defaultFocus(true).enterKeyType(EnterKeyType.Done)
        .onFocus(() => {
          if (this.focused) return
          this.focused = true
          const i = this.draft.lastIndexOf('.')
          this.control.setTextSelection(0, !this.folder && i > 0 ? i : this.draft.length)
        })
        .onChange((value: string) => { this.draft = value }).onSubmit(() => this.submit())
      if (this.errorText()) {
        Text(this.errorText()).width('86%').fontSize(12).fontColor($r('app.color.danger'))
      }
      Row() {
        Button('取消').attributeModifier(pressLight).fontSize(16).fontColor($r('app.color.link')).backgroundColor(Color.Transparent)
          .layoutWeight(1).onClick(() => this.controller?.close())
        Divider().vertical(true).height(20).color($r('app.color.files_edge'))
        Button('确定').attributeModifier(pressLight).fontSize(16).fontColor($r('app.color.link')).backgroundColor(Color.Transparent)
          .layoutWeight(1).enabled(!this.errorText() && this.draft.trim() !== this.original)
          .onClick(() => this.submit())
      }.height(44).width('100%')
    }.width('100%').padding({ bottom: 8, left: 8, right: 8 })
  }
}
