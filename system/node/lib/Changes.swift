// SPDX-License-Identifier: BSD-3-Clause

// A watcher's changes on their way to its channel (node(2)). The kernel
// ends a process that writes past its channel's limit of unread messages,
// so a server never lets a reader that stops reading fill its channel (on Athanor, its event ring):
// at most `cap` changes wait there unread, then one `overflow`, and the
// rest are dropped until the reader has read some. Node's tree and fs
// share it.

/// The changes not yet written, and whether an `overflow` written may still
/// be unread.
public struct ChangeQueue: Sendable {
  /// The most changes left unread on a channel, and held here unwritten.
#if hasFeature(Embedded) || VECTRAOS
  /// As many as an event ring holds whatever their names, with an `overflow`.
  public static var cap: Int { 48 }
#else
  public static var cap: Int { 1024 }
#endif

  var queued: [NodeIPC.Change] = []
  var marked = false

  public init() {}

  public var isEmpty: Bool { queued.isEmpty }

  /// Adds a change: past `cap` of them, one `overflow` stands for the rest.
  public mutating func append(_ c: NodeIPC.Change) {
    if queued.count < Self.cap {
      queued.append(c)
    } else if queued.count == Self.cap {
      queued.append(Self.overflow(c))
    } else {
      queued[queued.count - 1] = Self.overflow(c)
    }
  }

  /// What to write now, given how many messages the reader has yet to
  /// read: up to `cap` in all, then an `overflow` for what had no room.
  public mutating func take(unread: Int) -> [NodeIPC.Change] {
    guard let last = queued.last else { return [] }
    let room = Self.cap - unread
    if room <= 0 {
      queued = []
      // One already on its way says it all until the reader has read.
      guard !marked else { return [] }
      marked = true
      return [Self.overflow(last)]
    }
    marked = false
    if queued.count <= room {
      defer { queued = [] }
      return queued
    }
    var out = Array(queued.prefix(room))
    out.append(Self.overflow(last))
    queued = []
    marked = true
    return out
  }

  static func overflow(_ c: NodeIPC.Change) -> NodeIPC.Change {
    NodeIPC.Change(seq: c.seq, node: c.node, kind: .overflow, name: "")
  }
}
