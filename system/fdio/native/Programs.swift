// SPDX-License-Identifier: BSD-3-Clause

// The programs a program may start, found by their paths and loaded: what
// rc (shell/rc) and posix_spawn (Spawn.swift) start one with. A program is
// a file of the boot image, `bin/NAME`, at /bin/NAME; or an ELF file at its
// path in the namespace, read whole and loaded from there. Its shared
// libraries are the boot image's.

import Fs
import IPC
import Loader
import Node
import Sys

public final class Programs: @unchecked Sendable {
  /// The boot image, to give to a program that may start others.
  public let image: Handle
  let bootfs: Bootfs
  /// One copy of each program's code; used by one thread at a time.
  let code: SharedCode
  let loading = Lock()

  public init(image: consuming Handle) throws(Status) {
    bootfs = try Bootfs.map(image.raw, me: Process.own)
    code = try SharedCode(image: image.raw)
    self.image = image
  }

  /// Whether this program may make memory runnable, so start others: its
  /// manifest said `programs`, or a program that may started it so.
  public static var allowed: Bool {
    let r = sys(Call.memCreate, 1, 2)
    if r.status == 0 { _ = sys(Call.capClose, r.r1) }
    return r.status == 0
  }

  /// Where a program's file is: in the boot image, by its name there, or in
  /// the namespace, by its path.
  public enum Place {
    case image(String)
    case file(String)
    /// Its name, the last of its path.
    public var name: String {
      let path = switch self { case .image(let p), .file(let p): p }
      return path.split(separator: "/").last.map { String($0) } ?? path
    }
  }
  static let elf: [UInt8] = [0x7F, 0x45, 0x4C, 0x46]

  /// The program at `path`, absolute and cleaned, if there is one: an ELF
  /// file, the boot image's first.
  public func find(_ path: String, in ns: Namespace?) -> Place? {
    let names = path.split(separator: "/")
    if names.count == 2, names[0] == "bin" {
      let name = "bin/" + String(names[1])
      if let file = bootfs.find(name), file.length >= 4, bootfs.bytes(offset: file.offset, length: 4) == Self.elf {
        return .image(name)
      }
    }
    guard let ns, var file = try? ns.open(path), let head = try? file.read(offset: 0, max: 4), head == Self.elf else {
      return nil
    }
    return .file(path)
  }

  /// The program at `place` loaded into a new domain, not yet started. With
  /// `starts` it may start programs too, given the boot image.
  public func load(_ place: Place, in ns: Namespace?, starts: Bool = false) throws(LoadFailure) -> Spawned {
    let authority: UInt64 = starts ? 3 : 1  // LOG, and MINT_EXEC
    loading.lock()
    defer { loading.unlock() }
    switch place {
    case .image(let name):
      return try Program.load(bootfs, name, shared: code, me: Process.own, sched: Process.sched, authority: authority, stackPages: 4)
    case .file(let path):
      let whole: LoadedFile
      do throws(Status) { whole = try Self.contents(path, in: ns) } catch {
        throw LoadFailure(path + ": it can't be read whole", error)
      }
      return try Program.load(copy: whole.memory, length: whole.length, path, bootfs, shared: code, me: Process.own,
                              sched: Process.sched, authority: authority, stackPages: 4)
    }
  }

  /// The bytes of the file at `path`, in a Memory of this program's own,
  /// and how many they are.
  static func contents(_ path: String, in ns: Namespace?) throws(Status) -> LoadedFile {
    guard let ns, var c = try? ns.open(path), let size = try? c.stat(fields: NodeIPC.Fields.all).size, size > 0 else {
      throw .invalid
    }
    let memory = try Memory.create(pages: (size + 4095) / 4096)
    let to = try Mapping(memory, length: size)
    var file = NodeFile(c)
    var at: UInt64 = 0
    while at < size {
      guard let bytes = try? file.read(offset: at, max: NodeFile.preferredIO), !bytes.isEmpty, UInt64(bytes.count) <= size - at else {
        throw .invalid
      }
      bytes.withUnsafeBytes { from in
        (to.address + Int(at)).copyMemory(from: from.baseAddress!, byteCount: from.count)
      }
      at += UInt64(bytes.count)
    }
    return LoadedFile(memory: memory, length: size)
  }
}

/// The file of a program that isn't the boot image's.
struct LoadedFile: ~Copyable {
  let memory: Handle
  let length: UInt64
}
