// SPDX-License-Identifier: BSD-3-Clause

// What radharc bounds: a client's images, their size by the renderer that
// draws them, and the renderers it opens after one fails (radharc(4)).

/// The images one client may share, over all its windows: radharc's device imports each, and pays for it out of its own
/// budget, so one client must not spend what the others need. A VMO shared again under another id counts again.
public enum ImageBudget {
  public static let maxImages = 256
  public static let maxBytes = 512 << 20

  /// Whether a client holding `count` images of `bytes` in all may share one of `adding` bytes more.
  public static func admits(count: Int, bytes: Int, adding: Int) -> Bool {
    count < maxImages && adding >= 0 && adding <= maxBytes - bytes
  }
}

/// The widest and tallest image accepted: the renderer's, where the GPU draws; the CPU's renderer takes `cpu`.
public enum ImageExtent {
  public static let cpu = 8192

  public static func limit(renderer: Int?) -> Int { min(renderer ?? cpu, cpu) }
}

/// What radharc does when a frame of its GPU's fails (a fault or a reset ends the context for good): it opens a new
/// renderer, `limit` times at most, then draws on the CPU. A renderer that goes on to draw `steady` frames starts the
/// count over.
public struct GPUReopen: Sendable {
  public static let limit = 3
  public static let steady = 600
  public private(set) var attempts = 0
  public private(set) var gaveUp = false
  private var drawn = 0

  public init() {}

  /// A frame failed, or no renderer opened: whether to open one.
  public mutating func failed() -> Bool {
    drawn = 0
    if gaveUp { return false }
    if attempts == Self.limit {
      gaveUp = true
      return false
    }
    attempts += 1
    return true
  }

  /// The GPU drew a frame.
  public mutating func drew() {
    if attempts == 0 { return }
    drawn += 1
    if drawn == Self.steady {
      attempts = 0
      drawn = 0
    }
  }
}
