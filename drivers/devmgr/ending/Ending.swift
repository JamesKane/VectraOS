// SPDX-License-Identifier: BSD-3-Clause

import DevMgr
import Sys

/// The build of devmgr that a test can end, for the image of one QEMU test
/// (kernel-athanor/programs.cmake's scratch): `fault` and `exit`, written to its `ctl`.
enum Ending {
  static func take(_ line: String) -> Bool {
    if same(line, "fault") { fail("a test asked for a fault") }
    if same(line, "exit") { Process.exit(code: 9) }
    return false
  }
}
