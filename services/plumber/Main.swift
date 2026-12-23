// SPDX-License-Identifier: BSD-3-Clause

// bin/plumber (V2 item 8, D85): Plan 9's plumber(4). Its tree, which
// manifests mount at /mnt/plumb:
//   send     write a plumb(6) message: routed by the rules to its port
//   rules    the rules in force; a write appends more
//   PORT     one for each port the rules name (`plumb to`): a read waits
//            for the next message (D84), each channel open on it its own copy
// With no reader on a message's port, a ruleset's `plumb client` starts
// its program (the boot image's bin/NAME, as `programs` allows), the message
// held until the program opens the port, and `plumb start` starts it and
// drops the message; with neither, the write to send fails. A program it
// starts gets its tree at /mnt/plumb and its /bin. What it routes and
// refuses goes to its log.

import IPC
import Loader
import Node
import Plumber
import Sys

/// The boot image, whose programs the rules may start, and their code.
final class Programs {
  let bootfs: Bootfs
  let code: SharedCode
  /// The plumber's own tree, to give to what it starts.
  let tree: NodeTree

  init(image: consuming Handle, tree: NodeTree) throws(Status) {
    self.tree = tree
    bootfs = try Bootfs.map(image.raw, me: Process.own)
    code = try SharedCode(image: image.raw)
  }

  /// Starts bin/`argv[0]` in `wdir`, with the plumber's tree at
  /// /mnt/plumb and `namespace`'s /bin; nil, or why not.
  func start(_ argv: [String], _ wdir: String, _ namespace: Namespace) -> String? {
    let name = argv[0]
    guard bootfs.find("bin/" + name) != nil else { return "no /bin/" + name }
    let child: Spawned
    do throws(LoadFailure) {
      child = try Program.load(bootfs, "bin/" + name, shared: code, me: Process.own, sched: Process.sched, authority: 1, stackPages: 4)
    } catch { return error.message }
    var block = StartupBuilder()
    let said: ExitString
    do throws(Status) { said = try ExitString(for: child, in: &block) } catch {
      _ = sys(Call.domainKill, child.domain, 0)
      _ = sys(Call.capClose, child.domain)
      return "no page for its exit string"
    }
    let reaper = Reaped(child, said, name)
    do {
      block.args = argv
      block.directory = wdir
      let theirs = Namespace()
      let ends = try Channel.create()
      try tree.serve(ends.b)
      try theirs.mount(ends.a, at: "/mnt/plumb", create: true)
      if let bin = try? namespace.connect("/bin") { try theirs.mount(bin, at: "/bin") }
      try block.mount(theirs, in: child)
      // Waits for its end, to say how it went and let its domain go.
      _ = try Thread.spawn { reaper.wait() }
      try child.start(block)
      print("plumber: started \(argv.joined(separator: " ")) in \(wdir)")
      return nil
    } catch {
      // A domain with no thread ends only if it is ended (the
      // reaper lets it go).
      _ = sys(Call.domainKill, child.domain, 0)
      return "can't start " + name
    }
  }
}

/// A started program, until it ends.
final class Reaped: @unchecked Sendable {
  let child: Spawned
  let said: ExitString
  let name: String

  init(_ child: Spawned, _ said: consuming ExitString, _ name: String) {
    self.child = child
    self.said = said
    self.name = name
  }

  deinit { _ = sys(Call.capClose, child.domain) }

  func wait() {
    let code = child.exitCode()
    var why = said.read()
    if why.isEmpty, code != 0 { why = String(code) }
    print("plumber: \(name) ended" + (why.isEmpty ? "" : ": " + why))
  }
}

@main struct PlumberService {
  static func main() {
    let start = Startup.current
    let namespace: Namespace
    do throws(NamespaceError) { namespace = try Namespace(start) } catch { Process.fail("no namespace") }
    let dispatcher: IPCDispatcher
    do throws(Status) { dispatcher = try IPCDispatcher() } catch { Process.fail("can't make a dispatcher") }
    let tree = NodeTree(dispatcher: dispatcher)
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    var allowed: Programs? = nil
    if let image = start.take(HandleType.bootfs) { allowed = try? Programs(image: image, tree: tree) }
    let programs = allowed

    /// Starts `argv[0]` with the rest as its arguments.
    func run(_ argv: [String], _ wdir: String) -> String? {
      guard let programs else { return "no boot image to start programs from (its manifest's `programs`)" }
      return programs.start(argv, wdir, namespace)
    }
    /// What a path names in the plumber's namespace, for isfile and isdir:
    /// nil if nothing, or a service.
    func kind(_ path: String) -> Rules.FileKind? {
      guard var node = try? namespace.open(path), let s = try? node.stat(fields: 0) else { return nil }
      return switch s.qid.kind {
      case .file: .file
      case .directory: .directory
      case .service: nil
      }
    }

    let plumber: Plumber
    do throws(RuleError) {
      plumber = try Plumber(rules: Rules.defaults, host: PlumberHost(files: kind, start: run))
    } catch {
      Process.fail("its own rules: \(error.description)")
    }

    var ports: [(name: String, node: TreeNode)] = []
    /// A port file for each port the rules name that has none yet.
    func addPorts() {
      for name in plumber.portNames where !ports.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
        let node = tree.stream(name, NodeStream(perChannel: {
          guard let reader = plumber.open(port: name) else { return NodeStreamChannel(take: { _ in [] }) }
          return NodeStreamChannel(take: { reader.take($0) }, closed: { plumber.close(reader, port: name) })
        }))
        ports.append((name, node))
      }
    }
    addPorts()

    tree.stream("send", NodeStream(take: { _ in [] }, write: { (data: [UInt8]) throws(NodeError) -> UInt32 in
      do throws(PlumbError) {
        let port = try plumber.send(data)
        print("plumber: \(port): \(data.count) bytes")
        if let node = ports.first(where: { $0.name.utf8.elementsEqual(port.utf8) })?.node { tree.ready(node) }
        return UInt32(data.count)
      } catch {
        print("plumber: refused: \(error.text)")
        switch error {
        case .badMessage: throw .invalid
        case .noRule: throw .notFound
        case .noReader, .startFailed: throw .io
        }
      }
    }))
    tree.text("rules", read: { plumber.rulesText }, write: { (text: String) throws(NodeError) in
      do throws(RuleError) {
        try plumber.append(rules: text)
        addPorts()
      } catch {
        print("plumber: rules refused: \(error.description)")
        throw .invalid
      }
    })

    do throws(Status) {
      try tree.serve(export)
      dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
