// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 PuraPily contributors
// aryue/PuraPily@da6cedceb1937bf0603ef1deb164baf1e2642994
// entry/src/main/ets/pages/VideoPlayerPage.ets
// Modified for Wenxi on 2026-12-31. Extract the fit and fill updateVideoSizeByScaleMode branches and handle missing metadata.

export interface VideoFrame {
  width: number
  height: number
}

export function fitVideo(containerWidth: number, containerHeight: number, width: number, height: number, fill: boolean = false): VideoFrame {
  const videoAspect = width / height
  if (!(containerWidth > 0 && containerHeight > 0 && width > 0 && height > 0) ||
    !Number.isFinite(containerWidth) || !Number.isFinite(containerHeight) || !Number.isFinite(videoAspect)) {
    return { width: 0, height: 0 }
  }
  let dw = containerWidth
  let dh = containerHeight
  if ((containerWidth / containerHeight > videoAspect) !== fill) {
    dw = containerHeight * videoAspect
  } else {
    dh = containerWidth / videoAspect
  }
  return { width: Math.max(1, dw), height: Math.max(1, dh) }
}
