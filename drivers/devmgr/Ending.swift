// SPDX-License-Identifier: BSD-3-Clause

/// What a test has devmgr do to itself (ending/Ending.swift, for the
/// image of one test): in every other build, nothing.
enum Ending {
  static func take(_ line: String) -> Bool { false }
}
