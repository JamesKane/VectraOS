// SPDX-License-Identifier: BSD-3-Clause

// Kit's windows drawn on the GPU (kit(2), uigpu(2); D193): a program that links KitGPU and asks (`drawOnGPU`) has
// each window's frames drawn by UIGPU (the display list UICore built, by Loinnir into the window's own image, with
// no copy), where it has a GPU to draw with, and by the CPU where it has none or the GPU can't draw a frame. It is a
// library of its own so that a Kit program that doesn't ask doesn't link the GPU stack.

import Kit
import KitPlatform
import Loinnir
import UICore
import UIGPU
import VX

/// One window's GPU: a Loinnir bound to the window, whose frames are an sRGB ring, and UIGPU's renderer on it.
@MainActor final class UIGPUWindow: WindowGPU {
  let gpu: Loinnir
  let renderer: UIGPURenderer

  init(gpu: Loinnir, renderer: UIGPURenderer) {
    self.gpu = gpu
    self.renderer = renderer
  }

  func draw(_ painter: Painter, size: (width: Int, height: Int), background: UInt32, config: Configure,
            loop: inout Loop) -> GPUFrame
  {
    renderer.maxInstances = KitGPU.maxQuads
    do throws(LoinnirError) {
      guard let target = try gpu.frame(&loop, config) else { return .dropped }
      let value = try renderer.draw(painter, width: size.width, height: size.height, background: background, to: target)
      let before = gpu.presentCounts.presented
      try gpu.present(&loop, config, after: value)
      // A present Radharc has no credit for is dropped: the frame comes again.
      return gpu.presentCounts.presented > before ? .presented : .dropped
    } catch {
      return .failed
    }
  }
}

public enum KitGPU {
  /// The most quads a frame may have to be drawn on the GPU; a frame of more is drawn on the CPU.
  nonisolated(unsafe) public static var maxQuads = 1 << 18
}

extension Session {
  /// Draws the windows this session opens from now on on the GPU, those it can: each takes the first GPU in /dev (a
  /// program reaches it through `mount /dev devmgr/dev`) and draws on the CPU where there is none. `drawsOnGPU` says
  /// which.
  public func drawOnGPU() {
    gpu = { window, loop in
      guard let device = try? Loinnir.open(window: window, loop: &loop, format: .bgra8srgb),
        let renderer = try? UIGPURenderer(device, target: .bgra8srgb)
      else { return nil }
      return UIGPUWindow(gpu: device, renderer: renderer)
    }
  }
}
