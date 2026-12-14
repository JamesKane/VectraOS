// SPDX-License-Identifier: BSD-3-Clause

// What a display's driver host keeps about who may change an output and
// what the engine may still read. An output (or a transmitter's link) has
// one owner: the first connection to change it, until it closes.

/// The owners of a driver's outputs, by output. Clients are numbered from 1.
public struct Holders: Sendable {
  private var holder: [UInt32]
  private var clients: UInt32 = 0

  public init(_ count: Int) { holder = [UInt32](repeating: 0, count: count) }

  /// How many outputs there can be.
  public var count: Int { holder.count }

  /// A number for a connection just made.
  public mutating func newClient() -> UInt32 {
    clients &+= 1
    return clients
  }

  /// Whether `client` holds output `i`, taking it if nobody does.
  public mutating func claim(_ i: Int, _ client: UInt32) -> Bool {
    guard i >= 0, i < holder.count, holder[i] == 0 || holder[i] == client else { return false }
    holder[i] = client
    return true
  }

  /// `client`'s connection closed: what it held is free.
  public mutating func release(_ client: UInt32) {
    for i in holder.indices where holder[i] == client { holder[i] = 0 }
  }

  public func held(_ i: Int) -> Bool { i >= 0 && i < holder.count && holder[i] != 0 }
}

/// The images an engine may be reading, 0 the buffer firmware left: the one
/// that last latched, and every one it was pointed at since by a commit
/// that didn't latch. None of them may be unpinned.
public struct Reading: Sendable {
  public private(set) var ids: [UInt32]

  public init(_ id: UInt32) { ids = [id] }

  /// The engine was pointed at `id` and the configuration latched, or not.
  public mutating func latched(_ id: UInt32, done: Bool) {
    if done {
      ids = [id]
    } else if !ids.contains(id) {
      ids.append(id)
    }
  }

  /// A latched configuration reads no image at all.
  public mutating func stopped() { ids = [] }

  public func mayRead(_ id: UInt32) -> Bool { ids.contains(id) }
}

/// The rows of a `width` × `height` image that `damage` touches (no
/// rectangles: all of them), `top` to `bottom`; nil if none.
public func damagedRows(_ damage: [DisplayDeviceIPC.Area], width: UInt32, height: UInt32)
  -> (top: UInt32, bottom: UInt32)?
{
  if damage.isEmpty { return height > 0 ? (0, height) : nil }
  var all = DisplayRect(x: 0, y: 0, width: 0, height: 0)
  for a in damage { all = all.union(DisplayRect(x: a.x, y: a.y, width: a.width, height: a.height).clipped(width, height)) }
  return all.isEmpty ? nil : (all.y, all.y + all.height)
}
