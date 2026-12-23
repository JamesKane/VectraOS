// SPDX-License-Identifier: BSD-3-Clause

// bin/bootfs (D71): the boot image as a tree, read only, as Fuchsia's
// /boot. Each of its files at its path (bin/rc, lib/..., etc/manifests/...)
// is read from the image's own pages, mapped here. Its memory (Node's
// `memory`) is a copy, made for the first program that asks and shared by
// all, since the kernel has no memory over a part of another's; it can't
// run: the launcher starts the image's programs from the image itself. Only
// a file of lib/ is given to run, for dlopen (system/ld): a copy of its
// own, sealed (`Memory.runnable`), made for the first that asks, by the
// right its manifest's `programs` gives. A manifest mounts its bin/ at
// /bin (`mount /bin bootfs/bin`), and a process starts what it finds
// there. Beside them, `status`.

import IPC
import Node
import Sys

@main struct BootfsMain {
  static func main() {
    let start = Startup.current
    guard let bootfs = start.take(HandleType.bootfs) else {
      Process.fail("no boot image (its manifest's `bootfs`)")
    }
    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      // Mapped for good: the files are read where they are.
      let image = try Bootfs.map(bootfs.release(), me: Process.own)
      let files = image.files(prefix: "")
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
        let base = unsafe UnsafeRawPointer(bitPattern: UInt(image.base + f.offset))!
        let b = Array(f.name.utf8)
        let library = b.count > 4 && b[0] == 0x6C && b[1] == 0x69 && b[2] == 0x62 && b[3] == 0x2F  // lib/
        unsafe tree.memory(f.name, at: base, size: f.length, runs: library)
        // The same again, under commands/.
        if let name = command(f.name) { unsafe tree.memory("commands/" + name, at: base, size: f.length) }
      }
      let count = files.count
      tree.text("status", read: { "serving \(count) files\n" })
      guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
      try tree.serve(export)
      dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
