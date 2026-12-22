// SPDX-License-Identifier: BSD-3-Clause

// The BTIs no IOMMU translates (the stub's: a device no unit covers, one
// with its own MMU), of which devmgr keeps a copy for each host. A host
// that ends with memory pinned leaves it in its BTI's quarantine, since
// its device may still write it (bti(2)); devmgr gives it back once the
// device is stopped. A translated BTI isn't kept: its last handle's closing
// blocks the device and gives the pins back, and a copy would hold the
// device against the next host.

import Sys

public struct KeptBTIs: Sendable {
  /// Each host's current instance's, and those of instances gone.
  private var current: [(host: String, raw: UInt32)] = []
  private var old: [(host: String, raw: UInt32)] = []
  private var started: [String] = []

  public init() {}

  /// A new instance of `host` is about to be granted: whether there was one
  /// before it, whose BTI now counts as gone.
  public mutating func begin(_ host: String) -> Bool {
    var i = 0
    while i < current.count {
      if same(current[i].host, host) {
        old.append(current[i])
        current.remove(at: i)
      } else {
        i += 1
      }
    }
    let again = started.contains { same($0, host) }
    if !again { started.append(host) }
    return again
  }

  /// devmgr's copy `raw` of the BTI granted to `host`'s instance.
  public mutating func keep(_ host: String, _ raw: UInt32) { current.append((host, raw)) }

  /// The copies of `host`'s gone instances, the caller's to release now that
  /// the device is stopped.
  public mutating func drain(_ host: String) -> [UInt32] {
    let out = old.filter { same($0.host, host) }.map { $0.raw }
    old.removeAll { same($0.host, host) }
    return out
  }

  /// Gives back what each of `raws` holds in quarantine, and closes it.
  public static func release(_ raws: [UInt32]) {
    for raw in raws {
      let bti = Handle(raw: raw)
      _ = try? DMA.releaseQuarantine(bti)
    }
  }
}
