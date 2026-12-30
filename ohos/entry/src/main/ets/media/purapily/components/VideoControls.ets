// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 PuraPily contributors
// aryue/PuraPily@da6cedceb1937bf0603ef1deb164baf1e2642994
// entry/src/main/ets/components/VideoControls.ets
// Modified for Wenxi on 2026-12-31. Replace community actions with cloud tools, support safe insets and keep controls off the surface.

import { bufferedTrack } from '../utils/BufferedTrack'
import { HeaderGlassControl } from './HeaderGlassControl'
import { clock } from '../../MediaFormat'

@Component
export struct VideoControls {
  @Prop title: string
  @Prop currentTime: number
  @Prop duration: number
  @Prop bufferedUntil: number
  @Prop ready: boolean
  @Prop wide: boolean
  @Prop audioOnly: boolean = false
  @Prop lockable: boolean = false
  @Prop locked: boolean = false
  @Prop safeTop: number = 0
  @Prop safeLeft: number = 0
  @Prop safeRight: number = 0
  @Prop safeBottom: number = 0
  @BuilderParam transport: () => void = this.emptySlot
  @BuilderParam tools: () => void = this.emptySlot
  @BuilderParam headerActions: () => void = this.emptySlot
  onClose: () => void = () => {}
  onToggleLock: () => void = () => {}
  onSeekBarInteract: (dragging: boolean, value: number) => void = () => {}
  onSeekCancel: () => void = () => {}
  onBarHeight: (height: number) => void = () => {}

  @Builder
  private emptySlot() {}

  private hasSeekDuration(): boolean {
    return Number.isFinite(this.duration) && this.duration > 0;
  }

  private seekDisplayTime(): number {
    if (!this.hasSeekDuration() || !Number.isFinite(this.currentTime)) return 0;
    return Math.max(0, Math.min(this.duration, this.currentTime));
  }

  @Builder
  ReferenceSeekBar(barHeight: number, thumbSize: number, thumbColor: string) {
    Stack({ alignContent: Alignment.Start }) {
      // Keep buffered and played sections in the same native track geometry.
      // OutSet reserves more space than half the visible thumb, so an external
      // buffer layer leaks a white segment before the played section.
      // Do not mount a native slider with a temporary 1-second range: an early
      // resume callback can fill that range before the real duration arrives.
      if (this.hasSeekDuration()) {
        Slider({ value: this.seekDisplayTime(), min: 0, max: this.duration, step: 1, style: SliderStyle.OutSet })
          .id('player-seek').width('100%').height(barHeight).trackThickness(2).accessibilityText('播放进度')
          .trackColor(bufferedTrack(this.bufferedUntil, this.duration)).selectedColor('#82A8FF').blockColor(thumbColor)
          .blockSize({ width: thumbSize, height: thumbSize })
          .onChange((value: number, mode: SliderChangeMode) => {
            this.onSeekBarInteract(mode === SliderChangeMode.Begin || mode === SliderChangeMode.Moving, value);
          })
          .onTouch((event: TouchEvent) => {
            if (event.type === TouchType.Cancel) this.onSeekCancel();
          })
      } else {
        Row().width('100%').height(2).backgroundColor('#4DFFFFFF')
          .hitTestBehavior(HitTestMode.None)
      }
    }.width('100%').height(barHeight)
  }

  @Builder
  ReferenceFullscreenTopBar() {
    Row({ space: 6 }) {
      HeaderGlassControl({ label: '返回', glyph: $r('sys.symbol.chevron_left'), action: () => this.onClose() })
      Text(this.title).id('player-title').fontSize(this.wide ? 15 : 16).fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
      this.headerActions()
    }.width('100%')
      .padding({ left: Math.max(this.wide ? 18 : 12, this.safeLeft + 4),
        right: Math.max(this.wide ? 18 : 12, this.safeRight + 4),
        top: Math.max(this.wide ? 20 : 8, this.safeTop + 4), bottom: 24 })
      .alignItems(VerticalAlign.Center)
      .linearGradient({ direction: GradientDirection.Bottom, colors: [['#80000000', 0], ['#00000000', 1]] })
  }

  @Builder
  ReferenceLandscapeBottomControls() {
    Column() {
      if (this.wide && !this.audioOnly) {
        Row() {
          Text(clock(this.currentTime) + '/' + clock(this.duration))
            .fontSize(12).fontColor('#FFFFFF').maxLines(1)
        }.width('100%').height(22).padding({ left: 20, right: 20 }).alignItems(VerticalAlign.Center)
        this.ReferenceSeekBar(28, 8, '#FFFFFF')
      } else {
        Row({ space: 4 }) {
          Text(clock(this.currentTime)).fontSize(11).fontColor('#FFFFFF').maxLines(1)
          Column() {
            this.ReferenceSeekBar(36, 12, '#FFFFFF')
          }.layoutWeight(1)
          Text(clock(this.duration)).fontSize(11).fontColor('#FFFFFF').maxLines(1)
        }.width('100%').padding({ left: 8, right: 8 })
      }
      Row() {
        this.transport()
        if (!this.audioOnly) {
          Blank().hitTestBehavior(HitTestMode.None)
          this.tools()
        }
      }.width('100%').height(this.audioOnly ? 68 : this.wide ? 52 : 48).alignItems(VerticalAlign.Center)
        .justifyContent(this.audioOnly ? FlexAlign.Center : FlexAlign.Start)
    }.width('100%')
      .padding({ left: Math.max(this.wide ? 18 : 8, this.safeLeft + 4),
        right: Math.max(this.wide ? 18 : 8, this.safeRight + 4),
        top: 18, bottom: Math.max(this.audioOnly && !this.wide ? 20 : 8, this.safeBottom) })
      .onAreaChange((_old: Area, area: Area) => this.onBarHeight(Number(area.height)))
      .linearGradient({ direction: GradientDirection.Bottom, colors: [['#00000000', 0], ['#99000000', 1]] })
  }

  @Builder
  ReferenceLandscapeLockButton() {
    if (this.lockable) {
      Stack({ alignContent: Alignment.Center }) {
        HeaderGlassControl({ label: this.locked ? '解除屏幕锁定' : '锁定屏幕', selected: this.locked,
          glyph: this.locked ? $r('sys.symbol.lock') : $r('sys.symbol.lock_open'),
          glyphSize: 22, action: () => this.onToggleLock() })
      }.width(40).height(40)
        .position({ x: '100%', y: '50%' })
        .translate({ x: -40 - Math.max(this.wide ? 34 : 12, this.safeRight + 4), y: -20 }).zIndex(10)
    }
  }

  build() {
    Stack() {
      if (!this.locked) {
        Column() {
          this.ReferenceFullscreenTopBar()
          Blank().hitTestBehavior(HitTestMode.None)
          if (this.ready) {
            this.ReferenceLandscapeBottomControls()
          }
        }.width('100%').height('100%').hitTestBehavior(HitTestMode.None)
      }
      this.ReferenceLandscapeLockButton()
    }.width('100%').height('100%').hitTestBehavior(HitTestMode.None)
      .transition(TransitionEffect.OPACITY.animation({ duration: 160 }))
  }
}
