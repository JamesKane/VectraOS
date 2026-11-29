// SPDX-License-Identifier: BSD-3-Clause

// bin/fat-test: an installer's way into an EFI system partition that
// other systems use (fatfs(4), D132, D186), run by the launcher
// (launcher.until=fat-test) in boot-fat. QEMU's virtio disk has an ESP
// partition made by the host (services/fatfs/tests/make-disk.sh) that holds
// other systems' files: a firmware's removable-path loader, FreeBSD's and
// Ubuntu's, dated copies in \croi, a long name. bin/fatfs serves it at
// /mnt/esp. The test checks those files whole, adds VectraOS's own
// (\EFI\vectra and \croi, a new directory and files among the old), makes
// and removes and renames some, checks every old file again, has the
// launcher restart fatfs (a mount of the volume anew from the disk), and
// checks everything again. The host then checks the image with fsck and
// that the other systems' files are byte for byte what they were.

import Node
import Sys

nonisolated(unsafe) var failures = 0

func check(_ condition: Bool, _ name: String) {
  print("fat-test: \(condition ? "ok" : "FAILED"): \(name)")
  if !condition { failures += 1 }
}

/// The same bytes the host's `vx fat IMAGE put-pattern` writes.
func pattern(_ seed: Int, _ n: Int) -> [UInt8] {
  var out = [UInt8](repeating: 0, count: n)
  for i in 0..<n { out[i] = UInt8(truncatingIfNeeded: (i &* 31 &+ seed &* 7) % 251) }
  return out
}

func text(_ s: String) -> [UInt8] { Array(s.utf8) }

func lines(_ text: String) -> [String] { text.utf8.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) } }

func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}

/// What the other systems left on the partition.
let others: [(String, [UInt8])] = [
  ("EFI/BOOT/BOOTAA64.EFI", pattern(1, 150_000)),
  ("EFI/FreeBSD/loader.efi", pattern(2, 70_000)),
  ("EFI/ubuntu/shimaa64.efi", text("shim")),
  ("croi/croi.20261031", pattern(3, 40_000)),
  ("croi/BOOTAA64.EFI.20261031", pattern(4, 20_000)),
  ("Long Named Other File.txt", text("not ours")),
]

/// What VectraOS puts there.
let ours: [(String, [UInt8])] = [
  ("EFI/vectra/BOOTAA64.EFI", pattern(5, 200_000)),
  ("croi/kernel.bin", pattern(6, 300_000)),
  ("croi/bootfs.img", pattern(7, 1_000_000)),
  ("croi/cmdline", text("userboot.next=bin/launcher croi.debug_syscalls=on")),
  ("croi/A Long Name With Spaces.txt", text("long")),
]

func readFile(_ ns: Namespace, _ path: String) -> [UInt8]? {
  guard var f = try? ns.open("/mnt/esp/" + path) else { return nil }
  var out: [UInt8] = []
  while let part = try? f.read(offset: UInt64(out.count), max: 32768), !part.isEmpty { out += part }
  return out
}

func writeFile(_ ns: Namespace, _ path: String, _ data: [UInt8]) -> Bool {
  guard var f = try? ns.create("/mnt/esp/" + path, kind: .file) else { return false }
  var done = 0
  while done < data.count {
    let n = min(32768, data.count - done)
    guard (try? f.write(offset: UInt64(done), Array(data[done..<(done + n)]))) == UInt32(n) else { return false }
    done += n
  }
  return true
}

func names(_ ns: Namespace, _ dir: String) -> [String] {
  ((try? ns.list("/mnt/esp/" + dir)) ?? []).map { $0.name }
}

/// Every file of `files` there, whole.
func allThere(_ ns: Namespace, _ files: [(String, [UInt8])]) -> Bool {
  for (path, data) in files where readFile(ns, path) != data { print("fat-test: \(path) differs"); return false }
  return true
}

/// The mount, once the service answers.
func waitForMount(_ ns: Namespace) -> Bool {
  let deadline = Clock.monotonic() + 20_000_000_000
  while Clock.monotonic() < deadline {
    if (try? ns.list("/mnt/esp")) != nil { return true }
    sleep(until: Clock.monotonic() + 50_000_000)
  }
  return false
}

@main struct FatTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) {
      ns = try Namespace(Startup.current)
    } catch {
      print("fat-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    check(waitForMount(ns), "bin/fatfs serves the ESP at /mnt/esp")
    for l in lines(ns.readText("/svc/fatfs/status") ?? "") { print("fat-test: status: \(l)") }
    check(allThere(ns, others), "the other systems' files are whole as the host left them")
    let root = names(ns, "")
    check(root.contains { $0.utf8.elementsEqual("EFI".utf8) } && root.contains { $0.utf8.elementsEqual("croi".utf8) },
          "the root lists EFI and croi")
    check(names(ns, "croi").count == 2, "croi lists the two dated files")
    check(readFile(ns, "efi/boot/bootaa64.efi") == others[0].1, "names match without regard to case")
    check(readFile(ns, "long named other file.TXT") == others[5].1, "a long name matches without regard to case")

    // VectraOS's own files: a directory made among the others, files in it
    // and in \croi, with a long name among them.
    check((try? ns.create("/mnt/esp/EFI/vectra", kind: .directory)) != nil, "\\EFI\\vectra is made")
    var wrote = true
    for (path, data) in ours { wrote = writeFile(ns, path, data) && wrote }
    check(wrote, "the loader, kernel, bootfs and cmdline are written")
    check(allThere(ns, ours), "they read back whole")
    check(allThere(ns, others), "the other systems' files are whole after the writes")
    check(names(ns, "croi").count == 2 + 4, "croi lists the old and the new")
    check((try? ns.create("/mnt/esp/EFI/vectra/BOOTAA64.EFI", kind: .file)) == nil, "a name that is there can't be made again")
    check((try? ns.create("/mnt/esp/croi/BOOTAA64.EFI", kind: .file)) != nil, "a short name is made beside the long ones")
    check((try? ns.create("/mnt/esp/EFI/vectra/bad:name", kind: .file)) == nil, "a name FAT can't hold is refused")

    // A file made, grown, renamed, cut and removed.
    check(writeFile(ns, "scratch.tmp", pattern(8, 5000)), "a scratch file is written")
    check((try? ns.wstat("/mnt/esp/scratch.tmp", NodeIPC.Wstat(name: "a scratch file with a long name.tmp"))) != nil,
          "it is renamed to a long name")
    check(readFile(ns, "A SCRATCH FILE WITH A LONG NAME.TMP") == pattern(8, 5000), "its bytes are the same")
    check((try? ns.wstat("/mnt/esp/a scratch file with a long name.tmp", NodeIPC.Wstat(size: 100))) != nil, "it is cut to 100 bytes")
    check(readFile(ns, "a scratch file with a long name.tmp") == Array(pattern(8, 5000)[0..<100]), "what is left is its first 100")
    if var f = try? ns.open("/mnt/esp/a scratch file with a long name.tmp") { check((try? f.remove()) != nil, "it is removed") }
    check(!names(ns, "").contains { $0.utf8.starts(with: "a scratch".utf8) }, "and gone from the root")
    check(allThere(ns, others), "the other systems' files are whole after the scratch file")

    // The volume mounted anew.
    check(ns.writeText("/svc/launcher/ctl", "restart fatfs\n"), "the launcher restarts fatfs")
    var running = false
    let deadline = Clock.monotonic() + 20_000_000_000
    while !running, Clock.monotonic() < deadline {
      sleep(until: Clock.monotonic() + 100_000_000)
      running = lines(ns.readText("/svc/launcher/status") ?? "").contains { $0.utf8.starts(with: "fatfs running".utf8) }
    }
    check(running && waitForMount(ns), "fatfs is serving again")
    let status = ns.readText("/svc/fatfs/status") ?? ""
    for l in lines(status) { print("fat-test: status: \(l)") }
    check(holds(status, "mounted clean"), "the volume was left clean")
    check(allThere(ns, others), "after the new mount, the other systems' files are whole")
    check(allThere(ns, ours), "after the new mount, VectraOS's files are whole")
    check(names(ns, "EFI").count == 4, "EFI lists BOOT, FreeBSD, ubuntu and vectra")

    print("fat-test: \(failures == 0 ? "passed" : "\(failures) failed")")
    Process.exit(code: failures == 0 ? 0 : 1)
  }
}
