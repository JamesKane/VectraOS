// SPDX-License-Identifier: BSD-3-Clause

// DMA memory as a driver's library takes it: the driver host's
// (`PinnedMemory`), or a test's.

import Sys

/// Memory a device reaches: zeroed bytes in this process and the address
/// the device uses for them, kept for the provider's life.
public protocol DMAMemory: AnyObject {
  func allocate(bytes: Int) throws(Status) -> (pointer: UnsafeMutableRawPointer, bus: UInt64)
  /// The memory object under the allocation at `bus`, to lend: nil if there
  /// is none to lend.
  func vmo(bus: UInt64) -> Handle?
}

extension DMAMemory {
  public func vmo(bus: UInt64) -> Handle? { nil }
}
