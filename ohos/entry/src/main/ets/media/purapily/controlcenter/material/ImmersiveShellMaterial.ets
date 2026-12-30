// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 本项目作者 (PuraPily, aryue)
// https://github.com/aryue/PuraPily/blob/da6cedceb1937bf0603ef1deb164baf1e2642994/entry/src/main/ets/controlcenter/material/ImmersiveShellMaterial.ets
// Modified 2026-12-31 for Wenxi. Kept the public ultra-thin title-bar material and removed probes and capture modes.

import { uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';

// The display-only slider lives in Navigation's custom title.
export class ImmersiveShellMaterial implements AttributeModifier<CommonAttribute> {
  applyNormalAttribute(instance: CommonAttribute): void {
    if (deviceInfo.sdkApiVersion >= 26) {
      if (deviceInfo.apiAvailable('26.0.0')) {
        if (uiMaterial.isImmersiveMaterialSupported()) {
          instance.backgroundColor(Color.Transparent).backgroundEffect(undefined)
            .systemMaterial(new uiMaterial.ImmersiveMaterial({
              style: uiMaterial.ImmersiveStyle.ULTRA_THIN, materialColor: Color.Transparent, applyShadow: false,
              colorInvert: false, interactive: false, lightEffect: null
            }));
          return;
        }
      }
    }
    instance.backgroundColor('#CC242527');
  }
}
