import { Sections } from '../core/Controls'
import { fixedLight, pressLight, supportsPressLight } from '../core/TouchLight'
import { PlayerIcon } from './PlayerControls'

// Video tools remain dark against the playback surface in both app themes.
const accent = '#94BCFF'
const primary = '#F2FFFFFF'
const secondary = '#A6FFFFFF'
const tile = '#14FFFFFF'

@Component
export struct FrameChoice {
  @Prop fillWindow: boolean = false
  @Prop selected: boolean = false
  action: () => void = () => {}

  build() {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 10 }) {
        // The two previews show the same frame inside the same viewport.
        // Only the scale changes. No thumbnails or private video frames are read.
        Stack() {
          Stack() {
            SymbolGlyph($r('sys.symbol.play_fill')).fontSize(this.fillWindow ? 22 : 16)
              .fontColor([this.selected ? '#183458' : '#34363B'])
          }.width(this.fillWindow ? 84 : 60).height(this.fillWindow ? 56 : 40)
            .backgroundColor(this.selected ? accent : '#C5C9D0')
        }.width(84).height(40).borderRadius(7).backgroundColor('#101114').clip(true)
        Row({ space: 4 }) {
          if (this.selected) {
            SymbolGlyph($r('sys.symbol.checkmark')).fontSize(14).fontWeight(FontWeight.Bold).fontColor([accent])
          }
          Text(this.fillWindow ? '填满屏幕' : '适应屏幕').fontSize(15).fontWeight(FontWeight.Medium)
            .fontColor(this.selected ? accent : primary).maxLines(1)
        }
      }.width('100%').padding({ top: 16, bottom: 14 })
    }.width('100%').borderRadius(18).padding(0)
      .backgroundColor(this.selected ? '#284B86DE' : tile)
      .border({ width: 1.5, color: this.selected ? accent : Color.Transparent, radius: 18 })
      .attributeModifier(supportsPressLight() ? fixedLight : pressLight)
      .accessibilityText(this.fillWindow ? '填满屏幕，等比裁切边缘' : '适应屏幕，完整显示')
      .accessibilitySelected(this.selected).onClick(() => this.action())
  }
}

@Component
export struct PlaybackRates {
  @Prop regular: number[]
  @Prop held: number[]
  @Prop speed: number
  @Prop holdRate: number
  @State private mode: number = 0
  choose: (rate: number, longPress: boolean) => void = () => {}

  private buttonSpan(index: number): number {
    const count = this.mode === 0 ? this.regular.length : this.held.length
    if (count === 5 && index >= 3) return 6
    return count >= 12 ? 3 : 4
  }

  build() {
    Column({ space: 12 }) {
      Sections({ darkSurface: true, labels: ['播放倍速', '长按倍速'], selected: this.mode,
        choose: (index: number) => { this.mode = index } })
      GridRow({ columns: 12, gutter: { x: 8, y: 8 } }) {
        ForEach(this.mode === 0 ? this.regular : this.held, (rate: number, index: number) => {
          GridCol({ span: this.buttonSpan(index) }) {
            Button(rate + '×', { type: ButtonType.Normal }).height(44).width('100%').borderRadius(14)
              .fontSize(15).fontWeight(FontWeight.Medium).padding({ left: 2, right: 2 }).maxFontScale(1.2)
              .fontColor((this.mode === 0 ? this.speed : this.holdRate) === rate ? '#B3D2FF' : primary)
              .backgroundColor((this.mode === 0 ? this.speed : this.holdRate) === rate ? '#604276C5' : tile)
              .attributeModifier(pressLight)
              .accessibilityText((this.mode === 0 ? '播放' : '长按') + rate + '倍速')
              .accessibilitySelected((this.mode === 0 ? this.speed : this.holdRate) === rate)
              .onClick(() => this.choose(rate, this.mode !== 0))
          }
        }, (rate: number) => this.mode + '-' + rate)
      }.width('100%')
    }.width('100%')
  }
}

@Component
export struct OptionTitle {
  @Prop label: string

  build() {
    Text(this.label).fontSize(14).fontWeight(FontWeight.Medium).fontColor(secondary)
      .width('100%').padding({ left: 8, top: 4, bottom: 2 }).accessibilityLevel('yes')
  }
}

@Component
export struct OptionRow {
  @Prop label: string
  @Prop glyph: Resource
  @Prop selected: boolean = false
  @Prop busy: boolean = false
  @Prop opensPage: boolean = false
  @Prop insetLine: boolean = false
  action: () => void = () => {}

  build() {
    Column() {
      Button({ type: ButtonType.Normal }) {
        Row({ space: 12 }) {
          if (this.busy) {
            LoadingProgress().width(22).height(22).color(accent)
          } else {
            SymbolGlyph(this.glyph).fontColor([this.selected ? accent : primary]).fontSize(21)
          }
          Text(this.label).layoutWeight(1).fontSize(16).maxLines(2)
            .fontColor(this.selected ? accent : primary)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
          if (this.busy || this.selected) {
            SymbolGlyph(this.busy ? $r('sys.symbol.xmark') : $r('sys.symbol.checkmark')).fontSize(18)
              .fontColor([this.selected ? accent : secondary])
          } else if (this.opensPage) {
            SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([secondary])
          }
        }.width('100%').constraintSize({ minHeight: 50 })
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      }.width('100%').padding(0).backgroundColor(Color.Transparent)
        .attributeModifier(pressLight)
        .accessibilityText(this.busy ? '取消载入 ' + this.label : this.label)
        .accessibilitySelected(this.selected).onClick(() => this.action())
      if (this.insetLine) { Divider().strokeWidth(0.5).color('#24FFFFFF').margin({ left: 49, right: 16 }) }
    }.width('100%')
  }
}

@Component
export struct PlayerSwitch {
  @Prop label: string
  @Prop value: boolean
  @Prop glyph: Resource
  change: (value: boolean) => void = () => {}

  build() {
    Row({ space: 12 }) {
      SymbolGlyph(this.glyph).fontColor([primary]).fontSize(20)
      Text(this.label).fontSize(16).fontColor(primary).layoutWeight(1).maxLines(2)
      Toggle({ type: ToggleType.Switch, isOn: this.value }).selectedColor('#317AF7')
        .accessibilityText(this.label).onChange((value: boolean) => this.change(value))
    }.width('100%').constraintSize({ minHeight: 54 }).padding({ left: 16, right: 12 })
  }
}

@Component
export struct PlayerAdjust {
  @Prop label: string
  @Prop text: string
  @Prop value: number
  @Prop min: number
  @Prop max: number
  @Prop step: number
  change: (value: number) => void = () => {}

  build() {
    Row({ space: 4 }) {
      Text(this.label).fontSize(15).minFontSize(12).maxFontSize(15).maxLines(1).fontColor(primary).width(68)
      Slider({ min: this.min, max: this.max, value: this.value, step: this.step }).layoutWeight(1)
        .selectedColor(accent).trackColor('#33FFFFFF').blockColor(Color.White)
        .blockSize({ width: 18, height: 18 })
        .accessibilityText(this.label + ' ' + this.text).onChange((value: number) => this.change(value))
      Text(this.text).fontSize(14).minFontSize(12).maxFontSize(14).maxLines(1).fontColor(secondary)
        .textAlign(TextAlign.End).width(this.min < 0 ? 68 : 42)
    }.width('100%').constraintSize({ minHeight: 52 }).padding({ left: 16, right: 16 })
  }
}

@Component
export struct ToolButton {
  @Prop label: string
  @Prop glyph: Resource
  action: () => void = () => {}

  build() {
    Button({ type: ButtonType.Normal }) {
      Column({ space: 6 }) {
        SymbolGlyph(this.glyph).fontSize(24).fontColor([primary])
        Text(this.label).fontSize(13).fontColor(primary).maxLines(1).minFontSize(11).maxFontSize(13)
      }.width('100%').padding({ top: 11, bottom: 10 })
    }.width('100%').padding(0).borderRadius(16).backgroundColor(tile)
      .attributeModifier(pressLight).accessibilityText(this.label).onClick(() => this.action())
  }
}

@Component
export struct SkipTime {
  @Prop label: string
  @Prop seconds: number
  change: (value: number) => void = () => {}

  build() {
    Row({ space: 2 }) {
      Text(this.label).fontSize(16).fontColor(primary).layoutWeight(1)
      PlayerIcon({ label: '减少' + this.label, glyph: $r('sys.symbol.minus'),
        available: this.seconds > 0, action: () => this.change(Math.max(0, this.seconds - 5)) })
      Text(this.seconds > 0 ? this.seconds + ' 秒' : '关闭').fontSize(14).fontColor(secondary)
        .width(56).maxLines(1).minFontSize(12).maxFontSize(14).textAlign(TextAlign.Center)
      PlayerIcon({ label: '增加' + this.label, glyph: $r('sys.symbol.plus'),
        available: this.seconds < 600, action: () => this.change(Math.min(600, this.seconds + 5)) })
    }.width('100%').constraintSize({ minHeight: 52 }).padding({ left: 16, right: 6 })
  }
}

// The native sheet may still be leaving as the landscape overlay appears.
// Each mounted list must own its own ArkUI Scroller during that transition.
@Component
export struct EpisodeList {
  @Prop @Watch('focusCurrent') rows: number[] = []
  @Prop selected: number = -1
  @Prop now: string = ''
  titleOf: (index: number) => string = () => ''
  progressOf: (index: number) => string = () => ''
  choose: (index: number) => void = () => {}
  private scroller: Scroller = new Scroller()

  private focusCurrent(): void {
    if (!this.rows.length) return
    const index = this.rows.indexOf(this.selected)
    this.scroller.scrollToIndex(Math.max(0, index), false, index < 0 ? ScrollAlign.START : ScrollAlign.CENTER)
  }

  build() {
    List({ scroller: this.scroller }) {
      Repeat<number>(this.rows).each((row: RepeatItem<number>) => {
        ListItem() {
          Button({ type: ButtonType.Normal }) {
            Row({ space: 8 }) {
              if (row.item === this.selected) {
                SymbolGlyph($r('sys.symbol.play_fill')).fontSize(15).fontColor(['#94BCFF'])
              }
              Text(this.titleOf(row.item)).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .ellipsisMode(EllipsisMode.CENTER).fontWeight(row.item === this.selected ?
                  FontWeight.Medium : FontWeight.Regular)
                .fontColor(row.item === this.selected ? '#94BCFF' : '#F2FFFFFF').fontSize(16).layoutWeight(1)
              Text(row.item === this.selected ? this.now : this.progressOf(row.item)).fontColor('#A6FFFFFF').fontSize(13)
            }.width('100%')
          }.attributeModifier(pressLight).width('100%').height(52)
            .accessibilitySelected(row.item === this.selected)
            .backgroundColor(row.item === this.selected ? '#284B86DE' : Color.Transparent)
            .padding({ left: 14, right: 14 }).onClick(() => this.choose(row.item))
        }
      }).key((index: number) => index.toString()).virtualScroll()
    }.height('100%').width('100%').backgroundColor('#12FFFFFF').borderRadius(18).clip(true)
      .divider({ strokeWidth: 0.5, color: '#20FFFFFF', startMargin: 14, endMargin: 14 })
      .onAppear(() => this.focusCurrent())
  }
}
