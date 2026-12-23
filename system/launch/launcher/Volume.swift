// SPDX-License-Identifier: BSD-3-Clause

// Apps on the volume (D188): the launcher starts a program whose binary and
// manifest are files of fs(4)'s volume, `apps/NAME/manifest` and
// `apps/NAME/bin/PROGRAM`, in an image whose bootfs has `etc/launcher/apps`
// (its first line, `SERVICE PATH`: `fs volume/apps`).
//
// The program's bytes are read from the file into memory of the launcher's
// own, and the loader makes its code from that (user/lib/loader): only the
// launcher, not fs, holds the right to make code, and what runs is a copy
// that a later write to the file doesn't change. A file runs only if it is
// marked `Program:Executable` (a boolean attribute, true): bytes that
// arrived by a copy, a send or an update are not a program until someone
// says so. Its shared libraries are bootfs's `lib/`.

import Directives
import IPC
import Launch
import Node
import Sys

/// `file`'s contents, `size` bytes, as memory of this program's own, which nothing writes from now on.
func whole(_ file: consuming NodeIPC.NodeClient, size: UInt64) throws(Status) -> ProgramMemory {
  guard size > 0 else { throw .invalid }
  let memory = try Memory.create(pages: (size + 4095) / 4096)
  let to = try Mapping(memory, length: size)
  var from = NodeFile(file)
  var at: UInt64 = 0
  while at < size {
    guard let bytes = try? from.read(offset: at, max: NodeFile.preferredIO), !bytes.isEmpty, UInt64(bytes.count) <= size - at else {
      throw .invalid
    }
    unsafe bytes.withUnsafeBytes { b in unsafe (to.address + Int(at)).copyMemory(from: b.baseAddress!, byteCount: b.count) }
    at += UInt64(bytes.count)
  }
  _ = consume to
  return ProgramMemory(memory, length: size)
}

/// Whether `attributes` mark a file as allowed to run: `Program:Executable`, a
/// boolean (Taisce's kind 6), true.
func marked(_ attributes: [NodeIPC.Attribute]) -> Bool {
  attributes.contains { NodeIPC.same($0.name, "Program:Executable") && $0.kind == 6 && $0.value.count == 1 && $0.value[0] != 0 }
}

final class Volume: @unchecked Sendable {
  let service: String
  let path: String
  let launcher: Launcher

  init(_ text: String, launcher: Launcher) {
    let words = Directives.lines(Array(text.utf8)).map { Directives.words($0) }.first { !$0.isEmpty } ?? []
    service = words.first ?? "fs"
    path = words.count > 1 ? words[1] : "volume/apps"
    self.launcher = launcher
    say("apps installed on \(service)/\(path) run from the volume")
  }

  /// What `Launcher.install` and a start read through.
  var source: AppSource {
    AppSource(
      manifest: { [self] app throws(LaunchError) in try manifest(app) },
      program: { [self] app, program throws(LaunchError) in try self.program(app, program) },
      allowed: { [self] app, program throws(LaunchError) in _ = try allowedFile(app, program) },
      grants: { [self] app throws(LaunchError) in try grants(app) })
  }

  /// The services app `app`'s install record grants it: the words of
  /// `apps/NAME/grants` (vx install's `-g`), `#` to the end of a line a
  /// comment. None if there is no such file.
  func grants(_ app: String) throws(LaunchError) -> [String] {
    var f: NodeIPC.NodeClient
    do throws(LaunchError) { f = try file([app, "grants"]) } catch {
      if error.kind == .notFound { return [] }
      throw error
    }
    let st: NodeIPC.Stat
    let bytes: [UInt8]
    do throws(NodeIPC.NodeClient.Failure) {
      st = try f.stat(fields: NodeIPC.Fields.size)
      bytes = st.qid.kind == .file && st.size <= 4096 ? try f.readAll() : []
    } catch {
      throw LaunchError("apps/\(app)/grants: \(NamespaceError(error).text)", kind: .notFound)
    }
    var names: [String] = []
    for line in Directives.lines(bytes) { names += Directives.words(line) }
    return names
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
    let size: UInt64
    do throws(NodeIPC.NodeClient.Failure) { size = try f.stat(fields: NodeIPC.Fields.size).size } catch {
      throw LaunchError("\(at): \(NamespaceError(error).text)", kind: .notFound)
    }
    do throws(Status) { return ProgramEntry(path: "/data/" + at, memory: try whole(f, size: size)) } catch {
      throw LaunchError("\(at) can't be read whole (status \(error.rawValue))")
    }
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
              say("\(entry.name) installed from the volume")
            } catch {
              say("\(entry.name) not installed: \(error.description)")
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
    }
  }
}

