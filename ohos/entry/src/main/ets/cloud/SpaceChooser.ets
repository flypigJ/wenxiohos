import { driveIcon } from '../core/DriveIcons'
import { pressLight, rowPress } from '../core/TouchLight'
import { FileAction } from './FileControls'
import { DriveFile } from './Files'
import { Personal } from './Personal'

@Component
export struct SpaceChooser {
  owner?: Personal
  platform: string = ''
  selected: string = ''
  onSelect: (row: DriveFile) => void = () => {}
  onError: (err: Error) => void = () => {}
  close: () => void = () => {}
  @State private loading: boolean = false
  @State private error: string = ''
  @State private rows: DriveFile[] = []
  private disposed: boolean = false

  aboutToAppear(): void { this.load() }
  aboutToDisappear(): void { this.disposed = true }

  private async load(): Promise<void> {
    const account = this.owner
    if (!account || this.disposed || this.loading) return
    this.loading = true
    this.error = ''
    try {
      const spaces = await account.list('@spaces')
      if (this.disposed) return
      this.rows = spaces.filter((space: DriveFile) => space.folder && space.space === true && !!space.id)
      if (!this.rows.length) this.error = '当前账号没有可切换的空间'
    } catch (err) {
      if (!this.disposed) {
        this.error = '无法读取网盘空间'
        this.onError(err as Error)
      }
    } finally { if (!this.disposed) this.loading = false }
  }

  build() {
    Column({ space: 8 }) {
      Row() {
        Text('切换空间').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
        FileAction({ title: '关闭', icon: $r('sys.symbol.xmark'), action: () => this.close() })
      }.width('100%').padding({ left: 12, right: 4 })
      if (this.loading) {
        LoadingProgress().width(32).height(32).margin(24)
      } else if (this.error) {
        Text(this.error).fontColor($r('app.color.muted')).fontSize(14).margin(12)
        Button('重新加载').attributeModifier(pressLight).height(40).onClick(() => { this.load() })
      } else {
        List() {
          ForEach(this.rows, (space: DriveFile) => {
            ListItem() {
              Row({ space: 12 }) {
                Image(driveIcon(this.platform)).width(30).height(30).borderRadius(8).objectFit(ImageFit.Contain)
                  .accessibilityLevel('no')
                Text(space.name).fontSize(16).fontColor($r('app.color.ink')).maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
                if (space.readOnly) {
                  Text('只读').fontSize(13).fontColor($r('app.color.muted'))
                }
                if (space.id === this.selected) {
                  SymbolGlyph($r('sys.symbol.checkmark')).fontSize(22).fontColor([$r('app.color.link')])
                }
              }.padding({ left: 12, right: 12 }).height(60).width('100%').borderRadius(16)
                .attributeModifier(rowPress).accessibilityGroup(true).accessibilitySelected(space.id === this.selected)
                .onClick(() => { if (!this.disposed) this.onSelect(space) })
            }
          }, (space: DriveFile) => space.id)
        }.height(Math.min(360, this.rows.length * 60)).width('100%')
          .divider({ strokeWidth: 0.5, startMargin: 54, endMargin: 12, color: $r('app.color.files_divider') })
      }
    }.width('100%').padding({ left: 16, right: 16, top: 8, bottom: 20 })
  }
}
