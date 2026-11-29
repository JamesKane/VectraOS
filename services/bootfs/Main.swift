// SPDX-License-Identifier: BSD-3-Clause

// bin/bootfs (D71): the boot image as a tree, read only, as Fuchsia's
// /boot. Each of its files at its path (bin/rc, lib/..., etc/manifests/...)
// is a read-only slice of the image's VMO, so that a program run from
// here maps the image's own pages, which every process shares (a
// copy-on-write child, as Fuchsia's bootsvc makes them, copied each page
// in at its first read); the loader's copy-on-write children of a
// program's writable segments read through the slice to the image. Read
// by mapping it and given as memory (Node's `memory`) that may run: the
// image's programs and libraries are what the system runs. A manifest
// mounts its bin/ at
// /bin (`mount /bin bootfs/bin`), and a process starts what it finds
// there. Beside them, `status`.

import IPC
import Node
import Sys

@main struct BootfsMain {
  static func main() {
    let start = Startup.current
    guard let bootfs = start.take(HandleType.info(HandleType.vmoBootfs)) else {
      Process.fail("no boot image (its manifest's `bootfs`)")
    }
    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      let files = try ProgramEntry.bootfs(bootfs)
      // commands/ (below): the programs of bin/ that the manual's section 1
      // has a page for, which are what a person types; the rest of bin/
      // (services, drivers, tests) are the system's to run.
      /// `bin/NAME`'s NAME, if the image has `lib/man/1/NAME`. (Bytes:
      /// tier 0's String has no prefix test.)
      func command(_ name: String) -> String? {
        let b = Array(name.utf8)
        guard b.count > 4, b[0] == 0x62, b[1] == 0x69, b[2] == 0x6E, b[3] == 0x2F else { return nil }
        let base = String(decoding: b[4...], as: UTF8.self)
        let page = "lib/man/1/" + base
        return files.contains { $0.name.utf8.elementsEqual(page.utf8) } ? base : nil
      }
      for f in files {
        // Its pages (each file starts on a page, padded to one), read only:
        // NO_WRITE keeps EXECUTE, which the image has.
        guard f.length > 0 else {
          tree.file(f.name, [])
          continue
        }
        let file = try VMO.child(bootfs, options: VMO.ChildOptions.slice | VMO.ChildOptions.noWrite,
                                 offset: UInt64(f.offset), size: (f.length + 4095) & ~4095)
        // Named after the file, so a process's mappings of it say which it
        // is (/proc/trace's procs, D102).
        try? file.setName(f.name)
        tree.memory(f.name, file, size: UInt64(f.length), executable: true)
        if let base = command(f.name) {
          // The same pages again, under commands/.
          let again = try VMO.child(bootfs, options: VMO.ChildOptions.slice | VMO.ChildOptions.noWrite,
                                    offset: UInt64(f.offset), size: (f.length + 4095) & ~4095)
          try? again.setName(f.name)
          tree.memory("commands/" + base, again, size: UInt64(f.length), executable: true)
        }
      }
      let count = files.count
      tree.text("status", read: { "serving \(count) files\n" })
      guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
