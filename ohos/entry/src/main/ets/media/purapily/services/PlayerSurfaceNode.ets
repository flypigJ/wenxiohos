// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 PuraPily contributors
// aryue/PuraPily@da6cedceb1937bf0603ef1deb164baf1e2642994
// entry/src/main/ets/services/PlayerSurfaceNode.ets
// Modified for Wenxi on 2026-12-31. Keep one page host, use the existing PiP controller and cancel stale waits.

import { FrameNode, NodeController, Size, UIContext, typeNode } from '@kit.ArkUI';

/** Keep one Surface per active playback page across in-place layout changes. */
export class PlayerSurface {
  readonly controller: XComponentController;
  private root_: typeNode.Stack | null = null;
  private surface_: typeNode.XComponent | null = null;
  private width_: number = 640;
  private height_: number = 360;

  constructor(controller: XComponentController) {
    this.controller = controller;
  }

  ensure(ui: UIContext, width: number = 640, height: number = 360): void {
    if (!this.surface_) {
      const surface = typeNode.createNode(ui, 'XComponent', {
        type: XComponentType.SURFACE,
        controller: this.controller
      });
      surface.attribute.width(width).height(height);
      this.surface_ = surface;
    }
    if (!this.root_) {
      const root = typeNode.createNode(ui, 'Stack');
      root.attribute.width(width).height(height);
      root.appendChild(this.surface_);
      this.root_ = root;
    }
    this.resize(width, height);
  }

  resize(width: number, height: number): void {
    this.width_ = Math.max(1, width);
    this.height_ = Math.max(1, height);
    this.root_?.attribute.width(this.width_).height(this.height_);
    this.surface_?.attribute.width(this.width_).height(this.height_);
  }

  root(): typeNode.Stack | null { return this.root_; }
  surfaceId(): string {
    try { return this.controller.getXComponentSurfaceId(); } catch { return ''; }
  }

  waitSurface(current: () => boolean, timeoutMs: number = 3000): Promise<string> {
    return new Promise<string>((resolve: (id: string) => void) => {
      const start = Date.now();
      const tick = (): void => {
        if (!current()) { resolve(''); return; }
        const id = this.surfaceId();
        if (id && id !== '0') { resolve(id); return; }
        if (Date.now() - start >= timeoutMs) { resolve(''); return; }
        setTimeout(tick, 16);
      };
      tick();
    });
  }
}

/** 每个播放页一个 NodeController，mount 自己那条 PlayerSurface 的根节点。 */
export class PlayerSurfaceHost extends NodeController {
  private node: PlayerSurface;
  private unavailable: boolean = false;

  constructor(node: PlayerSurface) {
    super();
    this.node = node;
  }

  makeNode(ui: UIContext): FrameNode | null {
    try {
      this.node.ensure(ui, 640, 360);
      return this.node.root();
    } catch {
      this.unavailable = true;
      return null;
    }
  }

  waitSurface(current: () => boolean): Promise<string> { return this.node.waitSurface((): boolean => !this.unavailable && current()); }

  /** 首次挂载/复用时先把 Surface 同步到 NodeContainer 的实际尺寸，不等 onAreaChange。 */
  aboutToResize(size: Size): void {
    this.node.resize(Number(size.width) || 1, Number(size.height) || 1);
  }
}
