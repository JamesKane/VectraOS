// SPDX-License-Identifier: BSD-3-Clause

// Apps on the volume (D188): the launcher starts a program whose binary and
// manifest are files of fs(4)'s volume, `apps/NAME/manifest` and
// `apps/NAME/bin/PROGRAM`, in an image whose bootfs has `etc/launcher/apps`
// (its first line, `SERVICE PATH`: `fs volume/apps`).
//
// The program's bytes are read from the file, copied into memory of the
// launcher's own, and made runnable here with the launcher's VMEX range
// (the right push and run uses): fs gives copies that can't run, so no
// other service holds the right, and what runs is a copy that a later write
// to the file doesn't change. A file runs only if it is marked `Program:Executable`
// (a boolean attribute, true): bytes that arrived by a copy, a send or an
// update are not a program until someone says so. A tier 1 program's shared
// libraries are bootfs's `lib/`, given to the loader by name as the bootfs
// service gives them to a program rc starts.

import Directives
import IPC
import Launch
import Node
import Sys

/// `file`'s contents as memory that runs, a copy made runnable with `vmex`
/// (borrowed): its VMO and size, named `label`, or nil.
func runnable(_ file: inout NodeIPC.NodeClient, vmex: UInt32, label: String) -> (image: UInt32, size: Int)? {
  do throws(IPCError<NodeIPC.NodeError>) {
    let memory = try file.memory(executable: false)
    let size = Int(memory.size)
    let key = Handle(raw: vmex)  // borrowed
    var made: UInt32?
    do throws(Status) { made = try VMO.executable(try memory.vmo.duplicate(), vmex: key).release() } catch {}
    _ = key.release()
    guard let image = made else { return nil }
    // Named, so its mappings say where the program came from (D102).
    let named = Handle(raw: image)
    try? named.setName(label)
    _ = named.release()
    return (image, size)
  } catch {
    return nil
  }
}

/// Whether `attributes` mark a file as allowed to run: `Program:Executable`, a
/// boolean (Taisce's kind 6), true.
func marked(_ attributes: [NodeIPC.Attribute]) -> Bool {
  attributes.contains { NodeIPC.same($0.name, "Program:Executable") && $0.kind == 6 && $0.value.count == 1 && $0.value[0] != 0 }
}

final class Volume: @unchecked Sendable {
  let service: String
  let path: String
  let vmex: UInt32
  let launcher: Launcher
  /// bootfs's `lib/` files, to give a linked program's loader by name.
  let libraries: [ProgramEntry]
  let bootfs: UInt32
  /// The memory of each app's latest start, kept while processes run from
  /// it.
  let held = Locked<[(name: String, vmo: UInt32)]>([])

  init(_ text: String, vmex: UInt32, launcher: Launcher, bootfs: UInt32, libraries: [ProgramEntry]) {
    let words = Directives.lines(Array(text.utf8)).map { Directives.words($0) }.first { !$0.isEmpty } ?? []
    service = words.first ?? "fs"
    path = words.count > 1 ? words[1] : "volume/apps"
    self.vmex = vmex
    self.launcher = launcher
    self.bootfs = bootfs
    self.libraries = libraries
    print("launcher: apps installed on \(service)/\(path) run from the volume")
  }

  /// What `Launcher.install` and a start read through.
  var source: AppSource {
    AppSource(
      manifest: { [self] app throws(LaunchError) in try manifest(app) },
      program: { [self] app, program throws(LaunchError) in try self.program(app, program) },
      allowed: { [self] app, program throws(LaunchError) in _ = try allowedFile(app, program) })
  }

  /// The tree of the service, or why not.
  func root() throws(LaunchError) -> NodeIPC.NodeClient {
    do throws(LaunchError) { return try launcher.open(service) } catch {
      throw LaunchError("\(service) isn't running", kind: .notFound)
    }
  }

  /// The file at `names` below the apps' directory, if there is one.
  func file(_ names: [String]) throws(LaunchError) -> NodeIPC.NodeClient {
    guard names.allSatisfy({ NodeIPC.isValidName($0) && !NodeIPC.same($0, "..") }) else {
      throw LaunchError("bad name", kind: .invalid)
    }
    var root = try root()
    do throws(NodeIPC.NodeClient.Failure) { return try root.open(path + "/" + names.joined(separator: "/")) } catch {
      throw LaunchError("\(names.joined(separator: "/")): \(NamespaceError(error).text)", kind: .notFound)
    }
  }

  func manifest(_ app: String) throws(LaunchError) -> String {
    var f = try file([app, "manifest"])
    let st: NodeIPC.Stat
    let bytes: [UInt8]
    do throws(NodeIPC.NodeClient.Failure) {
      st = try f.stat(fields: NodeIPC.Fields.size)
      bytes = st.qid.kind == .file && st.size <= 64 * 1024 ? try f.readAll() : []
    } catch {
      throw LaunchError("apps/\(app)/manifest: \(NamespaceError(error).text)", kind: .notFound)
    }
    guard !bytes.isEmpty else { throw LaunchError("apps/\(app)/manifest isn't a manifest", kind: .invalid) }
    return String(decoding: bytes, as: UTF8.self)
  }

  /// The program's file, if it is a file marked Executable.
  func allowedFile(_ app: String, _ program: String) throws(LaunchError) -> NodeIPC.NodeClient {
    var f = try file([app, "bin", program])
    let at = "apps/\(app)/bin/\(program)"
    let st: NodeIPC.Stat
    do throws(NodeIPC.NodeClient.Failure) { st = try f.stat(fields: NodeIPC.Fields.attributes) } catch {
      throw LaunchError("\(at): \(NamespaceError(error).text)", kind: .notFound)
    }
    guard st.qid.kind == .file else { throw LaunchError("\(at) isn't a file", kind: .invalid) }
    guard marked(st.attributes) else {
      throw LaunchError("\(at) isn't marked Executable", kind: .denied)
    }
    return f
  }

  func program(_ app: String, _ program: String) throws(LaunchError) -> ProgramEntry {
    var f = try allowedFile(app, program)
    let at = "apps/\(app)/bin/\(program)"
    guard let (image, size) = runnable(&f, vmex: vmex, label: "app:" + app) else {
      throw LaunchError("\(at) can't be made to run")
    }
    let old = held.withLock { h -> UInt32? in
      let i = h.firstIndex { NodeIPC.same($0.name, app) }
      let old = i.map { h[$0].vmo }
      if let i { h.remove(at: i) }
      h.append((app, image))
      return old
    }
    if let old { _ = Handle(raw: old) }  // closed: what started from it maps it still
    var entry = ProgramEntry(image: image, offset: 0, length: size, name: program)
    entry.libraries = { [self] name in library(name) }
    return entry
  }

  /// bootfs's `lib/NAME` as memory that may run: a read-only slice of the
  /// image, as the bootfs service makes them.
  func library(_ name: String) -> (vmo: UInt32, size: UInt64)? {
    guard let f = libraries.first(where: { NodeIPC.same($0.name, "lib/" + name) }), f.length > 0 else { return nil }
    let image = Handle(raw: bootfs)  // borrowed
    let made = try? VMO.child(image, options: VMO.ChildOptions.slice | VMO.ChildOptions.noWrite,
                              offset: UInt64(f.offset), size: (f.length + 4095) & ~4095)
    _ = image.release()
    guard let child = made else { return nil }
    try? child.setName(f.name)
    return (child.release(), UInt64(f.length))
  }

  /// Installs every app the volume holds, once it answers, on a thread of
  /// its own: the volume may be locked (fs(4)) or not there yet, and the
  /// launcher's start doesn't wait for it. Makes the directory if the
  /// volume has none.
  func scan() {
    _ = try? Thread.spawn { [self] in
      var tries = 0
      while true {
        guard var root = try? launcher.open(service) else { return }  // no such service here
        if (try? root.walk(path)) != nil {
          for entry in (try? root.list(path, fields: 0)) ?? [] where entry.qid.kind == .directory {
            do throws(LaunchError) {
              try launcher.install(entry.name)
              print("launcher: \(entry.name) installed from the volume")
            } catch {
              print("launcher: \(entry.name) not installed: \(error.description)")
            }
          }
          return
        }
        // Not there: made if the volume answers, else asked again.
        var names = NodeIPC.names(path)
        if let last = names.popLast(), (try? root.walk(names.joined(separator: "/"))) != nil || names.isEmpty {
          if (try? root.create(last, kind: .directory, in: names.joined(separator: "/"))) != nil { return }
        }
        tries += 1
        guard tries < 600 else { return }
        sleep(until: Clock.monotonic() + 1_000_000_000)
      }
    }.release()
  }
}
