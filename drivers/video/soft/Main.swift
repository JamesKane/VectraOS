// SPDX-License-Identifier: BSD-3-Clause

// bin/video-soft (video-soft(8)): the video class served by a process, with
// software codecs behind it (D207 point 6). Its tree, at /svc/video-soft, is a
// device directory of the class: `caps`, `status`, `clone` and a directory
// for each session. Its one codec is `vxrle`, the test codec the class's
// tests drive; nothing here decodes a standard format.

import IPC
import Node
import Sys

@main struct VideoSoft {
  static func main() {
    let startup = Startup.current
    let spec = VideoCatalog.software()
    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      let device = VideoDevice(tree: tree, spec: spec)
      device.install()
      print("video-soft: codec vxrle, memory budget \(spec.budget) bytes, \(spec.sessionBytes) a session")
      print("budget name=video.copies value=0 unit=bytes limit=0")
      guard let export = startup.export() else { Process.fail("no export (its manifest's `export`)") }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
