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

  public init() {}

  /// The desk was composed into the shadow while `trusted` was (or was not) up.
  public mutating func composed(trusted: Bool) { held = trusted }

  /// Whether the shadow may be read now, with `trusted` the scene's state now.
  public func mayRead(trusted: Bool) -> Bool { !trusted && !held }
}
