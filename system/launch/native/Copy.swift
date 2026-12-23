// SPDX-License-Identifier: BSD-3-Clause

// A program that isn't in the boot image: its file, copied into memory of the
// launcher's own (an app on the volume, ../launcher/Volume.swift). The loader
// takes its libraries from the boot image and makes its code from the copy.

import Loader
import Node
import Sys

/// A program's file as memory this program made and filled, which nothing
/// writes from then on.
public final class ProgramMemory: @unchecked Sendable {
  let handle: Handle
  let length: UInt64
  public init(_ handle: consuming Handle, length: UInt64) {
    self.handle = handle
    self.length = length
  }

  /// A copy of it that runs, sealed, by this program's right to make code.
  public func runnable() throws(Status) -> Handle {
    let view = try Mapping(handle, length: length, writable: false)
    return unsafe try Memory.runnable(copying: UnsafeRawPointer(view.address), length: length)
  }
}

extension Launcher {
  /// The boot image's file `path`, if it has one.
  public func file(_ path: String) -> String? {
    guard let f = backing.bootfs.find(path) else { return nil }
    return String(decoding: backing.bootfs.bytes(offset: f.offset, length: f.length), as: UTF8.self)
  }

  /// The program `memory` holds, named `name`, in a new domain, not yet
  /// started. One linked against other builds of its libraries than the boot
  /// image's needs a rebuild (D202).
  func load(_ memory: ProgramMemory, _ name: String, _ m: Manifest, sched: UInt64, authority: UInt64) throws(LaunchError) -> Spawned {
    do throws(LoadFailure) {
      return try Program.load(copy: memory.handle, length: memory.length, name, backing.bootfs, shared: backing.code, me: Process.own,
                              sched: sched, authority: authority, stackPages: m.stackPages)
    } catch {
      throw LaunchError("can't load: \(error.message) (status \(error.status.rawValue))", kind: error.status == .stale ? .rebuild : .other)
    }
  }
}
