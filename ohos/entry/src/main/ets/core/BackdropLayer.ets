import { WallScene, sceneOf, wallFrame, WallFrame } from './Backdrop'

export function cardEffect(frosted: boolean): BackgroundEffectOptions | undefined {
  if (!frosted) return undefined
  return { radius: 20, saturation: 1.12, brightness: 1.02, color: Color.Transparent,
    adaptiveColor: AdaptiveColor.DEFAULT }
}

// A subtle horizontal edge remains continuous across stacked file groups.
// This is a content fill, independent of the system material on menus and tabs.
export function cardLight(enabled: boolean, previewDark?: boolean): LinearGradientOptions | undefined {
  if (!enabled) return undefined
  const tone: ResourceColor = previewDark === undefined ? $r('app.color.card_light') :
    (previewDark ? '#14FFFFFF' : '#0A29557C')
  return { direction: GradientDirection.Right, colors: [[tone, 0], [Color.Transparent, 0.28],
    [Color.Transparent, 0.76], [tone, 1]] }
}

@Component
export struct BackdropLayer {
  @Prop scene: WallScene = sceneOf()
  @Prop uri: string = ''
  @Prop dark: boolean = false
  @Prop wide: boolean = false
  @Prop fullWidth: number = 0
  decoded: (uri: string) => void = () => {}
  @State private viewWidth: number = 0
  @State private viewHeight: number = 0
  failed: (uri: string) => void = () => {}

  private frame(): WallFrame {
    return wallFrame(this.viewWidth, this.viewHeight, this.scene.image, this.wide ? this.scene.wide : this.scene.phone)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.uri && this.scene.image && this.viewWidth > 0 && this.viewHeight > 0) {
        ForEach([this.uri], (source: string) => {
          Image(source).objectFit(ImageFit.Fill).width(this.frame().width).height(this.frame().height)
            .position({ x: this.frame().x, y: this.frame().y })
            .brightness(this.scene.brightness / 100)
            .blur(this.scene.blur * (this.fullWidth > 0 ? this.viewWidth / this.fullWidth : 1))
            .opacity(this.dark ? 0.34 : 0.41).draggable(false)
            .accessibilityLevel('no').onError(() => this.failed(source))
            .onComplete(event => { if (event?.loadingStatus === 1) this.decoded(source) })
        }, (source: string) => source)
      }
    }.width('100%').height('100%').clip(true).backgroundColor(this.dark ? '#000000' : '#F1F3F5')
      .hitTestBehavior(HitTestMode.None)
      .onAreaChange((_old: Area, next: Area) => {
        this.viewWidth = Number(next.width)
        this.viewHeight = Number(next.height)
      })
  }
}
