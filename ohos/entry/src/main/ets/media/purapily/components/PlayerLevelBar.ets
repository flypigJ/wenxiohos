// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 本项目作者 (PuraPily, aryue)
// https://github.com/aryue/PuraPily/blob/da6cedceb1937bf0603ef1deb164baf1e2642994/entry/src/main/ets/components/PlayerLevelBar.ets
// Modified 2026-12-31 for Wenxi. Removed device and accessory detection and constrained this display-only HUD to public APIs.

import { uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { NativeSlider } from '../controlcenter/components/NativeSlider';

/** ControlCenterLab 1.0.28 display-only adapter. Playback owns all input and system writes. */
@Component
export struct PlayerLevelBar {
  @Prop @Watch('syncValue') progress: number = 0;
  @Prop kind: string = 'volume';
  @Prop barWidth: number = 64;
  @Prop barHeight: number = 144;
  @Prop adjusting: boolean = false;
  @State private value: number = 0;

  aboutToAppear(): void { this.syncValue(); }

  private syncValue(): void {
    this.value = Number.isFinite(this.progress) ? Math.max(0, Math.min(1, this.progress)) : 0;
  }

  private titleOptions(): NavigationTitleOptions {
    const options: NavigationTitleOptions = { backgroundColor: Color.Transparent };
    if (deviceInfo.sdkApiVersion < 26) { return options; }
    if (deviceInfo.apiAvailable('26.0.0')) {
      options.systemMaterial = uiMaterial.Material.empty;
    }
    return options;
  }

  @Builder
  private slider(kind: string) {
    NativeSlider({ value: this.value, kind: kind, adjusting: this.adjusting })
  }

  @Builder
  private status() {
    Row() {
      if (this.kind === 'volume') { this.slider('volume'); }
      else { this.slider('sun'); }
    }.width(136).height(216).justifyContent(FlexAlign.Center)
      .hitTestBehavior(HitTestMode.None)
  }

  build() {
    Stack() {
      Stack() {
        WithTheme({ colorMode: ThemeColorMode.DARK }) {
          Navigation() { Column().height(0) }
            .title({ builder: this.status, height: 216 }, this.titleOptions())
            .titleMode(NavigationTitleMode.Mini).hideBackButton(true).hideToolBar(true)
            .mode(NavigationMode.Stack)
            .width(136).height(216).backgroundColor(Color.Transparent)
            .hitTestBehavior(HitTestMode.None)
        }
      }.width(136).height(216).position({ x: (this.barWidth - 136) / 2, y: (this.barHeight - 216) / 2 })
    }.width(this.barWidth).height(this.barHeight)
      .id(`player-${this.kind}-bar`).hitTestBehavior(HitTestMode.None)
      .accessibilityText(`${this.kind === 'volume' ? '音量' : '亮度'} ${Math.round(this.value * 100)}%`)
  }
}
