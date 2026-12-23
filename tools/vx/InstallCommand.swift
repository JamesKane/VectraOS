// SPDX-License-Identifier: BSD-3-Clause

// vx install: a program built here, onto a node's volume as an app, and
// started there (vx-install(1), launcher(8), D188), through cpu sessions
// (vx-cpu(1)): no protocol of its own. The files are copied from the
// session's /mnt/term/root to /data/apps/NAME/, the program marked
// Program:Executable, and the launcher asked to `install` it; with --run
// it is started with arguments and its log and status are shown. A copy
// running is replaced: the files first (the running one is the launcher's
// own copy of the program), then it is stopped, installed from them and
// started again.
//
//   vx install [-k NODEKEY] [--key FILE] [-n NAME] [-m MANIFEST] [-g SERVICE]... [--run] NODE PROGRAM [ARG...]

import CpuProtocol
import CpuTerminal
import HostSystem
import AppInstall
import ImageFormats
import Noise
import Synchronization

private let usage = "usage: vx install [-k NODEKEY] [--key FILE] [-n NAME] [-m MANIFEST] [-g SERVICE]... [--run] NODE PROGRAM [ARG...]"

/// True once, to the first who asks.
private final class Once: Sendable {
  let used = Mutex(false)
  func first() -> Bool { used.withLock { let was = $0; $0 = true; return !was } }
}

/// A node to call, and the files this machine serves it.
private struct Node {
  let host: String, port: Int
  let key: StaticKey, node: [UInt8]
  let root: String

  /// What `command` printed in a session, or nil if no session could be
  /// made. With `interruptAfter`, an `interrupt` note is sent that many
  /// seconds in, which ends a `cat` of a log that never ends.
  func session(_ command: String, interruptAfter: Double? = nil) -> String? {
    let captured = Captured()
    let notes = Once()
    let console = Console(read: { _ in [] },
                          write: { bytes in captured.bytes.withLock { $0 += bytes } },
                          note: {
                            if let interruptAfter, notes.first() {
                              usleep(UInt32(interruptAfter * 1_000_000))
                              return "interrupt"
                            }
                            while true { pause() }
                          })
    do throws(TerminalError) {
      let link = try Link.tcp(host, port: port)
      try CpuTerminal.run(link, key: key, node: node, command: command, tree: TerminalTree(root: root, console: console))
    } catch {
      complain("install: \(error)")
      return nil
    }
    return String(decoding: captured.bytes.withLock { $0 }, as: UTF8.self).filter { $0 != "\r" }
  }
}

/// Ends `vx COMMAND` if the ELF file at `path` lacks the stamp of the kernel's interface, or has another than this tree's (when run in one).
func checkInterface(_ path: String, as name: String, _ command: String) {
  guard let file = FileManager.default.contents(atPath: path).map({ Array($0) }), file.starts(with: [0x7F, 0x45, 0x4C, 0x46]) else { return }
  let expected = FileManager.default.contents(atPath: "kernel-athanor/tests/abi-golden.txt").map { interfaceStamp(golden: Array($0)) }
  guard let stamp = (try? interfaceStamp(file)) ?? nil, expected == nil || stamp == expected else {
    fail("\(command): \(name) was built for another system or an older one: build it again and install it again")
  }
}

func installCommand(_ args: [String]) -> Bool {
  var given: String?, keyPath = TerminalKey.defaultPath
  var name: String?, manifestPath: String?, start = false
  var granted: [String] = []
  var words: [String] = []
  var rest = args[...]
  while let a = rest.popFirst() {
    if words.count >= 2 {
      words.append(a)
      continue
    }
    switch a {
    case "-k":
      guard let k = rest.popFirst() else { fail(usage) }
      given = k
    case "--key":
      guard let p = rest.popFirst() else { fail(usage) }
      keyPath = p
    case "-n":
      guard let n = rest.popFirst() else { fail(usage) }
      name = n
    case "-m":
      guard let m = rest.popFirst() else { fail(usage) }
      manifestPath = m
    case "-g":
      guard let g = rest.popFirst(), Install.validName(g) else { fail(usage) }
      granted.append(g)
    case "--run":
      start = true
    default:
      guard !a.hasPrefix("-") else { fail(usage) }
      words.append(a)
    }
  }
  guard words.count >= 2, let (host, port) = cpuAddress(words[0]) else { fail(usage) }
  let programPath = words[1], startArgs = Array(words.dropFirst(2))
  guard start || startArgs.isEmpty else { fail("install: arguments are for --run") }
  guard startArgs.allSatisfy(Install.validArgument) else {
    fail("install: an argument is a word of letters, digits and punctuation: no spaces, quotes or newlines (launcher(8))")
  }
  let program = programPath.split(separator: "/").last.map(String.init) ?? programPath
  let app = name ?? program
  guard Install.validName(program) else { fail("install: \(program): the program's file name must be letters, digits, `.`, `_` and `-`") }
  guard Install.validName(app) else { fail("install: \(app): not a name for an app: letters, digits, `.`, `_` and `-`") }
  var st = stat()
  // stat(2): FoundationEssentials, vx's on Linux, has no fileExists(atPath:isDirectory:).
  guard stat(programPath, &st) == 0, UInt32(st.st_mode) & UInt32(S_IFMT) != UInt32(S_IFDIR) else {
    fail("install: \(programPath): not a file")
  }
  // Built for another kernel interface than this tree's, or for another system: the node would refuse to start it (linkmap(6)).
  checkInterface(programPath, as: program, "install")
  var manifest: String?, icon: (name: String, path: String)?
  if let manifestPath {
    guard let text = try? String(contentsOfFile: manifestPath, encoding: .utf8) else { fail("install: can't read \(manifestPath)") }
    if let problem = Install.manifestProblem(text, name: app, program: program) {
      fail("install: \(manifestPath): \(problem)")
    }
    manifest = text
    // An icon it names is a file beside it, which goes in the app's directory (manifest(6)).
    if let name = Install.iconFile(text) {
      let directory = manifestPath.split(separator: "/", omittingEmptySubsequences: false).dropLast().joined(separator: "/")
      let path = (directory.isEmpty ? "." : directory) + "/" + name
      guard stat(path, &st) == 0, UInt32(st.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else {
        fail("install: \(manifestPath) names the icon \(name), which isn't a file beside it (\(path))")
      }
      icon = (name, path)
    }
  }
  let key: StaticKey
  do throws(TerminalError) { key = try TerminalKey.load(keyPath) } catch { fail("install: \(error)") }

  // The files to serve, apart from the build tree: the program and the manifest.
  let stage = (ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp") + "/vx-install-\(getpid())"
  removeTree(stage)
  makeDirectory(stage)
  defer { removeTree(stage) }
  do {
    if let icon { try FileManager.default.copyItem(atPath: icon.path, toPath: stage + "/" + icon.name) }
    try FileManager.default.copyItem(atPath: programPath, toPath: stage + "/" + program)
  } catch {
    complain("install: can't copy \(programPath): \(error)")
    return false
  }
  let node = Node(host: host, port: port, key: key, node: nodeKey(given, host, "install"), root: stage)

  // What the node has: its launcher's apps and status, and this app's directory.
  let apps = "/svc/launcher/apps", status = "/svc/launcher/status"
  guard let seen = node.session("cat \(apps); echo ---; cat \(status); echo ---; ls /data/apps/\(app)") else { return false }
  let parts = seen.components(separatedBy: "---\n")
  guard parts.count == 3, parts[1].contains("restarts") else {
    complain("install: \(host) has no launcher with apps here: \(seen.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? "no answer")")
    return false
  }
  let known = Install.status(of: app, in: parts[1])
  if let known, !known.volume {
    complain("install: \(app) is a service of the node's bootfs, not an app of its volume: another name with -n")
    return false
  }
  let onVolume = parts[2].split(whereSeparator: { $0.isNewline }).contains { $0 == "manifest" || $0.hasSuffix("/manifest") }
  // The manifest: the one given, else the one the volume has, else a plain one.
  if manifest == nil && !onVolume { manifest = Install.defaultManifest(name: app, program: program) }
  if let manifest {
    do { try manifest.write(toFile: stage + "/manifest", atomically: false, encoding: .utf8) } catch {
      complain("install: \(error)")
      return false
    }
  }

  // The install record: the services it may use and mount (launcher(8)); none asked leaves the volume's as it is.
  if !granted.isEmpty {
    do { try (granted.joined(separator: "\n") + "\n").write(toFile: stage + "/grants", atomically: false, encoding: .utf8) } catch {
      complain("install: \(error)")
      return false
    }
  }

  // The files, then the stop of what runs, then the install.
  guard let put = node.session(Install.putCommand(name: app, program: program, manifest: manifest != nil, icon: icon?.name, grants: !granted.isEmpty)) else { return false }
  guard let check = node.session("ls /data/apps/\(app)/bin"), check.split(whereSeparator: { $0.isNewline }).contains(where: { $0 == program || $0.hasSuffix("/" + program) })
  else {
    complain("install: the files didn't reach the node's volume: \(put.split(whereSeparator: { $0.isNewline }).last.map(String.init) ?? "no reason")")
    return false
  }
  var replaced = false
  if known?.live == true {
    replaced = true
    _ = node.session(Install.ctl("kill \(app)"))
    guard waitFor(node, app, status, { !($0?.live ?? false) }) != nil else {
      complain("install: \(app) didn't stop, or its restart policy started it again (it runs the new files; its manifest isn't read again)")
      return false
    }
  }
  let asked = node.session(Install.ctl("install \(app)")) ?? ""
  guard let installed = node.session("cat \(status)"), let now = Install.status(of: app, in: installed), now.volume else {
    complain("install: the launcher refused \(app)\(asked.isEmpty ? "" : ": " + asked.split(whereSeparator: { $0.isNewline }).joined(separator: "; ")) (launcher(8) says what an app may ask)")
    return false
  }
  print("install: \(app): \(replaced ? "replaced" : "installed") at /data/apps/\(app) (\(now.line))")
  guard start else { return true }

  // Started with its arguments; its log since, and its status.
  let before = Install.lastTime(node.session("cat /dev/kprint", interruptAfter: 1.5) ?? "")
  _ = node.session(Install.ctl("start " + ([app] + startArgs).joined(separator: " ")))
  guard let after = waitFor(node, app, status, { ($0?.state ?? "stopped") != "stopped" && $0?.state != "starting" }) else {
    complain("install: \(app) didn't start (launcher(8): its log has the reason)")
    return false
  }
  sleep(1)  // its first lines
  let log = Install.lines(after: before, in: node.session("cat /dev/kprint", interruptAfter: 2) ?? "")
  for line in log { print("  \(line)") }
  let final = node.session("cat \(status)").flatMap { Install.status(of: app, in: $0) } ?? after
  print("install: \(app): \(final.line)")
  if Install.needsRebuild(final) {
    complain("install: \(app): rebuild needed: \(program) was built for another system than the node's or an older one; build it against this node's build and install it again (vx-install(1), launcher(8))")
    return false
  }
  return final.state == "running" || final.state.hasPrefix("exited 0")
}

/// The app's status once `done` holds of it, polled for 15 s; nil if not.
private func waitFor(_ node: Node, _ app: String, _ file: String, _ done: (Install.Status?) -> Bool) -> Install.Status? {
  for _ in 0..<50 {
    if let text = node.session("cat \(file)") {
      let s = Install.status(of: app, in: text)
      if done(s) { return s ?? Install.Status(state: "", restarts: 0, volume: false, line: "") }
    }
    usleep(300_000)
  }
  return nil
}
