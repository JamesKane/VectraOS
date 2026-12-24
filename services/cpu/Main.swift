// SPDX-License-Identifier: BSD-3-Clause

// bin/cpu (D75, D77): Plan 9's cpu, both ends. `cpu -h NODE -k KEY [-c
// CMD]` is the terminal (cpu(1)): rc on that node, with this namespace at
// its /mnt/term (CpuClient). `cpu -R` is the node's server (cpu(8)), run
// by its manifest in an image built with vx boot --cpu KEY, which puts
// the keys it answers at lib/cpu/terminal, one a line: the dev
// machine's, and other nodes'.
// The server listens on tcp!*!17019 through factotum's noise-ik key, and
// runs each session's rc in a domain of its own with the session's
// namespace: its own, the terminal's tree at /mnt/term and its dev/cons
// over /dev/cons. `cpu -L DEVICE` serves the sessions of a serial link in
// the clear instead (Link.swift). rc reads the terminal's notes itself;
// when it ends, the session does.

import CpuServer
import Gate
import IPC
import Loader
import Node
import Sys

/// Starts rc in `ns`, with `command` for -c, from the boot image: a domain
/// that holds LOG and MINT_EXEC, since it starts programs.
func startRc(_ ns: Namespace, _ command: String, image: Image) -> CpuProgram? {
  do throws(Status) {
    let child = try image.load("bin/rc", authority: 3)
    let ended: Ended
    do throws(Status) {
      var block = StartupBuilder()
      block.args = command.isEmpty ? ["rc"] : ["rc", "-c", command]
      block.add(HandleType.bootfs, raw: try child.give(image.memory.raw, rights: (Rights.mapRead | Rights.grant).bits))
      do throws(NamespaceError) { try block.mount(ns, in: child) } catch {
        print("cpu: a mount can't be passed on: \(error.text)")
        throw .invalid
      }
      ended = Ended(try ExitString(for: child, in: &block))
      try child.start(block)
    } catch {
      // A domain with no thread ends only if it is ended.
      kill(child)
      throw error
    }
    let raw = child.domain
    return CpuProgram(wait: {
      let code = child.exitCode()
      close(raw: raw)
      let said = ended.said.read()
      return said.isEmpty && code != 0 ? "rc exit \(code)" : said
    })
  } catch {
    print("cpu: can't start rc: status \(error.rawValue)")
    return nil
  }
}

/// What a program says as it ends, for the closure that waits for it.
final class Ended: @unchecked Sendable {
  let said: ExitString
  init(_ said: consuming ExitString) { self.said = said }
}

func kill(_ program: Spawned) {
  let domain = Handle(raw: program.domain)
  try? Domain.kill(domain, code: 0)
}

/// The boot image, mapped, and its Memory to pass on; and the code the
/// programs loaded from it share, a load at a time.
final class Image: @unchecked Sendable {
  let memory: Handle
  let bootfs: Bootfs
  let code: SharedCode
  let loading = Lock()

  init(_ memory: consuming Handle) throws(Status) {
    bootfs = try Bootfs.map(memory.raw, me: Process.own)
    code = try SharedCode(image: memory.raw)
    self.memory = memory
  }

  /// The program `name`, in a domain of its own, not yet started.
  func load(_ name: String, authority: UInt64) throws(Status) -> Spawned {
    loading.lock()
    defer { loading.unlock() }
    do throws(LoadFailure) {
      return try Program.load(bootfs, name, shared: code, me: Process.own, sched: Process.sched, authority: authority, stackPages: 4)
    } catch {
      print("cpu: \(name): \(error.message)")
      throw .invalid
    }
  }
}

@main struct CpuMain {
  static let usage = "usage: cpu -h node [-k key] [-c command ...] | cpu -R | cpu -L device [sessions]"

  static func main() {
    let start = Startup.current
    let args = Array(start.args.dropFirst())
    if args.count == 1, NodeIPC.same(args[0], "-R") { serve(start) }
    if args.count == 2 || args.count == 3, NodeIPC.same(args[0], "-L") {
      let sessions = args.count == 3 ? Int(args[2]) : nil
      guard args.count == 2 || sessions != nil else { Process.fail(usage) }
      return serveLink(start, args[1], sessions)
    }
    terminal(start, args)
  }

  /// The terminal: rc on the node `-h` names, whose key `-k` gives, or
  /// the swarm file's entry for it (D152), its text this namespace's
  /// /dev/cons; `-c` runs the rest of the line.
  static func terminal(_ start: Startup, _ args: [String]) {
    var host: String?, key: [UInt8]?, command = ""
    var i = 0
    while i < args.count {
      if NodeIPC.same(args[i], "-c") {
        command = args[(i + 1)...].joined(separator: " ")
        break
      }
      guard i + 1 < args.count else { Process.fail(usage) }
      if NodeIPC.same(args[i], "-h") {
        host = args[i + 1]
      } else if NodeIPC.same(args[i], "-k") {
        guard let k = unhex(args[i + 1]), k.count == 32 else { Process.fail("-k: not a key") }
        key = k
      } else {
        Process.fail(usage)
      }
      i += 2
    }
    guard let host else { Process.fail(usage) }
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    // A member's key from the swarm file, by its name (a dial string's host).
    let parts = host.utf8.split(separator: 0x21).map { String(decoding: $0, as: UTF8.self) }
    let name = parts.count >= 2 ? parts[1] : host
    guard let key = key ?? ns.ndbValue(sys: name, attr: "key").flatMap({ unhex($0) }), key.count == 32 else {
      Process.fail("\(host): no key: give -k, or name a member of the swarm file")
    }
    let identity: Identity
    do throws(GateError) { identity = try Identity.factotum(ns, at: "/svc/factotum/auth") } catch {
      Process.fail("no key from factotum")
    }
    let dispatcher: IPCDispatcher
    do throws(Status) {
      dispatcher = try IPCDispatcher()
      _ = try Thread.spawn { try? dispatcher.run() }.release()
    } catch { Process.fail("can't start the notes' dispatcher") }
    let notes = CpuNotes(dispatcher: dispatcher)
    // The window's interrupt goes to the other node's rc; any other note
    // ends the session here.
    do throws(Status) {
      try Note.notify { note in
        guard NodeIPC.same(note, "interrupt") else { return false }
        notes.post(note)
        return true
      }
    } catch { Process.fail("can't take notes") }
    if let why = CpuClient.run(ns, identity: identity, host: host, key: key, command: command, notes: notes) {
      Process.fail("\(host): \(why)")
    }
  }

  /// The boot image, to start rc from.
  static func bootImage(_ start: Startup) -> Image {
    guard let memory = start.take(HandleType.bootfs) else {
      Process.fail("no boot image to start sessions from (its manifest's `programs`)")
    }
    do throws(Status) { return try Image(memory) } catch { Process.fail("can't map the boot image") }
  }

  /// The server of the serial link at `path`: `sessions` sessions, or
  /// without end. A machine without the device has no link.
  static func serveLink(_ start: Startup, _ path: String, _ sessions: Int?) {
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    let image = bootImage(start)
    guard let link = CpuLink.device(ns, path) else {
      print("cpu: no \(path), no link")
      return
    }
    let imports: IPCDispatcher
    do throws(Status) {
      imports = try IPCDispatcher()
      _ = try Thread.spawn { imports.run() }.release()
    } catch { Process.fail("can't start the imports' dispatcher") }
    let server = CpuLink(namespace: ns, link: link, imports: imports) { session, command in
      startRc(session, command, image: image)
    }
    print("cpu: ready on \(path)")
    server.serve(sessions)
  }

  /// The server: the sessions of the terminals /lib/cpu/terminal lists,
  /// and the swarm's members with `terminal`.
  static func serve(_ start: Startup) -> Never {
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    let image = bootImage(start)
    // Without pinned keys it serves the swarm's terminals alone (D152).
    let text = ns.readText("/lib/cpu/terminal") ?? ""
    var terminals: [[UInt8]] = []
    for line in text.utf8.split(separator: 0x0A) {
      let word = line.prefix { $0 != 0x20 && $0 != 0x09 }
      guard !word.isEmpty else { continue }
      guard let k = unhex(String(decoding: word, as: UTF8.self)), k.count == 32 else {
        Process.fail("/lib/cpu/terminal: not a key")
      }
      terminals.append(k)
    }
    if terminals.isEmpty { print("cpu: no pinned terminal: serving the swarm's") }
    let imports: IPCDispatcher
    do throws(Status) {
      imports = try IPCDispatcher()
      _ = try Thread.spawn { try? imports.run() }.release()
    } catch { Process.fail("can't start the imports' dispatcher") }
    let identity: Identity
    do throws(GateError) { identity = try Identity.factotum(ns, at: "/svc/factotum/auth") } catch {
      Process.fail("no key from factotum")
    }
    let server = CpuServer(namespace: ns, identity: identity, terminals: terminals, imports: imports) { session, command in
      startRc(session, command, image: image)
    }
    listenForGood(log: { print("cpu: \($0)") }) { server.listen() }
  }
}
