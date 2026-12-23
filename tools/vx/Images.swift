// SPDX-License-Identifier: BSD-3-Clause

// The images CMake builds (kernel-athanor/variant.cmake, run.cmake): each is
// an ESP, build/<arch>/esp-athanor-NAME, that the target athanor-NAME-esp
// makes, with the kernel and bootfs in its croi/.

import HostSystem

struct AthanorImage {
  let arch: String
  let name: String

  var target: String { "athanor-\(name)-esp" }
  var esp: String { "build/\(arch)/esp-athanor-\(name)" }
  var kernel: String { esp + "/croi/kernel.elf" }
  var bootfs: String { esp + "/croi/bootfs.img" }

  /// Makes it: the arch's tree configured if it isn't, then what this image needs alone.
  func build() -> Bool {
    if !FileManager.default.fileExists(atPath: "build/\(arch)/build.ninja") {
      guard step("\(arch)-configure", ["cmake", "--preset", arch]) else { return false }
    }
    return step("\(arch)-\(name)-image", ["cmake", "--build", "build/\(arch)", "--target", target])
  }
}
