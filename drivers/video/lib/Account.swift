// SPDX-License-Identifier: BSD-3-Clause

// A client's memory account (D207 point 5): what its sessions hold of the
// host's memory (a codec's state, a firmware's own pages and its decoded
// picture buffers) is charged to it, and `clone` fails when the budget is
// spent. Node names no peer, so the account is the device's, not each client's.

import Sys

public final class ClientAccount: @unchecked Sendable {
  public let limit: Int
  let lock = Lock()
  var used = 0
  /// Charges refused over the account's life.
  var refused = 0

  public init(limit: Int) { self.limit = limit }

  /// Charges `bytes`, or says the budget is spent (nothing charged).
  public func charge(_ bytes: Int) -> Bool {
    lock.withLock {
      guard bytes >= 0, used + bytes <= limit else {
        refused += 1
        return false
      }
      used += bytes
      return true
    }
  }

  public func release(_ bytes: Int) { lock.withLock { used = max(0, used - bytes) } }

  public var charged: Int { lock.withLock { used } }
  public var refusals: Int { lock.withLock { refused } }
}

/// The session numbers' LSIDs (the engine's four hardware session slots, D207):
/// the lowest free one each, and none for a session that waits its turn
/// while there are more sessions than slots.
public struct LSIDMap: Sendable {
  public let count: Int
  var owner: [Int?]

  public init(count: Int) {
    self.count = count
    owner = [Int?](repeating: nil, count: count)
  }

  /// The slot given to `session`, if one is free.
  public mutating func assign(_ session: Int) -> Int? {
    for i in 0..<count where owner[i] == nil {
      owner[i] = session
      return i
    }
    return nil
  }

  public mutating func release(_ session: Int) {
    for i in 0..<count where owner[i] == session { owner[i] = nil }
  }

  public func slot(of session: Int) -> Int? {
    for i in 0..<count where owner[i] == session { return i }
    return nil
  }
}
