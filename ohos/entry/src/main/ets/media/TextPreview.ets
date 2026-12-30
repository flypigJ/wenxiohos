import { IconAction } from '../core/Controls'
import { pressLight } from '../core/TouchLight'
import { DirectoryRows } from '../cloud/DirectoryRows'
import { syntaxRuns, textLanguage, TextRun } from './TextSyntax'

@Component
export struct TextPreview {
  title: string = ''
  content: string = ''
  encoding: string = ''
  truncated: boolean = false
  copy: (content: string) => void = () => {}
  private lines: DirectoryRows<string> = new DirectoryRows<string>()
  private horizontal: Scroller = new Scroller()
  private language: string = ''
  private columns: number = 0
  private highlight: boolean = false
  @State private wrap: boolean = true
  @State private font: number = 16

  aboutToAppear(): void {
    this.language = textLanguage(this.title)
    this.wrap = !this.language
    this.font = this.language ? 14 : 16
    this.highlight = !!this.language && this.content.length <= 64000
    const lines = this.content.split('\n')
    // Size one shared horizontal scroller. In long documents only the
    // visible lines build their text spans.
    for (const line of lines) {
      let width = 0
      for (let i = 0; i < line.length; i++) {
        const code = line.charCodeAt(i)
        width += code === 9 ? 8 : code < 128 ? 1 : 2
      }
      this.columns = Math.max(this.columns, width)
    }
    this.lines.replace(lines)
  }

  private textColor(tone: string): Resource {
    if (tone === 'keyword') return $r('app.color.link')
    if (tone === 'literal') return $r('app.color.done')
    if (tone === 'number') return $r('app.color.warning')
    if (tone === 'comment') return $r('app.color.muted')
    return $r('app.color.ink')
  }

  @Builder
  private sizes() {
    Menu() {
      ForEach([12, 14, 16, 18, 20, 24, 28, 32], (size: number) => {
        MenuItem({ content: size + ' 号' }).selected(this.font === size).selectIcon(true)
          .onClick(() => { this.font = size })
      }, (size: number) => String(size))
    }
  }

  @Builder
  private controls() {
    Row({ space: 4 }) {
      Text(this.language ? this.language + ' · ' + this.encoding : this.encoding)
        .fontSize(13).fontColor($r('app.color.muted')).layoutWeight(1)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.return_down_left')).fontSize(20)
          .fontColor([this.wrap ? $r('app.color.link') : $r('app.color.ink')])
      }.attributeModifier(pressLight).width(40).height(40)
        .backgroundColor(this.wrap ? $r('app.color.soft') : Color.Transparent)
        .accessibilityText(this.wrap ? '关闭自动换行' : '开启自动换行').accessibilitySelected(this.wrap)
        .onClick(() => {
          this.horizontal.scrollTo({ xOffset: 0, yOffset: 0, animation: false })
          this.wrap = !this.wrap
        })
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.textformat')).fontSize(20).fontColor([$r('app.color.ink')])
      }.attributeModifier(pressLight).width(40).height(40).backgroundColor(Color.Transparent)
        .accessibilityText('文字大小 ' + this.font + ' 号').bindMenu(this.sizes())
      IconAction({ glyph: $r('sys.symbol.doc_text_on_doc_text'), label: this.truncated ? '复制当前预览内容' : '复制全部',
        action: () => { this.copy(this.content) } })
    }.width('100%').padding({ left: 18, right: 12, top: 4, bottom: 4 })
  }

  @Builder
  private line(text: string, index: number) {
    Row({ space: 10 }) {
      if (this.language) {
        Text((index + 1).toString()).width((String(this.lines.totalCount()).length * this.font * 0.72 + 4) + 'fp')
          .textAlign(TextAlign.End).fontSize(this.font).fontFamily('monospace')
          .lineHeight(this.font * 1.65).fontColor($r('app.color.muted')).accessibilityLevel('no')
      }
      Text() {
        if (this.highlight && text) {
          ForEach(syntaxRuns(text, this.language), (run: TextRun) => {
            Span(run.text).fontColor(this.textColor(run.tone))
          }, (_run: TextRun, i: number) => String(i))
        } else {
          Span(text)
        }
      }.fontColor($r('app.color.ink')).fontSize(this.font).lineHeight(this.font * 1.65)
        .fontFamily(this.language || !this.wrap ? 'monospace' : 'HarmonyOS Sans')
        .copyOption(CopyOptions.LocalDevice).layoutWeight(1)
        .constraintSize({ minHeight: (this.font * 1.65) + 'fp' })
    }.width('100%').alignItems(VerticalAlign.Top).padding({ left: 16, right: 16 })
  }

  build() {
    Column() {
      if (this.content) {
        this.controls()
        if (this.truncated) {
          Text('文件较大，当前预览仅显示前 ' + this.content.length + ' 个字符')
            .fontColor($r('app.color.muted')).fontSize(12).padding({ left: 18, right: 18, bottom: 8 }).width('100%')
        }
        Scroll(this.horizontal) {
          List() {
            LazyForEach(this.lines, (text: string, i: number) => {
              ListItem() { this.line(text, i) }
            }, (_text: string, i: number) => this.lines.key(i))
          }.height('100%').cachedCount(6).contentStartOffset(8).contentEndOffset(24)
            .width(this.wrap ? '100%' : ((this.columns + 8) * this.font * 0.72 + 52) + 'fp')
            .constraintSize({ minWidth: '100%' })
        }.scrollable(ScrollDirection.Horizontal).width('100%').layoutWeight(1).align(Alignment.Start)
      } else {
        Text('文件为空').fontColor($r('app.color.muted'))
      }
    }.width('100%').height('100%').justifyContent(FlexAlign.Center)
  }
}
