// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 PuraPily contributors
// aryue/PuraPily@da6cedceb1937bf0603ef1deb164baf1e2642994
// entry/src/main/ets/services/PlaybackSeek.ets
// Modified for Wenxi on 2026-12-31. Keep the native single-stream queue and register synchronous seek acknowledgements.

import { media } from '@kit.MediaKit';
import type { PlaybackPlayer } from './PlaybackPlayer';

export interface PendingPlaybackSeek {
  target: number;
  fast: boolean;
  resetControls: boolean;
}

/** A seek in flight needs only the latest requested destination. */
export class PlaybackSeekQueue {
  private pending: PendingPlaybackSeek | null = null;

  replace(target: number, fast: boolean, resetControls: boolean): void {
    this.pending = { target, fast, resetControls };
  }

  hasPending(): boolean { return this.pending !== null; }

  differsFrom(target: number): boolean {
    return this.pending !== null && Math.abs(this.pending.target - target) > 0.05;
  }

  take(): PendingPlaybackSeek | null {
    const pending = this.pending;
    this.pending = null;
    return pending;
  }
}

/** Register before seek(), which may acknowledge during the SDK call. */
export function seekPlaybackTrack(video: PlaybackPlayer, targetMs: number, fast: boolean): void {
  video.seek(targetMs, fast ? media.SeekMode.SEEK_CLOSEST : media.SeekMode.SEEK_PREV_SYNC);
}
