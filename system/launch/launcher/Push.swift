// SPDX-License-Identifier: BSD-3-Clause

// Push and run, where bootfs has `etc/launcher/push` (a cpu image's): its
// first line, `SERVICE PATH`, names a directory of that service's tree (`fs
// volume/bin`), made once the service has answered. A program there is
// started in place of bootfs's `bin/` one of its name: its bytes are copied
// into memory of the launcher's own, as an app's are (Volume.swift), so no
// other service holds the right to make code.

import Directives
import Launch
import Node
import Sys

final class Push: Sendable {
  let service: String
  let path: String
  let launcher: Launcher

  init(_ text: String, launcher: Launcher) {
    let words = Directives.lines(Array(text.utf8)).map { Directives.words($0) }.first { !$0.isEmpty } ?? []
    service = words.first ?? "fs"
    path = words.count > 1 ? words[1] : "volume/bin"
    self.launcher = launcher
    say("programs pushed to \(service)/\(path) run before the boot image's")
  }

  /// The directory, made if it isn't there: once its service answers.
  func made() {
    guard var root = try? launcher.open(service), (try? root.walk(path)) == nil else { return }
    var names = NodeIPC.names(path)
    guard let last = names.popLast() else { return }
    if (try? root.create(last, kind: .directory, in: names.joined(separator: "/"))) == nil { say("push: can't make \(service)/\(path)") }
  }

  /// The pushed build of `name`, if there is one.
  func program(_ name: String) -> ProgramEntry? {
    guard NodeIPC.isValidName(name), !NodeIPC.same(name, ".."), var root = try? launcher.open(service),
      var file = try? root.open(path + "/" + name), let st = try? file.stat(fields: NodeIPC.Fields.size), st.qid.kind == .file
    else { return nil }
    guard let memory = try? whole(file, size: st.size) else {
      say("push: \(name) can't be read whole: the boot image's runs")
      return nil
    }
    return ProgramEntry(path: "push:" + name, memory: memory)
  }
}
