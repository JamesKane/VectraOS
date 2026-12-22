// SPDX-License-Identifier: BSD-3-Clause

// How the launcher hands hardware out. It knows a device only as a manifest's
// words (`device`, `framebuffer`); who holds the root lease, walks the bus and
// mints windows, lines and streams is a DeviceBroker's: today the launcher
// program's own, over the bus manager (launcher/Bus.swift); devmgr's when it
// holds the root lease.

import Sys

/// What one instance was handed.
public struct DeviceGranted: Sendable {
  /// The broker's number for it.
  public var id: UInt64
  /// How many functions, and whether the framebuffer.
  public var functions: Int
  public var framebuffer: Bool

  public init(id: UInt64, functions: Int, framebuffer: Bool) {
    self.id = id
    self.functions = functions
    self.framebuffer = framebuffer
  }
}

/// A class to subclass, not a protocol: an existential's extension methods
/// trap in Embedded Swift 6.4. The launcher calls it from one thread at a time.
open class DeviceBroker: @unchecked Sendable {
  public init() {}

  /// Whether `word` is a match a manifest may write after `device`.
  open func understands(_ word: String) -> Bool { false }

  /// Hands the program in `domain`, not yet started, the functions any of
  /// `matches` names, and the boot framebuffer if asked, by handles and names
  /// added to its startup `block`. A match nothing meets is no failure: the
  /// program finds no such device.
  open func grant(_ matches: [String], framebuffer: Bool, to domain: borrowing Handle,
                  into block: inout StartupBuilder) throws(Status) -> DeviceGranted { throw .unsupported }

  /// The program has ended, or is ending: its functions are quiet and every
  /// window, line and stream of theirs is gone. Whether they all are.
  open func end(_ granted: DeviceGranted) -> Bool { true }

  /// Before another kernel takes the memory: no function writes to it from now on.
  open func quiesce() {}
}
