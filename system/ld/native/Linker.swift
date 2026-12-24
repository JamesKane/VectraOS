// SPDX-License-Identifier: BSD-3-Clause

// dlopen: shared objects loaded into a running program. A library is a file
// of the program's namespace, `/lib/NAME`, given as memory that already
// runs (Node's `memory`): bootfs makes the boot image's so (bootfs(4)), and
// this process needs no right to make memory run. Its code and read-only
// data are mapped from that memory, one for every program that loads it, and
// its data is this process's own (user/lib/loader's MappedLibrary); it is
// relocated against the global scope (the program's exported symbols, then
// the libraries loaded before it, then its own), its RELRO made read-only,
// and its initializers run. Libraries are never unloaded: a Swift library
// mustn't be, and none of ours need it; dlclose only counts.
//
// Hot reload (D122, docs/plugins.md §2) loads a fresh copy of a file's
// image each time (`openRunnable`): at a new address, and never found by
// name, so a rename over the file leaves the running copy as it was.
//
// The program exports its symbols when linked with --export-dynamic
// (croi_user_program's EXPORT_DYNAMIC): a library takes libc and the floor
// from it, so that there is one heap and one of everything.
//
// A program linked with libraries when it started (D124) begins with them
// loaded: its record (td_runtime_link_map) gives the program's object and
// each library's, which dlopen then finds by name, and which a library
// loaded later binds against.

import CroiAbi
import CroiRuntime
import Loader
import Node
import Sys

/// A library loaded into this process.
public struct Library: Sendable {
  public let name: String
  public let object: DynamicObject
  /// Where it lies, and its size.
  public let base: UInt, size: Int
}

public enum DynamicLinker {
  static let lock = Lock()
  nonisolated(unsafe) static var loaded: [(library: Library, references: Int)] = []
  nonisolated(unsafe) static var program: DynamicObject?
  nonisolated(unsafe) static var programRead = false
  /// The last failure's message (dlerror's, cleared as it's read).
  nonisolated(unsafe) static var failure: String?

  /// The program's own dynamic section, if it was linked to export symbols:
  /// at its address plus the load bias (that of the segment mapping the
  /// header, file offset 0), as the floor finds its TLS. A linked program's
  /// comes from its record, with its libraries, which join `loaded`.
  static func programObject() -> DynamicObject? {
    if programRead { return program }
    programRead = true
    if let map = unsafe UnsafeRawPointer(bitPattern: UInt(td_runtime_link_map)) {
      let count = Int(unsafe map.load(as: croi_link_map_t.self).count)
      for i in 0..<count {
        let o = unsafe (map + MemoryLayout<croi_link_map_t>.size + i * MemoryLayout<croi_link_object_t>.size)
          .load(as: croi_link_object_t.self)
        guard let object = try? DynamicObject(bias: UInt(o.base), dynamic: UInt(o.dynamic), machine: ElfImage.machine)
        else { continue }
        if i == 0 {
          program = object
        } else {
          let name = unsafe String(cString: UnsafePointer<CChar>(bitPattern: UInt(o.name))!)
          loaded.append((Library(name: "lib/" + name, object: object, base: UInt(o.base), size: 0), 1))
        }
      }
      return program
    }
    guard let header = unsafe td_image_header() else { return nil }
    let phoff = unsafe Int(header.load(fromByteOffset: 32, as: UInt64.self))
    let entry = unsafe Int(header.load(fromByteOffset: 54, as: UInt16.self))
    let count = unsafe Int(header.load(fromByteOffset: 56, as: UInt16.self))
    var bias: UInt = 0
    var dynamic: UInt?
    for i in 0..<count {
      let ph = unsafe header + phoff + i * entry
      let type = unsafe ph.load(as: UInt32.self)
      if unsafe type == 1 && ph.load(fromByteOffset: 8, as: UInt64.self) == 0 {  // PT_LOAD at offset 0
        bias = unsafe UInt(bitPattern: header) &- UInt(ph.load(fromByteOffset: 16, as: UInt64.self))
      }
      if type == 2 { dynamic = unsafe UInt(ph.load(fromByteOffset: 16, as: UInt64.self)) }  // PT_DYNAMIC
    }
    if let dynamic { program = try? DynamicObject(bias: bias, dynamic: bias &+ dynamic, machine: ElfImage.machine) }
    return program
  }

  /// Loads `name` (`/lib/NAME`, or a path in the namespace) and what it
  /// needs, or finds it loaded; nil with `failure` set if it can't.
  public static func open(_ name: String) -> Int? {
    lock.withLock { () -> Int? in
      do throws(LinkFailure) {
        return try load(name)
      } catch {
        failure = error.message
        return nil
      }
    }
  }

  struct LinkFailure: Error { let message: String }

  /// Under the lock.
  static func load(_ name: String) throws(LinkFailure) -> Int {
    _ = programObject()  // a linked program's libraries first
    // Every library's name here is its path without the first `/`.
    var pathBytes = Array(name.utf8)
    if !pathBytes.contains(UInt8(ascii: "/")) { pathBytes = Array("lib/".utf8) + pathBytes }
    if pathBytes.first == UInt8(ascii: "/") { pathBytes.removeFirst() }
    let path = String(decoding: pathBytes, as: UTF8.self)
    // Names compared as bytes: String's == normalizes, which needs Unicode
    // tables only amd64's Embedded toolchain has.
    let nameBytes = Array(name.utf8)
    for i in loaded.indices {
      let known = Array(loaded[i].library.name.utf8)
      if known == pathBytes || loaded[i].library.object.sonameBytes == nameBytes {
        loaded[i].references += 1
        return i
      }
    }
    guard let namespace = Namespace.process else { throw LinkFailure(message: "\(name): no namespace to load from") }
    let given: NodeIPC.Memory
    do throws(NamespaceError) {
      given = try namespace.memory("/" + path, executable: true)
    } catch {
      throw LinkFailure(message: "\(path): \(why(error))")
    }
    let size = given.size
    return try link(path, given.vmo, size: size)
  }

  /// Why the namespace gave no memory that runs.
  static func why(_ error: NamespaceError) -> String {
    if case .node(let e) = error {
      if case .notFound = e { return "not found" }
      if case .denied = e { return "denied: its server doesn't give it to run" }
    }
    return error.text
  }

  /// Loads the image in `memory`, `size` bytes from its start, which
  /// already runs (another process made it so, and gave this one the handle:
  /// the launcher's for an app of the volume, D195), as `name`: a copy of its
  /// own, linked against what's loaded, never found by name and never
  /// unloaded. It is no file of the boot image's, so it must carry the stamp of
  /// this program's kernel interface (linkmap(6)). Nil with `failure` set if
  /// it can't.
  public static func openRunnable(_ memory: borrowing Handle, size: UInt64, name: String) -> Int? {
    lock.lock()
    defer { lock.unlock() }
    do throws(LinkFailure) {
      fresh += 1
      return try link("\(name)#\(fresh)", memory, size: size, stamped: name)
    } catch {
      failure = error.message
      return nil
    }
  }

  /// Fresh copies loaded so far.
  nonisolated(unsafe) static var fresh = 0

  /// Under the lock: the image in `memory`, `size` bytes from its start,
  /// mapped, linked and initialized as `path`; with `stamped`, a name to
  /// say, only if it carries this program's stamp.
  static func link(_ path: String, _ memory: borrowing Handle, size: UInt64, stamped: String? = nil) throws(LinkFailure) -> Int {
    let view: Mapping
    do throws(Status) { view = try mapped(memory, size) } catch {
      throw LinkFailure(message: "\(path): can't be read (status \(error.rawValue))")
    }
    if let stamped {
      let bytes = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(view.address), byteCount: Int(size))
      do throws(LoadFailure) { try Program.checkInterface(stamped, bytes) } catch { throw LinkFailure(message: error.message) }
    }
    return try link(path, memory, size: size, file: view)
  }

  /// Another program's memory mapped to read: it may not change under us,
  /// and must be as long as it says.
  static func mapped(_ memory: borrowing Handle, _ size: UInt64) throws(Status) -> Mapping {
    guard size > 0 else { throw .invalid }
    return try Mapping(shared: memory, length: size, writable: false)
  }

  /// The same, its file read through `file`.
  static func link(_ path: String, _ memory: borrowing Handle, size: UInt64, file: borrowing Mapping) throws(LinkFailure) -> Int {
    let fileBytes = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(file.address), byteCount: Int(size))
    // Its headers.
    let elf: ElfImage
    do throws(ElfImage.Error) {
      elf = try ElfImage(parsing: fileBytes)
    } catch {
      throw LinkFailure(message: "\(path): \(error.reason)")
    }
    guard elf.kind == .pie, let dynamic = elf.dynamic else { throw LinkFailure(message: "\(path): not a shared object") }
    guard !elf.tls else { throw LinkFailure(message: "\(path): has TLS, which loaded objects can't yet") }

    let mapped: MappedLibrary
    do throws(LoadFailure) {
      mapped = try MappedLibrary(path, elf, bytes: fileBytes, memory: memory)
    } catch {
      throw LinkFailure(message: "\(error.message) (status \(error.status.rawValue))")
    }
    do throws(LinkFailure) {
      return try bind(path, elf, dynamic: dynamic, mapped)
    } catch {
      mapped.unmap()
      throw error
    }
  }

  /// Under the lock: `mapped` linked, then initialized, which can't fail.
  static func bind(_ path: String, _ elf: borrowing ElfImage, dynamic: UInt64, _ mapped: MappedLibrary) throws(LinkFailure) -> Int {
    let delta = mapped.delta
    // Linked: what it needs first, then it against the global scope.
    let bias = UInt(delta)
    let object: DynamicObject
    do throws(LinkError) {
      object = try DynamicObject(bias: bias, dynamic: bias &+ UInt(dynamic), machine: ElfImage.machine)
    } catch {
      throw LinkFailure(message: "\(path): \(describe(error))")
    }
    for dependency in object.needed { _ = try load(dependency) }
    let scope = loaded.map { $0.library.object }
    let main = programObject()
    do throws(LinkError) {
      try object.relocate { name in
        if let found = main?.lookup(name) { return found.address }
        for o in scope { if let found = o.lookup(name) { return found.address } }
        return nil
      }
    } catch {
      let hint = main == nil ? " (the program exports no symbols: link it with EXPORT_DYNAMIC)" : ""
      throw LinkFailure(message: "\(path): \(describe(error))\(hint)")
    }
    if let relro = elf.relro {
      let status = sys(Call.vmProtect, Process.own, relro.start &+ delta, relro.end - relro.start, Prot.read).status
      guard status == 0 else { throw LinkFailure(message: "\(path): can't protect its RELRO (status \(status))") }
    }

    loaded.append((Library(name: path, object: object, base: UInt(mapped.base), size: Int(mapped.size)), 1))
    // Its initializers, last.
    typealias Initializer = @convention(c) () -> Void
    if let f = object.initFunction { unsafe unsafeBitCast(f, to: Initializer.self)() }
    for i in 0..<object.initArray.count {
      let f = unsafe UnsafeRawPointer(bitPattern: object.initArray.address + UInt(i * 8))!.load(as: UInt.self)
      if f != 0 && f != UInt.max { unsafe unsafeBitCast(f, to: Initializer.self)() }
    }
    return loaded.count - 1
  }

  static func describe(_ e: LinkError) -> String {
    switch e {
    case .badDynamic(let what): "can't link: \(what)"
    case .unsupportedRelocation(let type): "relocation type \(type) isn't supported"
    case .undefinedSymbol(let name): "undefined symbol \(name)"
    }
  }

  /// The address of `name` in library `index` (or, with nil, the global
  /// scope: the program, then every library).
  public static func symbol(_ name: String, in index: Int?) -> UInt? {
    let bytes = Array(name.utf8)
    let found = lock.withLock { () -> UInt? in
      _ = programObject()
      if let index {
        guard index < loaded.count else { return nil }
        return loaded[index].library.object.lookup(bytes)?.address
      }
      if let a = programObject()?.lookup(bytes)?.address { return a }
      for l in loaded { if let a = l.library.object.lookup(bytes)?.address { return a } }
      return nil
    }
    if found == nil { lock.withLock { failure = "\(name): undefined symbol" } }
    return found
  }

  /// Takes a reference from library `index`; false if there's none.
  public static func close(_ index: Int) -> Bool {
    lock.withLock {
      guard index < loaded.count, loaded[index].references > 0 else {
        failure = "dlclose: not an open library"
        return false
      }
      loaded[index].references -= 1
      return true
    }
  }

  /// The last failure, cleared.
  public static func takeFailure() -> String? {
    lock.withLock {
      let f = failure
      failure = nil
      return f
    }
  }

  /// The libraries loaded, for a debugger or a status leaf.
  public static var libraries: [Library] {
    lock.withLock {
      _ = programObject()
      return loaded.map { $0.library }
    }
  }
}
