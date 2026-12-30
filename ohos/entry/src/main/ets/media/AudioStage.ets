import { audioDisplayTitle } from './MediaFormat'

@Component
export struct AudioStage {
  @Prop title: string
  @Prop format: string
  @Prop availableWidth: number
  @Prop availableHeight: number

  private horizontal(): boolean {
    return this.availableHeight < 310 && this.availableWidth >= 340
  }

  private diameter(): number {
    if (this.horizontal()) return Math.min(140, this.availableHeight - 8, this.availableWidth * 0.3)
    return Math.min(224, this.availableHeight - 136, this.availableWidth - 40)
  }

  @Builder
  private emblem() {
    if (this.diameter() >= 64) {
      Stack() {
        Row().width('88%').height('88%').backgroundColor('#1C081A30')
          .border({ radius: this.diameter() * 0.44, color: '#20FFFFFF', width: 0.5 })
        Row().width('76%').height('76%').backgroundColor('#1C081A30')
          .border({ radius: this.diameter() * 0.38, color: '#20FFFFFF', width: 0.5 })
        Row().width('64%').height('64%').backgroundColor('#26142643')
          .border({ radius: this.diameter() * 0.32, color: '#33FFFFFF', width: 0.5 })
        SymbolGlyph($r('sys.symbol.headphones')).fontSize(this.diameter() * 0.36).fontColor(['#F2FFFFFF'])
      }.width(this.diameter()).height(this.diameter())
        .linearGradient({ angle: 148, colors: [['#87ADDB', 0], ['#385990', 0.46], ['#192843', 1]] })
        .border({ radius: this.diameter() / 2, color: '#33FFFFFF', width: 1 }).clip(true)
        .accessibilityLevel('no-hide-descendants')
    }
  }

  @Builder
  private description() {
    Column({ space: 8 }) {
      Text(audioDisplayTitle(this.title)).fontColor('#F2FFFFFF').fontSize(22).fontWeight(FontWeight.Medium)
        .maxLines(this.availableHeight < 120 ? 1 : 2).textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(this.horizontal() ? TextAlign.Start : TextAlign.Center)
      if (this.availableHeight >= 76 && this.format) {
        Text(this.format.toUpperCase()).fontSize(14).fontColor('#B3FFFFFF').maxLines(1)
      }
    }.alignItems(this.horizontal() ? HorizontalAlign.Start : HorizontalAlign.Center)
  }

  build() {
    if (this.horizontal()) {
      Row({ space: 24 }) {
        this.emblem()
        Column() {
          this.description()
        }.alignItems(HorizontalAlign.Start).constraintSize({ maxWidth: '62%' })
      }.constraintSize({ maxWidth: 580 }).alignItems(VerticalAlign.Center)
    } else {
      Column({ space: 28 }) {
        this.emblem()
        this.description()
      }.constraintSize({ maxWidth: 440 }).alignItems(HorizontalAlign.Center)
    }
  }
}
