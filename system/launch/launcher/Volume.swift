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
//
// An app that hot reloads (its manifest's `hot`, D195) is served its images,
// the files of its own directory marked the same way, each a sealed copy the
// launcher makes runnable: the app has no right to make code.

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

/// `file`'s contents, `size` bytes, as memory that runs and that nothing can write.
func runnable(_ file: consuming NodeIPC.NodeClient, size: UInt64) throws(Status) -> Handle {
  let copy = try whole(file, size: size)
  return try copy.runnable()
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
      hot: { [self] app, directory throws(LaunchError) in try hot(app, directory) },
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

  /// The trees of the apps that hot reload, by app: each is served by a
  /// dispatcher and thread of its own, as the launcher's control tree is (a
  /// /svc tree forwards walks to it from the launcher's dispatcher, which
  /// can't wait on itself).
  let hotTrees = Locked<[(app: String, tree: NodeTree, images: HotImages)]>([])

  /// A new channel to the tree of app `app`'s directory `directory` of
  /// images (D195): each file there marked `Program:Executable`, as memory
  /// the launcher made runnable, so the app maps and links it without a
  /// right of its own to make memory run. The directory is read again
  /// before each walk into the tree and each listing of it, so a build
  /// written there is the next one the app sees.
  func hot(_ app: String, _ directory: String) throws(LaunchError) -> Handle {
    let made = hotTrees.withLock { t in t.first { NodeIPC.same($0.app, app) }?.tree }
    let tree: NodeTree
    if let made {
      tree = made
    } else {
      do throws(Status) {
        let dispatcher = try IPCDispatcher()
        tree = NodeTree(dispatcher: dispatcher)
        let images = HotImages(volume: self, app: app, directory: directory, tree: tree)
        tree.refresh("") { images.sync() }
        _ = try Thread.spawn { dispatcher.run() }.release()
        hotTrees.withLock { $0.append((app, tree, images)) }
      } catch {
        throw LaunchError("hot: \(error.rawValue)")
      }
    }
    do throws(Status) {
      let ends = try Channel.create()
      try tree.serve(ends.b)
      return ends.a
    } catch {
      throw LaunchError("hot: \(error.rawValue)")
    }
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


/// One app's directory of images, kept as memory that runs (D195): for each
/// file of `apps/NAME/DIR` marked `Program:Executable`, a file of the tree
/// whose memory is a copy the launcher made runnable, made again when the
/// file changes (its qid, size or time). A name ending in `.new` is a build
/// still being written (vx reload writes `IMAGE.new`, marks it and renames
/// it) and isn't offered.
final class HotImages: @unchecked Sendable {
  let volume: Volume
  let app: String
  let directory: String
  let tree: NodeTree
  struct Image {
    var name: String
    var node: TreeNode
    var qid: NodeIPC.Qid
    var size: UInt64
    var modified: Int64
  }
  let images = Locked<[Image]>([])

  init(volume: Volume, app: String, directory: String, tree: NodeTree) {
    self.volume = volume
    self.app = app
    self.directory = directory
    self.tree = tree
  }

  static func isPartial(_ name: String) -> Bool { name.utf8.reversed().starts(with: ".new".utf8.reversed()) }

  /// Brings the tree up to date with the directory.
  func sync() {
    guard var dir = try? volume.file([app, directory]),
      let entries = try? dir.list("", fields: NodeIPC.Fields.all)
    else { return }
    var present: [String] = []
    for e in entries where e.qid.kind == .file && NodeIPC.isValidName(e.name) && !Self.isPartial(e.name) && marked(e.attributes) {
      present.append(e.name)
      let have = images.withLock { $0.first { NodeIPC.same($0.name, e.name) } }
      if let have, have.qid == e.qid, have.size == e.size, have.modified == e.modified { continue }
      guard let f = try? volume.file([app, directory, e.name]), let image = try? runnable(f, size: e.size) else { continue }
      let node: TreeNode
      if let have {
        tree.setMemory(have.node, image, size: e.size, executable: true)
        node = have.node
      } else {
        node = tree.memory(e.name, image, size: e.size, executable: true)
      }
      let now = Image(name: e.name, node: node, qid: e.qid, size: e.size, modified: e.modified)
      images.withLock { list in
        if let i = list.firstIndex(where: { NodeIPC.same($0.name, e.name) }) { list[i] = now } else { list.append(now) }
      }
    }
    let gone = images.withLock { list -> [TreeNode] in
      let g = list.filter { i in !present.contains { NodeIPC.same($0, i.name) } }
      list.removeAll { i in !present.contains { NodeIPC.same($0, i.name) } }
      return g.map { $0.node }
    }
    for n in gone { tree.remove(n) }
  }
}
