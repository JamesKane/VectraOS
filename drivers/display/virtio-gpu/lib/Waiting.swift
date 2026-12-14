// SPDX-License-Identifier: BSD-3-Clause

// The bookkeeping bin/virtio-gpu waits by: the one request area, the fence
// slots and their contexts, and what a fence raises a counter by.

extension GPU {
  /// The request and response areas: the device's from a request's submit
  /// until it answers, however long that is, so none is written over.
  public struct RequestArea: Sendable {
    public private(set) var inFlight = false
    public init() {}
    /// Whether the area was free, and is now a request's.
    public mutating func begin() -> Bool {
      if inFlight { return false }
      inFlight = true
      return true
    }
    public mutating func answered() { inFlight = false }
  }

  /// `take`'s value, waiting for it at most `budget` from now: `wait` is
  /// given the one deadline and answers whether it is still ahead.
  public static func take<T>(within budget: Int64, now: () -> Int64, _ take: () -> T?, wait: (Int64) -> Bool) -> T? {
    let deadline = now() + budget
    while true {
      if let t = take() { return t }
      if !wait(deadline) { return take() }
    }
  }

  /// A free slot of `count` for `context`, which holds at most `share` of
  /// them; `holder` says which context holds a slot, nil for a free one.
  public static func freeSlot(_ count: Int, context: UInt32, share: Int, holder: (Int) -> UInt32?) -> Int? {
    var free: Int?, held = 0
    for i in 0..<count {
      switch holder(i) {
      case nil: if free == nil { free = i }
      case context?: held += 1
      default: break
      }
    }
    return held < share ? free : nil
  }

  /// What raises a counter at `now` to a sync's `value` (counters only add),
  /// nil if it is there already. A value past a counter's range is its most.
  public static func counterStep(to value: UInt64, from now: Int64) -> Int64? {
    let target = Int64(clamping: value)
    guard now >= 0, now < target else { return nil }
    return target - now
  }

  /// Whether an answer to RESOURCE_UNREF says the device no longer reaches
  /// the resource's backing: done, or it has no such resource.
  public static func released(_ response: [UInt8]) -> Bool {
    let type = responseType(response)
    return type == Response.okNoData || type == Response.invalidResource
  }
}
