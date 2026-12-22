// SPDX-License-Identifier: BSD-3-Clause

// Which NVMe disks may be written. A machine's disks hold other systems, so
// every one is read-only but QEMU's scratch disk, and that one only in the
// build of the driver one test's image has (../Scratch.swift).

import Node

public enum NvmeWritable {
  /// Whether the controller `id`, on the function of PCI vendor `vendor`, may
  /// be written by a build that writes the scratch disk (`scratch`): its
  /// vendor, on the function and in Identify, is QEMU's, and its serial
  /// number the scratch disk's.
  public static func allows(_ id: NvmeIdentity, function vendor: UInt16, scratch: Bool) -> Bool {
    scratch && vendor == 0x1B36 && id.vendor == 0x1B36 && NodeIPC.same(id.serial, "athanor-scratch")
  }
}
