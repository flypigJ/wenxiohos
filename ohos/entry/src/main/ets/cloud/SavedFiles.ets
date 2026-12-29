import { pressLight } from '../core/TouchLight'
import { EmptyList } from '../core/Controls'
import { FileAction } from './FileControls'
import { DriveFile } from './Files'
import { FileFavorite } from './FileFavorites'
import { fileIcon } from './FileIcons'

@Component
export struct SavedFiles {
  @Link rows: FileFavorite[]
  drive: string = ''
  close: () => void = () => {}
  locate: (id: string) => void = () => {}
  change: (id: string, note?: string) => Promise<boolean> = async () => false
  @State private editing: string = ''
  @State private draft: string = ''
  @State private busy: boolean = false
  @State private query: string = ''
  private disposed: boolean = false

  aboutToDisappear(): void { this.disposed = true }

  private path(item: FileFavorite): string {
    return this.drive + item.path.map((f: DriveFile) => ' / ' + f.name).join('')
  }

  private matches(): FileFavorite[] {
    const word = this.query.trim().toLowerCase()
    return word ? this.rows.filter((f: FileFavorite) =>
      (f.file.name + '\n' + f.note + '\n' + this.path(f)).toLowerCase().includes(word)) : this.rows
  }

  private async update(id: string, note?: string): Promise<void> {
    if (this.busy || this.disposed) return
    this.busy = true
    try {
      if (await this.change(id, note) && !this.disposed) this.editing = ''
    } finally {
      if (!this.disposed) this.busy = false
    }
  }

  private remove(item: FileFavorite): void {
    this.getUIContext().showAlertDialog({
      title: '取消收藏“' + item.file.name + '”？',
      message: '仅移除这条收藏，网盘文件将保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移除', fontColor: $r('app.color.danger'), action: () => { this.update(item.id) } }
    })
  }

  @Builder
  private entry(item: FileFavorite) {
    Row({ space: 6 }) {
      Row({ space: 12 }) {
        Image(fileIcon(item.file.name, item.file.folder)).width(38).height(38).objectFit(ImageFit.Contain)
          .accessibilityLevel('no')
        Column({ space: 3 }) {
          Text(item.note || item.file.name).fontSize(15).fontColor($r('app.color.ink')).fontWeight(FontWeight.Medium)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (item.note) {
            Text(item.file.name).fontSize(13).fontColor($r('app.color.muted')).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          Text(this.path(item)).fontSize(12).fontColor($r('app.color.muted')).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.layoutWeight(1).constraintSize({ minHeight: 64 }).borderRadius(14).attributeModifier(pressLight)
        .accessibilityGroup(true).accessibilityText('定位 ' + item.file.name + '，' + this.path(item))
        .onClick(() => this.locate(item.id))
      FileAction({ title: '编辑备注', icon: $r('sys.symbol.square_and_pencil'), action: () => {
        this.draft = item.note
        this.editing = item.id
      } })
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.star_fill')).fontSize(22).fontColor(['#ED9913'])
      }.attributeModifier(pressLight).width(40).height(40).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText('取消收藏 ' + item.file.name).onClick(() => this.remove(item))
    }.width('100%').padding({ top: 4, bottom: 4 })
  }

  build() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        if (this.editing) {
          FileAction({ title: '取消', icon: $r('sys.symbol.xmark'), action: () => { this.editing = '' } })
          Text('编辑备注').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
            .textAlign(TextAlign.Center).layoutWeight(1)
          FileAction({ title: '保存', icon: $r('sys.symbol.checkmark'), action: () => { this.update(this.editing, this.draft) } })
        } else {
          Text('文件收藏').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
          FileAction({ title: '关闭', icon: $r('sys.symbol.xmark'), action: () => this.close() })
        }
      }.width('100%')
      if (this.editing) {
        Text(this.rows.find((row: FileFavorite) => row.id === this.editing)?.file.name ?? '')
          .width('100%').fontColor($r('app.color.muted')).fontSize(14).maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).padding({ top: 12, left: 8, right: 8 })
        TextInput({ text: this.draft, placeholder: '输入备注' }).maxLength(80).defaultFocus(true)
          .onChange((value: string) => { this.draft = value }).enterKeyType(EnterKeyType.Done)
          .onSubmit(() => { this.update(this.editing, this.draft) })
      } else if (!this.rows.length) {
        EmptyList({ glyph: $r('sys.symbol.star'), label: '长按文件或文件夹即可收藏' })
      } else {
        Search({ value: this.query, placeholder: '搜索文件名、路径或备注' }).height(40)
          .onChange((value: string) => { this.query = value })
        List() {
          if (!this.matches().length) {
            ListItem() { EmptyList({ label: '未找到相关收藏' }) }
          }
          ForEach(this.matches(), (row: FileFavorite) => {
            ListItem() { this.entry(row) }
          }, (row: FileFavorite) => row.id + ':' + row.note)
        }.layoutWeight(1).width('100%')
          .divider({ strokeWidth: 0.5, startMargin: 50, endMargin: 8, color: $r('app.color.files_divider') })
      }
    }.width('100%').height('100%').padding({ left: 20, right: 16, top: 8, bottom: 16 }).enabled(!this.busy)
  }
}
