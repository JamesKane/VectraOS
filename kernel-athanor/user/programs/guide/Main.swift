// SPDX-License-Identifier: BSD-3-Clause

// guide: the manual as hypertext, a Kit app (guide(4)). It reads every page under /bootfs/lib/man once and opens at the Contents.

import Guide
import GuideApp
import GuideViewer
import IPC
import Kit
import KitPlatform
import Node
import Sys

final class NativeHost: GuideHost {
  let ns: Namespace
  init(ns: Namespace) { self.ns = ns }

  func read(_ entry: ManualEntry) -> [UInt8]? { bytes("/bootfs/lib/man/" + entry.path) }

  func bytes(_ path: String) -> [UInt8]? {
    guard var file = try? ns.open(path) else { return nil }
    var out: [UInt8] = []
    var offset: UInt64 = 0
    while let chunk = try? file.read(offset: offset, max: 65536), !chunk.isEmpty { out += chunk; offset += UInt64(chunk.count) }
    return out
  }

  /// Every page's bytes, as `section/name` paths.
  func pages() -> [(path: String, bytes: [UInt8])] {
    var out: [(path: String, bytes: [UInt8])] = []
    for s in 1...8 {
      for e in (try? ns.list("/bootfs/lib/man/\(s)")) ?? [] {
        if let b = bytes("/bootfs/lib/man/\(s)/\(e.name)") { out.append(("\(s)/\(e.name)", b)) }
      }
    }
    return out
  }
}

func run(_ startup: UInt64) throws -> UInt64 {
  let started = try Startup.run(at: startup)
  let ns = Namespace()
  var i = 0
  while i < started.names.count {
    if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try ns.mount(h, at: started.names[i]) }
    i += 1
  }
  let session = try Session()
  session.appName = "Guide"
  let host = NativeHost(ns: ns)
  let app = GuideApp(library: ManualLibrary(pages: host.pages()), host: host)
  try session.open(ns, app, width: 760, height: 560)
  var reported = false
  session.afterFrame = {
    if !reported {
      reported = true
      var place = "other"
      if case .contents = app.viewer.place { place = "contents" }
      Log.write("athanor: guide: window drawn, \(app.library.entries.count) pages, place \(place)\n")
    }
    return false
  }
  session.run()
  return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do { Process.exit(code: try run(startup)) } catch { Log.write("athanor: guide: FAILED\n"); Process.exit(code: 1) }
}
