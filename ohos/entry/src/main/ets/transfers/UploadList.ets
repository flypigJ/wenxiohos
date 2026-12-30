import { cardEffect } from '../core/BackdropLayer'
import { AccountStore } from '../cloud/AccountStore'
import { UploadQueue, UploadRow } from '../cloud/uploads/UploadQueue'
import { FileGlyph } from '../cloud/FileIcons'
import { IconAction, EmptyList } from '../core/Controls'
import { touchFeedback } from '../core/Feedback'
import { providers, Provider } from '../core/Providers'
import { displaySize } from './TransferModel'

@Component
struct UploadLine {
  @Prop tint: string = ''
  @Prop frosted: boolean = false
  @Prop item: UploadRow

  private caption(): string {
    const p = providers.find((provider: Provider) => provider.id === this.item.platform)
    const counts = this.item.folder && this.item.files ? '  ' +
      (this.item.completed + (this.item.copying ? this.item.skipped : 0)) + '/' + this.item.files + ' 个文件' : ''
    const account = this.item.ownerId ? AccountStore.ownerTitle(this.item.platform, this.item.ownerId) : ''
    return (this.item.copying ? '复制到' : '') + (p?.label ?? '') + (account ? ' · ' + account : '') +
      '  ' + this.item.phase + counts
  }

  private remove(): void {
    const id = this.item.id
    const operation = this.item.copying ? '复制' : '上传'
    this.getUIContext().showAlertDialog({
      title: '移除' + operation + (this.item.finished ? '记录？' : '任务？'),
      message: this.item.copying ? '原文件和已复制到目标网盘的文件会保留。' : '已上传的内容和本机原文件会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移除', fontColor: $r('app.color.danger'), action: () => {
        UploadQueue.remove(id)
        touchFeedback()
      } }
    })
  }

  build() {
    Row({ space: 10 }) {
      FileGlyph({ name: this.item.name, folder: this.item.folder, extent: 36 })
      Column({ space: 5 }) {
        Text(this.item.name).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.caption()).fontSize(12).fontColor($r('app.color.muted')).maxLines(2)
        if (!this.item.finished && this.item.total > 0) {
          Progress({ value: Math.min(100, 100 * this.item.done / this.item.total), total: 100 })
            .width('100%').color($r('app.color.link')).backgroundColor($r('app.color.track'))
        }
        if (this.item.total > 0) {
          Text((this.item.finished ? '' : displaySize(this.item.done) + ' / ') + displaySize(this.item.total))
            .fontSize(12).fontColor($r('app.color.muted'))
        }
        if (this.item.skipped) {
          Text('已跳过 ' + this.item.skipped + (this.item.copying ? ' 个同名文件' : ' 个符号链接')).fontSize(12).fontColor($r('app.color.muted'))
        }
        if (this.item.error) {
          Text(this.item.error).fontSize(12).fontColor($r('app.color.danger'))
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      if (this.item.active) {
        IconAction({ glyph: $r('sys.symbol.pause'), label: this.item.copying ? '暂停复制' : '暂停上传',
          action: () => { UploadQueue.pause(this.item.id); touchFeedback() } })
      } else if (this.item.retryable && !this.item.uncertain) {
        IconAction({ glyph: $r('sys.symbol.play_fill'), label: this.item.copying ? '开始复制' : '开始上传',
          action: () => { UploadQueue.start(this.item.id); touchFeedback() } })
      } else if (this.item.finished) {
        SymbolGlyph($r('sys.symbol.checkmark')).fontSize(18).fontColor([$r('app.color.done')])
      }
      IconAction({ glyph: $r('sys.symbol.trash'), label: this.item.copying ? '移除复制' : '移除上传', action: () => this.remove() })
    }.width('100%').padding({ left: 16, top: 16, bottom: 16, right: 10 }).borderRadius(20)
      .backgroundColor(this.tint || $r('app.color.surface')).backgroundEffect(cardEffect(this.frosted))
  }
}

@Component
export struct UploadList {
  @Prop tint: string = ''
  @Prop frosted: boolean = false
  @Prop @Watch('sync') filter: number = 0
  @Prop @Watch('sync') active: boolean = false
  @Prop inset: number = 8
  @State private rows: UploadRow[] = []
  private stop?: () => void

  aboutToAppear(): void { this.sync() }
  aboutToDisappear(): void { this.stop?.() }

  private sync(): void {
    this.stop?.()
    this.stop = undefined
    if (this.active) {
      this.stop = UploadQueue.watch((all: UploadRow[]) => {
        this.rows = all.filter((item: UploadRow) => !this.filter || item.finished === (this.filter === 2))
      })
    }
  }

  build() {
    List({ space: 12 }) {
      if (!this.rows.length) {
        ListItem() {
          EmptyList({ glyph: $r('sys.symbol.arrow_up_circle'),
            label: this.filter === 2 ? '还没有已完成的上传' : '暂无上传任务' })
        }
      }
      ForEach(this.rows, (item: UploadRow, i: number) => {
        ListItem() { UploadLine({ item: this.rows[i], tint: this.tint, frosted: this.frosted }) }
      }, (item: UploadRow, i: number) => item.id + ':' + i)
    }.width('100%').height('100%').scrollBar(BarState.Off).contentEndOffset(this.inset)
  }
}
