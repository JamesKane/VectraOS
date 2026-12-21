// SPDX-License-Identifier: BSD-3-Clause

// Where the doorbell and marker words sit after the input ring in a window's Memory.

extension WindowInput {
  /// The doorbell's word in the input ring's Memory: Radharc adds to it and raises the doorbell Signal when the client sleeps on the ring.
  public static var doorbellOffset: Int { (size + 7) & ~7 }
  /// A word Radharc writes a fresh value to and reads back through a token (a read-only copy of the Memory) to know it is this Memory.
  public static var markerOffset: Int { doorbellOffset + 8 }
  /// The Memory's size: the ring, the two words, rounded up to a page.
  public static var memoryBytes: Int { (markerOffset + 8 + 4095) & ~4095 }
}
