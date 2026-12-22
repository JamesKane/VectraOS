// SPDX-License-Identifier: BSD-3-Clause

// Where the doorbell word sits after the input ring in a window's Memory.

extension WindowInput {
  /// The doorbell's word in the input ring's Memory: Radharc adds to it and raises the doorbell Signal when the client sleeps on the ring.
  public static var doorbellOffset: Int { (size + 7) & ~7 }
  /// The Memory's size: the ring and the word, rounded up to a page.
  public static var memoryBytes: Int { (doorbellOffset + 8 + 4095) & ~4095 }
}
