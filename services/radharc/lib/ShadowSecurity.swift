// SPDX-License-Identifier: BSD-3-Clause

// Whether the composed desk (the shadow) may be read out: by `capture` where the screen is the boot framebuffer, and by
// `pixel` (D111, D118, D210). A trusted surface (the prompt, the lock screen) is up from the moment it is asked until it
// is withdrawn, but its pixels stay in the shadow until the next latch composes the desk without it, so the shadow is
// held back until a compose that had no trusted surface.

extension Scene {
  /// Whether a trusted surface is up: the prompt, or the lock screen.
  public var trusted: Bool {
    if locked { return true }
    if case .some = promptLayout { return true }
    return false
  }
}

public struct ShadowSecurity: Sendable {
  /// The last compose into the shadow had a trusted surface in it.
  public private(set) var held = false
  /// What that compose had: the lock screen, and the prompt's panel (a pixel of either is read as black).
  public private(set) var heldLocked = false
  public private(set) var heldPanel: Rect?

  public init() {}

  /// The desk was composed into the shadow while `trusted` was (or was not) up.
  public mutating func composed(trusted: Bool, locked: Bool = false, panel: Rect? = nil) {
    held = trusted
    heldLocked = locked
    heldPanel = panel
  }

  /// Whether `pixel` reads (x, y) as black: the lock screen is up or was composed, or the point is in the panel of the
  /// prompt up now or composed last. The desk beneath a prompt, dimmed, is not hidden: only what the prompt drew is.
  /// `panel` is the prompt's now (nil if none).
  public func hidesPixel(_ x: Int, _ y: Int, locked: Bool, panel: Rect?) -> Bool {
    if locked || heldLocked { return true }
    if let p = panel, p.contains(x, y) { return true }
    if let p = heldPanel, p.contains(x, y) { return true }
    return false
  }

  /// Whether the shadow may be read now, with `trusted` the scene's state now.
  public func mayRead(trusted: Bool) -> Bool { !trusted && !held }
}
