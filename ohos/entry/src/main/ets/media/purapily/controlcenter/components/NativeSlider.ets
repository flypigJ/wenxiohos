// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 本项目作者 (PuraPily, aryue)
// https://github.com/aryue/PuraPily/blob/da6cedceb1937bf0603ef1deb164baf1e2642994/entry/src/main/ets/controlcenter/components/NativeSlider.ets
// Modified 2026-12-31 for Wenxi. Retained the vertical display, press and progress animations. Replaced firmware assets with system symbols and removed gestures, particles, snapshot distortion and private material paths.

import { curves } from '@kit.ArkUI';
import { PressController } from '../model/PressController';
import { ImmersiveShellMaterial } from '../material/ImmersiveShellMaterial';
import { ProgressFill } from '../material/ProgressFill';

@Component
export struct NativeSlider {
  @Prop @Watch('valueChanged') value: number = 0;
  @Prop kind: string = 'sun';
  @Prop @Watch('syncAdjusting') adjusting: boolean = false;
  @State private chosen: boolean = false;
  @State private buttonZoom: number = 1;
  @State private innerZoomX: number = 1;
  @State private innerZoomY: number = 1;
  @State private lightIntensity: number = 0;
  @State private uiValue: number = 0;
  private pressController: PressController | null = null;
  private appeared: boolean = false;
  private adjustmentTimer: number = -1;
  private feedbackActive: boolean = false;
  private shell: ImmersiveShellMaterial = new ImmersiveShellMaterial();

  private sourceY(): number {
    return this.heightVp() / 2 +
      (this.trackVp() / 2 - Math.max(0, Math.min(this.trackVp(), this.uiValue))) * this.innerZoomY;
  }

  private cancelAdjustmentTimer(): void {
    if (this.adjustmentTimer !== -1) { clearTimeout(this.adjustmentTimer); this.adjustmentTimer = -1; }
  }

  private syncAdjusting(): void {
    if (!this.appeared) { return; }
    this.cancelAdjustmentTimer();
    if (this.adjusting) { this.startAdjustment(); }
    else { this.finishAdjustment(); }
  }

  private valueChanged(): void {
    if (!this.appeared) { return; }
    this.syncProgress();
    this.cancelAdjustmentTimer();
    this.startAdjustment();
    // A hardware volume change can arrive without an active player gesture.
    if (!this.adjusting) {
      this.adjustmentTimer = setTimeout(() => {
        this.adjustmentTimer = -1;
        if (this.appeared && !this.adjusting) { this.finishAdjustment(); }
      }, 600);
    }
  }

  private contact(): PressController {
    if (this.pressController === null) {
      this.pressController = new PressController({
        schedule: (callback: () => void, delay: number): number => setTimeout(callback, delay),
        cancel: (id: number): void => { clearTimeout(id); },
        outerChanged: (pressed: boolean): void => {
          if (!this.appeared) { return; }
          this.getUIContext().animateTo({ curve: curves.interpolatingSpring(0, 1, 180, 20) }, () => {
            this.buttonZoom = pressed ? 1.1 : 1;
          });
        },
        contactChanged: (pressed: boolean): void => {
          if (!this.appeared) { return; }
          this.getUIContext().animateTo({ curve: curves.springMotion(0.3, 1) }, () => {
            this.lightIntensity = pressed ? 1 : 0;
          });
        },
        innerChanged: (selected: boolean): void => {
          if (!this.appeared) { return; }
          this.chosen = selected;
          this.getUIContext().animateTo({ curve: curves.responsiveSpringMotion(0.28, 1, 0) }, () => {
            this.innerZoomX = selected ? this.widthVp() / this.innerWidthVp() : 1;
            this.innerZoomY = selected ? this.heightVp() / this.innerHeightVp() : 1;
          });
        }
      });
    }
    return this.pressController;
  }

  private widthVp(): number { return 64; }
  private heightVp(): number { return 144; }
  private trackVp(): number { return 128; }
  private innerWidthVp(): number { return 48; }
  private innerHeightVp(): number { return this.trackVp(); }

  aboutToAppear(): void {
    this.uiValue = this.value * this.trackVp();
    this.appeared = true;
    this.syncAdjusting();
  }

  private syncProgress(): void {
    this.getUIContext().animateTo({ curve: curves.responsiveSpringMotion(0.1, 1, 0) }, () => {
      this.uiValue = this.value * this.trackVp();
    });
  }

  aboutToDisappear(): void {
    this.appeared = false;
    this.feedbackActive = false;
    this.cancelAdjustmentTimer();
    this.pressController?.dispose();
    this.pressController = null;
  }

  private startAdjustment(): void {
    if (this.feedbackActive) { return; }
    this.feedbackActive = true;
    this.contact().down();
    this.contact().startDragging();
  }

  private finishAdjustment(): void {
    if (!this.feedbackActive) { return; }
    this.feedbackActive = false;
    this.contact().endDragging();
    this.contact().up();
  }

  private glyph(): Resource {
    if (this.kind !== 'volume') { return $r('sys.symbol.sun_max_fill'); }
    if (this.value <= 0) { return $r('sys.symbol.speaker_slash_fill'); }
    if (this.value < 1 / 3) { return $r('sys.symbol.speaker_wave_1_fill'); }
    if (this.value < 2 / 3) { return $r('sys.symbol.speaker_wave_2_fill'); }
    return $r('sys.symbol.speaker_wave_3_fill');
  }

  @Builder
  private surface() {
    Stack({ alignContent: Alignment.Center }) {
      Stack({ alignContent: Alignment.Bottom }) {
        // Only the complete track is rounded. The percentage fill has a straight trailing edge.
        ProgressFill({ fillWidth: this.uiValue, trackWidth: this.trackVp(),
          shellWidth: this.heightVp(), vertical: true, surfaceHighlight: true, differentiatedFill: true,
          chosen: this.chosen, lightX: this.widthVp() / 2, lightY: this.sourceY(),
          intensity: this.lightIntensity })
      }.width(this.innerWidthVp()).height(this.innerHeightVp()).borderRadius(32).clip(true)
        .scale({ x: this.innerZoomX, y: this.innerZoomY })
        .hitTestBehavior(HitTestMode.None)
    }
    // A transformed child clip becomes elliptical. This final, unscaled shell clip
    // constrains the fill and highlights before the shell scales.
    .width(this.widthVp()).height(this.heightVp()).borderRadius(32).clip(true)
  }

  build() {
    Stack() {
      this.surface()
      SymbolGlyph(this.glyph()).fontSize(28)
        .fontColor([this.chosen && this.uiValue >= 38 ? Color.Black : Color.White])
        .rotate({ angle: this.kind === 'sun' ? this.uiValue * 90 / this.trackVp() : 0 })
        .width(28).height(28)
        .position({ x: 18, y: this.heightVp() - 46 })
        .hitTestBehavior(HitTestMode.None)
    }.width(this.widthVp()).height(this.heightVp())
      .scale({ x: this.buttonZoom, y: this.buttonZoom })
      .borderRadius(32)
      .attributeModifier(this.shell)
      .hitTestBehavior(HitTestMode.None)
  }
}
