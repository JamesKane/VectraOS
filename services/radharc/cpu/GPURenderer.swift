// SPDX-License-Identifier: BSD-3-Clause

// The GPU renderer's empty form, in a build without the GPU stack: it has no value, so `open` finds none and the CPU composes every
// frame. The names are those of services/radharc/gpu's that the compositor uses.

import Node
import Radharc
import Sys

enum GPURenderer {
  static func open(_ ns: Namespace, width: Int, height: Int, direct: Bool = false) -> GPURenderer? { nil }

  var backend: String { switch self {} }
  var direct: Bool { switch self {} }
  var width: Int { switch self {} }
  var height: Int { switch self {} }
  var maxImageDimension: Int { switch self {} }
  var frames: Int { switch self {} }
  var lastFrame: Int64 { switch self {} }
  var failure: String? { switch self {} }
  var priorityName: String { switch self {} }
  var priorityRefusal: String? { switch self {} }
  var composeTimes: (median: Int64, most: Int64, count: Int) { switch self {} }
  func render(_ scene: Scene, damage: Rect, into shadow: UnsafeMutablePointer<UInt32>) -> Bool { switch self {} }
  func renderDirect(_ scene: Scene) -> Int? { switch self {} }
  func readFront(_ damage: Rect, into shadow: UnsafeMutablePointer<UInt32>) throws(Status) { switch self {} }
  func exportTarget(_ i: Int) -> Handle? { switch self {} }
  func replaceTarget(_ i: Int, attach: (consuming Handle) -> Bool) -> Handle? { switch self {} }
  func exportHeld() -> Handle? { switch self {} }
}
