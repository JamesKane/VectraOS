// SPDX-License-Identifier: BSD-3-Clause

// Push and run: a program built elsewhere and copied to a service's tree
// runs in place of the boot image's. Written for the frozen Croi Sys, and
// built by nothing until Athanor's loader takes a program from memory that
// isn't the boot image's (README, "What isn't here").

import Directives
import Launch
import Node
import Sys

/// Push and run, where bootfs has `etc/launcher/push` (a cpu image's):
/// its first line, `SERVICE PATH`, names a directory of that service's tree
/// (`fs volume/bin`), made once the service has answered. A program
/// there is started in place of bootfs's `bin/` one of its name: its
/// bytes, given as memory, made runnable here with the VMEX resource, so
/// no other service holds the right to make code.
final class Push: @unchecked Sendable {
  let service: String
  let path: String
  let vmex: UInt32
  let launcher: Launcher
  /// Each pushed build's VMO, the latest of each name, kept while
  /// processes start from it.
  let held = Locked<[(name: String, vmo: UInt32)]>([])

  @discardableResult
  init(_ text: String, vmex: UInt32, launcher: Launcher) {
    // Its first line with words, `#` comments dropped.
    let words = Directives.lines(Array(text.utf8)).map { Directives.words($0) }.first { !$0.isEmpty } ?? []
    service = words.first ?? "fs"
    path = words.count > 1 ? words[1] : "volume/bin"
    self.vmex = vmex
    self.launcher = launcher
    print("launcher: programs pushed to \(service)/\(path) run before bootfs's")
    launcher.readied = { [self] name in if NodeIPC.same(name, service) { made() } }
    launcher.pushed = { [self] name in program(name) }
  }

  /// The directory, made if it isn't there.
  func made() {
    guard var root = try? launcher.open(service), (try? root.walk(path)) == nil else { return }
    var names = NodeIPC.names(path)
    guard let last = names.popLast() else { return }
    _ = try? root.create(last, kind: .directory, in: names.joined(separator: "/"))
  }

  /// The pushed build of `name`, if there is one.
  func program(_ name: String) -> ProgramEntry? {
    guard NodeIPC.isValidName(name), var root = try? launcher.open(service),
      var file = try? root.open(path + "/" + name)
    else { return nil }
    // Named, so its mappings say they are a pushed build's (D102).
    guard let (image, size) = runnable(&file, vmex: vmex, label: "push:" + name) else { return nil }
    let old = held.withLock { h -> UInt32? in
      let i = h.firstIndex { NodeIPC.same($0.name, name) }
      let old = i.map { h[$0].vmo }
      if let i { h.remove(at: i) }
      h.append((name, image))
      return old
    }
    if let old { _ = Handle(raw: old) }  // closed: what started from it maps it still
    return ProgramEntry(image: image, offset: 0, length: size, name: name)
  }
}
