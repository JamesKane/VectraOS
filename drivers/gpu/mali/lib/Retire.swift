// SPDX-License-Identifier: BSD-3-Clause

// Memory the GPU may still hold a translation for. A command that should
// have taken one away (LOCK, the cache flush, UNLOCK, a slot's disable)
// timed out: from then on nothing is given back until a full reset has
// succeeded, which leaves no translation anywhere. A reset that fails
// never drains the list.

public struct RetireList<Item> {
  public private(set) var held: [Item] = []
  /// An invalidate was not confirmed since the last successful reset.
  public private(set) var doubted = false

  public init() {}

  public mutating func doubt() { doubted = true }

  /// Whether `item` may be freed now; if not, it is held here.
  public mutating func mayFree(_ item: Item) -> Bool {
    if !doubted { return true }
    held.append(item)
    return false
  }

  /// A full reset succeeded: what was held, to be freed now.
  public mutating func drain() -> [Item] {
    let out = held
    held = []
    doubted = false
    return out
  }
}
