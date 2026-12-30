import { IconAction } from '../core/Controls'
import { pressLight } from '../core/TouchLight'
import { touchFeedback } from '../core/Feedback'
import { Presence } from './AccountGroups'
import { AccountRow, AccountStore } from './AccountStore'
import { profileName, profileNickname } from './DriveOverview'
import { fileCommandIcon } from './FileControls'

@Component
export struct AccountPicker {
  @Prop platform: string
  @Prop label: string
  @Prop round: number
  @Prop embedded: boolean = false
  @Prop profiles: AccountRow[] = []
  isOpen: (round: number) => boolean = () => false
  onAdd: (round: number) => void = () => {}
  onRelogin: (round: number, id: string) => void = () => {}
  onSelect: (round: number) => void = () => {}
  onChanged: (platform: string, status: Presence) => void = () => {}
  onProfilesChanged?: (platform: string) => void
  onWorking?: (round: number, pending: boolean) => void
  onClose: (round: number) => void = () => {}
  @State private rows: AccountRow[] = []
  @State private loading: boolean = true
  @State private working: boolean = false
  @State private editing: string = ''
  @State private draft: string = ''
  @State private error: string = ''
  private closed: boolean = false

  aboutToAppear(): void {
    this.closed = false
    this.working = false
    this.loading = true
    this.editing = ''
    this.draft = ''
    this.error = ''
    this.refresh()
  }
  aboutToDisappear(): void { this.closed = true }

  private current(round: number): boolean {
    return !this.closed && this.round === round && this.isOpen(round)
  }

  private displayed(row: AccountRow): boolean {
    return this.profiles.some((entry: AccountRow) => entry.id === row.id && entry.selected === row.selected &&
      entry.expired === row.expired && entry.title === row.title && entry.custom === row.custom &&
      profileNickname(entry) === profileNickname(row))
  }

  private rowKey(row: AccountRow, index: number, count: number): string {
    return JSON.stringify([row.id, profileName(row, index, count), profileNickname(row), row.selected, row.expired, row.custom])
  }

  private rowHeight(row: AccountRow): number {
    return (row.expired || row.selected || this.embedded) && profileNickname(row) ? 80 : 64
  }

  private listHeight(): number {
    return this.rows.slice(0, 4).reduce((height: number, row: AccountRow) => height + this.rowHeight(row), 4)
  }

  private close(): void {
    if (this.working && this.onWorking) return
    this.closed = true
    this.onClose(this.round)
  }

  private async refresh(): Promise<void> {
    if (this.embedded) return
    const round = this.round
    try {
      const rows = await AccountStore.list(this.platform)
      if (this.current(round)) this.rows = rows
    } catch { if (this.current(round)) this.error = '暂时无法读取本机账号' }
    finally { if (this.current(round)) this.loading = false }
  }

  private relogin(row: AccountRow): void {
    const round = this.round
    if (!this.current(round) || this.working || this.embedded && !this.displayed(row)) return
    if (AccountStore.canRelogin(this.platform, row.id)) {
      touchFeedback()
      this.onRelogin(round, row.id)
      return
    }
    this.getUIContext().showAlertDialog({
      title: '单独添加账号？',
      message: '无法核验原账号身份。添加账号会保留原账号和它的文件收藏。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '添加账号', action: () => {
        if (this.current(round) && !this.working && (!this.embedded || this.displayed(row))) this.onAdd(round)
      } }
    })
  }

  private async select(row: AccountRow): Promise<void> {
    if (!this.current(this.round) || this.working || this.embedded && !this.displayed(row)) return
    if (row.expired) { this.relogin(row); return }
    const platform = this.platform
    const round = this.round
    const changed = this.onChanged
    this.working = true
    this.onWorking?.(round, true)
    this.error = ''
    try {
      if (!row.selected) {
        await AccountStore.select(platform, row.id)
        // The account change survives dismissal, navigation does not.
        changed(platform, Presence.Check)
        if (this.current(round)) touchFeedback()
      }
      if (this.current(round) && (!this.embedded || row.selected)) this.onSelect(round)
    } catch { if (this.current(round)) this.error = '切换失败，请重试' }
    finally {
      if (this.current(round)) this.working = false
      this.onWorking?.(round, false)
    }
  }

  private async rename(row: AccountRow): Promise<void> {
    if (!this.current(this.round) || this.working || this.editing !== row.id || this.embedded && !this.displayed(row)) return
    const round = this.round
    const platform = this.platform
    const changed = this.onProfilesChanged
    this.working = true
    this.onWorking?.(round, true)
    this.error = ''
    try {
      await AccountStore.rename(platform, row.id, this.draft.trim())
      changed?.(platform)
      if (!this.current(round)) return
      this.editing = ''
      touchFeedback()
      await this.refresh()
    } catch { if (this.current(round)) this.error = '请输入不同的账号备注' }
    finally {
      if (this.current(round)) this.working = false
      this.onWorking?.(round, false)
    }
  }

  private async forget(row: AccountRow): Promise<void> {
    if (!this.current(this.round) || this.working || this.embedded && !this.displayed(row)) return
    const platform = this.platform
    const round = this.round
    const changed = this.onChanged
    const profilesChanged = this.onProfilesChanged
    this.working = true
    this.onWorking?.(round, true)
    this.error = ''
    try {
      await AccountStore.forget(platform, row.id)
      if (row.selected) changed(platform, Presence.Off)
      else profilesChanged?.(platform)
      if (!this.current(round)) return
      touchFeedback()
      await this.refresh()
    } catch { if (this.current(round)) this.error = '未能退出账号，请重试' }
    finally {
      if (this.current(round)) this.working = false
      this.onWorking?.(round, false)
    }
  }

  private confirm(row: AccountRow): void {
    const round = this.round
    const rows = this.embedded ? this.profiles : this.rows
    const index = rows.findIndex((entry: AccountRow) => entry.id === row.id)
    if (index < 0) return
    const valid = AccountStore.watching(this.platform)
    this.getUIContext().showAlertDialog({
      title: '退出' + this.label + '的“' + profileName(row, index, rows.length) + '”？',
      message: '将移除此账号的本机登录信息、播放进度、个人盘和分享内的文件收藏。其他账号、收藏的分享链接和已下载文件会保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '退出', fontColor: $r('app.color.warning'), action: () => {
        if (this.current(round) && valid()) this.forget(row)
      } }
    })
  }

  @Builder
  private accountMenu(row: AccountRow) {
    Menu() {
      if (row.id !== 'web') {
        MenuItem({ content: '账号备注', symbolEndIcon: fileCommandIcon('账号备注', $r('sys.symbol.square_and_pencil')) })
          .onClick(() => {
            if (!this.current(this.round) || this.working) return
            this.draft = row.custom ? row.title : ''
            this.editing = row.id
            this.error = ''
          })
      }
      MenuItem({ content: '重新登录', symbolEndIcon: fileCommandIcon('重新登录', $r('sys.symbol.arrow_clockwise')) })
        .onClick(() => this.relogin(row))
      MenuItem({ content: '退出账号', symbolEndIcon: fileCommandIcon('退出账号', $r('sys.symbol.power')) })
        .contentFontColor($r('app.color.warning')).onClick(() => {
          if (this.current(this.round) && !this.working) this.confirm(row)
        })
    }.width(224)
  }

  @Builder
  private account(row: AccountRow, index: number, count: number) {
    Row({ space: 6 }) {
      if (this.editing === row.id) {
        TextInput({ text: this.draft, placeholder: row.custom ? '清空后恢复默认名称' : '输入账号备注' })
          .layoutWeight(1).maxLength(32).cancelButton({ style: CancelButtonStyle.INPUT })
          .onChange((v: string) => { this.draft = v }).onSubmit(() => this.rename(row))
        IconAction({ glyph: $r('sys.symbol.xmark'), label: '取消', action: () => { this.editing = '' } })
        IconAction({ glyph: $r('sys.symbol.checkmark'), label: '保存备注', action: () => this.rename(row) })
      } else {
        Button({ type: ButtonType.Normal }) {
          Row({ space: 10 }) {
            SymbolGlyph(row.selected ? $r('sys.symbol.checkmark_circle') : $r('sys.symbol.person'))
              .fontSize(22).fontColor([row.selected ? $r('app.color.link') : $r('app.color.muted')])
            Column({ space: 2 }) {
              Text(profileName(row, index, count))
                .fontSize(16).fontColor($r('app.color.ink')).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              if (profileNickname(row)) {
                Text('网盘昵称 ' + profileNickname(row)).fontSize(13).fontColor($r('app.color.muted'))
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              if (row.expired || row.selected || this.embedded) {
                Text(row.expired ? '已过期，点按重新登录' : row.selected ? '当前账号' : '点按切换')
                  .fontColor(row.expired ? $r('app.color.warning') : row.selected ? $r('app.color.link') : $r('app.color.muted'))
                  .fontSize(13).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          }.width('100%')
        }.attributeModifier(pressLight).layoutWeight(1).constraintSize({ minHeight: 60 }).padding({ left: 6, right: 2 })
          .borderRadius(16).backgroundColor(Color.Transparent).onClick(() => this.select(row))
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(24).fontColor([$r('app.color.ink')])
        }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
          .accessibilityText(profileName(row, index, count) + '的更多操作').bindMenu(this.accountMenu(row))
      }
    }.width('100%').constraintSize({ minHeight: this.rowHeight(row) }).enabled(!this.working)
  }

  @Builder
  private sheet() {
    Column({ space: 12 }) {
      Row() {
        Text(this.label + '账号').fontSize(20).fontColor($r('app.color.ink')).fontWeight(FontWeight.Bold)
          .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        IconAction({ glyph: $r('sys.symbol.xmark'), label: '关闭', action: () => this.close() })
      }.width('100%')
      if (this.loading) {
        LoadingProgress().width(32).height(32)
      } else if (this.rows.length) {
        List() {
          ForEach(this.rows, (row: AccountRow, index: number) => {
            ListItem() { this.account(row, index, this.rows.length) }
          }, (row: AccountRow, index: number) => this.rowKey(row, index, this.rows.length))
        }.width('100%').height(this.listHeight())
          .divider({ strokeWidth: 0.5, color: $r('app.color.files_divider'), startMargin: 38 })
      } else if (!this.error) {
        Text('未登录').fontColor($r('app.color.muted')).fontSize(15).padding(12)
      }
      if (this.error) {
        Text(this.error).fontSize(14).fontColor($r('app.color.warning'))
      }
      Button() {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.plus')).fontSize(18).fontColor([Color.White])
          Text('添加账号').fontColor(Color.White).fontWeight(FontWeight.Medium).fontSize(16)
        }
      }.attributeModifier(pressLight).width('100%').height(44).backgroundColor($r('app.color.link'))
        .enabled(!this.working && !this.loading).onClick(() => this.onAdd(this.round))
    }.width('100%').padding({ top: 8, bottom: 24, left: 16, right: 16 })
  }

  build() {
    if (this.embedded) {
      Column() {
        ForEach(this.profiles, (row: AccountRow, index: number) => {
          Divider().strokeWidth(0.5).color($r('app.color.files_divider'))
          this.account(row, index, this.profiles.length)
        }, (row: AccountRow, index: number) => this.rowKey(row, index, this.profiles.length))
      }.width('100%').padding({ left: 24, right: 8 })
    } else {
      this.sheet()
    }
  }
}
