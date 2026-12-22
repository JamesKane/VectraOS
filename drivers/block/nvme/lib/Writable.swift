// SPDX-License-Identifier: BSD-3-Clause

// Which NVMe disks may be written. A machine's disks hold other systems, so
// every one is read-only but QEMU's scratch disk, and that one only where the
// driver was started to write it (its argument `scratch`): an image for a
// board starts it without.

import Node

public enum NvmeWritable {
  /// The argument that lets the scratch disk be written.
  public static let argument = "scratch"

  /// Whether the controller `id`, on the function of PCI vendor `vendor`, may
  /// be written by a driver started with `arguments`: its vendor, on the
  /// function and in Identify, is QEMU's, and its serial number the scratch
  /// disk's.
  public static func allows(_ id: NvmeIdentity, function vendor: UInt16, arguments: [String]) -> Bool {
    var asked = false
    for a in arguments where NodeIPC.same(a, argument) { asked = true }
    return asked && vendor == 0x1B36 && id.vendor == 0x1B36 && NodeIPC.same(id.serial, "athanor-scratch")
  }
}
