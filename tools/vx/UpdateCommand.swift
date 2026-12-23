// SPDX-License-Identifier: BSD-3-Clause

// vx update: the installed system on a node, replaced by a build made here
// (vx-update(1), update(8), D202), through a cpu session (vx-cpu(1)): the
// loader, kernel, bootfs and command line are served from this machine
// (a directory of links to the files, so none is copied) and bin/update on
// the node writes them to its ESP, beside the old and renamed where the room
// allows, and reads them back. Only the files named are replaced.
//
//   vx update [-k NODEKEY] [--key FILE] [--from ESPDIR] [--loader F] [--kernel F] [--bootfs F]
//             [--cmdline F] [--in-place] [--no-slot] [--tries N] [--reboot] NODE
//   vx update [-k NODEKEY] [--key FILE] (--commit | --rollback | --slots) [--reboot] NODE

import CpuProtocol
import CpuTerminal
import HostSystem
import Noise
import Synchronization

private let usage = "usage: vx update [-k NODEKEY] [--key FILE] [--from ESPDIR] [--loader F] [--kernel F] [--bootfs F] [--cmdline F] [--in-place] [--no-slot] [--tries N] [--reboot] NODE | vx update ... (--commit | --rollback | --slots) [--reboot] NODE"

/// True once, to the first who asks.
private final class Once: Sendable {
  let used = Mutex(false)
  func first() -> Bool { used.withLock { let was = $0; $0 = true; return !was } }
}

/// A session's text, each piece shown as it comes if `live`.
/// How the node is reached: over TCP in Noise, or over a Unix socket in the clear (a node's virtio console, `vx cpu --socket`).
private struct Via {
  var host: String, port: Int
  var key: StaticKey?, node: [UInt8] = []
  var socket: String?
}

private func session(_ via: Via, root: String, _ command: String, live: Bool = false)
  -> String?
{
  let captured = Captured()
  let notes = Once()
  let console = Console(read: { _ in [] },
                        write: { bytes in
                          captured.bytes.withLock { $0 += bytes }
                          if live { print(String(decoding: bytes, as: UTF8.self).filter { $0 != "\r" }, terminator: "") }
                        },
                        note: {
                          _ = notes.first()
                          while true { pause() }
                        })
  do throws(TerminalError) {
    if let socket = via.socket {
      let status = try CpuTerminal.runClear(try Link.unix(socket), command: command, tree: TerminalTree(root: root, console: console))
      if !status.isEmpty { complain("update: \(status)") }
    } else if let key = via.key {
      let link = try Link.tcp(via.host, port: via.port)
      try CpuTerminal.run(link, key: key, node: via.node, command: command, tree: TerminalTree(root: root, console: console))
    }
  } catch {
    complain("update: \(error)")
    return nil
  }
  return String(decoding: captured.bytes.withLock { $0 }, as: UTF8.self).filter { $0 != "\r" }
}

/// The first file of `dir` whose name ends `.EFI` (any case): the loader of an ESP built here.
private func loaderIn(_ dir: String) -> String? {
  let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
  return names.sorted().first { $0.lowercased().hasSuffix(".efi") }.map { dir + "/" + $0 }
}

/// `update --commit`, `--rollback` or `--slots` on the node (update(8)), its lines shown as they come.
private func slotAction(_ action: String, _ host: String, _ via: Via, reboot: Bool) -> Bool {
  let stage = (ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp") + "/vx-update-\(getpid())"
  removeTree(stage)
  makeDirectory(stage)
  defer { removeTree(stage) }
  guard let out = session(via, root: stage, "update \(action)", live: true) else { return false }
  guard out.contains("update: passed") || (action == "--slots" && out.contains("update: slots:")) else {
    complain("update: the node refused: \(out.split(whereSeparator: { $0.isNewline }).last.map(String.init) ?? "it said nothing")")
    return false
  }
  guard reboot else { return true }
  _ = session(via, root: stage, "reboot")
  print("update: \(host): restarting")
  return true
}

func updateCommand(_ args: [String]) -> Bool {
  var given: String?, keyPath = TerminalKey.defaultPath
  var files: [(label: String, path: String)] = []
  var from: String?, inPlace = false, reboot = false, noSlot = false
  var tries: String?, action: String?
  var words: [String] = []
  var socket: String?
  var rest = args[...]
  while let a = rest.popFirst() {
    switch a {
    case "-k":
      guard let k = rest.popFirst() else { fail(usage) }
      given = k
    case "--key":
      guard let p = rest.popFirst() else { fail(usage) }
      keyPath = p
    case "--socket":
      guard let p = rest.popFirst() else { fail(usage) }
      socket = p
    case "--from":
      guard let d = rest.popFirst() else { fail(usage) }
      from = d
    case "--loader", "--kernel", "--bootfs", "--cmdline":
      guard let f = rest.popFirst() else { fail(usage) }
      files.removeAll { $0.label == String(a.dropFirst(2)) }
      files.append((String(a.dropFirst(2)), f))
    case "--in-place": inPlace = true
    case "--no-slot": noSlot = true
    case "--tries":
      guard let t = rest.popFirst(), t.count == 1, "123456789".contains(t) else { fail("update: --tries takes 1 to 9") }
      tries = t
    case "--commit", "--rollback", "--slots":
      guard action == nil else { fail(usage) }
      action = a
    case "--reboot": reboot = true
    default:
      guard !a.hasPrefix("-") else { fail(usage) }
      words.append(a)
    }
  }
  var host = socket ?? "", port = 0
  if socket == nil {
    guard words.count == 1, let (h, p) = cpuAddress(words[0]) else { fail(usage) }
    host = h; port = p
  } else {
    guard words.isEmpty else { fail(usage) }
  }
  var via = Via(host: host, port: port, key: nil, socket: socket)
  if socket == nil {
    let key: StaticKey
    do throws(TerminalError) { key = try TerminalKey.load(keyPath) } catch { fail("update: \(error)") }
    via.key = key
    via.node = nodeKey(given, host, "update")
  }
  if action != nil {
    // The slot record alone (update(8)): no files to put.
    guard files.isEmpty, from == nil, !inPlace, !noSlot, tries == nil else { fail(usage) }
    return slotAction(action ?? "", host, via, reboot: reboot)
  }
  // An ESP built here (build/<arch>/esp-<name>): its files, but those named.
  if let from {
    let wanted: [(String, String)] = [("kernel", from + "/croi/kernel.elf"), ("bootfs", from + "/croi/bootfs.img"),
                                      ("cmdline", from + "/croi/cmdline")]
    for (label, path) in wanted where !files.contains(where: { $0.label == label }) { files.append((label, path)) }
    if !files.contains(where: { $0.label == "loader" }) {
      guard let loader = loaderIn(from + "/EFI/BOOT") else { fail("update: no loader (.EFI) in \(from)/EFI/BOOT") }
      files.append(("loader", loader))
    }
  }
  guard !files.isEmpty else { fail("update: nothing to put: --from ESPDIR, or --loader, --kernel, --bootfs and --cmdline") }
  var st = stat()
  for f in files {
    // stat(2): FoundationEssentials, vx's on Linux, has no fileExists(atPath:isDirectory:).
    guard stat(f.path, &st) == 0, UInt32(st.st_mode) & UInt32(S_IFMT) != UInt32(S_IFDIR), st.st_size > 0 else {
      fail("update: \(f.path): not a file, or empty")
    }
  }

  // The files to serve, as links in a directory of their own: nothing is copied but what the link carries.
  let stage = (ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp") + "/vx-update-\(getpid())"
  removeTree(stage)
  makeDirectory(stage)
  defer { removeTree(stage) }
  for f in files {
    let absolute = f.path.hasPrefix("/") ? f.path : FileManager.default.currentDirectoryPath + "/" + f.path
    if symlink(absolute, stage + "/" + f.label) != 0 {
      do { try FileManager.default.copyItem(atPath: f.path, toPath: stage + "/" + f.label) } catch {
        complain("update: can't serve \(f.path): \(error)")
        return false
      }
    }
  }

  // The node must have the esp service's volume: the system is installed on a disk it can see.
  guard let seen = session(via, root: stage, "ls /mnt/esp/croi; cat /mnt/esp/status") else { return false }
  guard seen.contains("kernel.elf") else {
    complain("update: \(host) has no installed system's ESP at /mnt/esp (its esp service says: \(seen.split(whereSeparator: { $0.isNewline }).last.map(String.init) ?? "nothing")): update(8), install(8)")
    return false
  }
  // The apps of its volume, to say which may need a rebuild.
  let apps = session(via, root: stage, "cat /svc/launcher/status") ?? ""
  let volumeApps = apps.split(whereSeparator: { $0.isNewline }).filter { $0.hasSuffix(" volume") }
    .compactMap { $0.split(separator: " ").first.map(String.init) }

  let line = ["update"] + (inPlace ? ["--in-place"] : []) + (noSlot ? ["--no-slot"] : []) + (tries.map { ["--tries", $0] } ?? [])
    + files.map { "'\($0.label)=/mnt/term/root/\($0.label)'" }
  guard let out = session(via, root: stage, line.joined(separator: " "), live: true) else { return false }
  guard out.contains("update: passed") else {
    complain("update: the node did not report passed: nothing about the new system can be relied on until it does (update(8) says what a cut update leaves)")
    return false
  }
  if out.contains("on trial") {
    print("update: \(host): the new system starts at the node's next boot, on trial: the node keeps it if the boot comes up, "
      + "and goes back if it doesn't (`vx update --rollback` goes back by hand)")
  } else {
    print("update: \(host): the new system starts at the node's next boot")
  }
  if !volumeApps.isEmpty {
    print("update: apps of the node's volume linked against its libraries (\(volumeApps.joined(separator: ", "))) are refused after the boot if the libraries or the kernel's interface changed: "
      + "the launcher's status says `rebuild needed: built for another system`, and `vx install` of a build made against the new system starts them again (vx-install(1))")
  }
  guard reboot else { return true }
  _ = session(via, root: stage, "reboot")
  print("update: \(host): restarting")
  return true
}
