// SPDX-License-Identifier: BSD-3-Clause

// bin/usb-test: USB sticks, a mouse and a keyboard through bin/xhci, in the
// drivers' boot (kernel-athanor/tools/check-driver.sh), where QEMU's
// qemu-xhci holds a usb-storage drive made by `vx disk` with a taisce
// partition. It waits for the stick's disk at /dev/sdU0 and checks that it
// answers with its geometry and its GPT's partition, that the protective
// MBR and the table read back as `vx disk` writes them and the partition's
// bytes are the disk's at its start, that 160 KiB written to the partition
// read back the same (through the partition and through the whole disk),
// and that flush works. It then has QEMU pull the stick out: the disk is
// empty and a file opened on the stick fails. The stick put back has what
// was written. A read-only stick put in after it is read only: its writes
// are refused. A mouse plugged in where the sticks were moves the pointer,
// and a keyboard on a hub types: its key comes out of /dev/kbd. It prints
// the driver's status, and exits 0 if every check passed.

import Node
import Sys

func lines(_ text: String) -> [String] { text.utf8.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) } }

func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}

/// Polls `path` until `done` takes its text, or `seconds` pass: the text.
func waitFor(_ ns: Namespace, _ path: String, seconds: Int64 = 30, _ done: (String) -> Bool) -> String {
  let deadline = Clock.monotonic() + seconds * 1_000_000_000
  var text = ""
  while Clock.monotonic() < deadline {
    text = ns.readText(path) ?? ""
    if done(text) { break }
    sleep(until: Clock.monotonic() + 50_000_000)
  }
  return text
}

/// The first xhci driver's status file.
func driverPath(_ ns: Namespace) -> String {
  let drivers = ((try? ns.list("/svc/devmgr/drivers")) ?? []).map { $0.name }.filter { $0.utf8.starts(with: "xhci".utf8) }
  return "/svc/devmgr/drivers/\(drivers.first ?? "xhci")/status"
}

func driverStatus(_ ns: Namespace) -> String { ns.readText(driverPath(ns)) ?? "" }

func read(_ ns: Namespace, _ path: String, at offset: UInt64, count: Int) -> [UInt8]? {
  guard var f = try? ns.open(path) else { return nil }
  var out: [UInt8] = []
  while out.count < count {
    guard let part = try? f.read(offset: offset + UInt64(out.count), max: UInt32(min(32768, count - out.count))),
      !part.isEmpty
    else { return nil }
    out += part
  }
  return out
}

func write(_ ns: Namespace, _ path: String, at offset: UInt64, _ bytes: [UInt8]) -> Bool {
  guard var f = try? ns.open(path) else { return false }
  var done = 0
  while done < bytes.count {
    let n = min(32768, bytes.count - done)
    guard (try? f.write(offset: offset + UInt64(done), Array(bytes[done..<(done + n)]))) == UInt32(n) else { return false }
    done += n
  }
  return true
}

/// The start sector of a partition in a ctl's text (`part taisce 2048 131039`).
func partitionStart(_ ctl: String, _ name: String) -> UInt64? {
  for l in lines(ctl) where l.utf8.starts(with: "part \(name) ".utf8) {
    let words = l.utf8.split(separator: 0x20)
    if words.count == 4 { return UInt64(String(decoding: words[2], as: UTF8.self)) }
  }
  return nil
}

func hasStick(_ text: String) -> Bool { holds(text, "part taisce ") }

/// What a status line `pointer reports to mouse <n>, refused <m>` counts together.
func pointerReports(_ text: String) -> Int {
  for l in lines(text) where l.utf8.starts(with: "pointer reports to mouse ".utf8) {
    var total = 0
    for w in l.utf8.split(whereSeparator: { $0 < 0x30 || $0 > 0x39 }) { total += Int(String(decoding: w, as: UTF8.self)) ?? 0 }
    return total
  }
  return 0
}

/// A keyboard on the hub: a key pressed and let go is `k`, `c` and `K` on
/// /dev/kbd, which kbdfs makes of what the driver wrote.
func keyboard(_ ns: Namespace) {
  guard var kbd = try? ns.open("/dev/kbd") else { return check(false, "/dev/kbd opens") }
  let before = keysSent(driverStatus(ns))
  print("qemu: device_add usb-kbd,bus=usb.0,port=4.1,id=keys1")
  let plugged = waitFor(ns, driverPath(ns)) { holds($0, ": keyboard") }
  check(holds(plugged, " hub, ") && holds(plugged, ": keyboard"), "a keyboard plugged into the hub is a keyboard")
  if !holds(plugged, ": keyboard") { for l in lines(plugged) { print("usb-test: xhci: " + l) } }
  print("qemu: sendkey a")
  // What is held and what was typed; a read waits for its keys.
  let typed = Array("ka\0ca\0K\0".utf8)
  func seen(_ b: [UInt8]) -> Bool {
    b.count >= typed.count && (0...(b.count - typed.count)).contains { Array(b[$0..<$0 + typed.count]) == typed }
  }
  var bytes: [UInt8] = []
  while !seen(bytes), bytes.count < 64, let more = try? kbd.read(offset: 0, max: 64), !more.isEmpty { bytes += more }
  check(seen(bytes), "its key is typed at /dev/kbd: held, typed, let go")
  check(keysSent(driverStatus(ns)) == before + 2, "the driver sent it, pressed and let go")
  print("qemu: device_del keys1")
  check(!holds(waitFor(ns, driverPath(ns)) { !holds($0, ": keyboard") }, ": keyboard"), "pulled out, it is gone")
}

/// The number in a status line `keys to kbdfs <n>, refused <m>`.
func keysSent(_ text: String) -> Int {
  for l in lines(text) where l.utf8.starts(with: "keys to kbdfs ".utf8) {
    let words = l.utf8.split(whereSeparator: { $0 < 0x30 || $0 > 0x39 })
    return words.first.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
  }
  return 0
}

@main struct USBTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) {
      ns = try Namespace(Startup.current)
    } catch {
      Log.error("usb-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let disk = "/dev/sdU0"
    let ctl = waitFor(ns, "\(disk)/ctl", seconds: 60) { hasStick($0) }
    for l in lines(ctl) { note("usb-test: \(disk): \(l)") }
    for l in lines(driverStatus(ns)) { note("usb-test: xhci: \(l)") }
    check(hasStick(ctl), "the stick is a disk at \(disk), its GPT's taisce partition read")
    check(lines(ctl).contains { $0.utf8.starts(with: "inquiry QEMU ".utf8) }, "its INQUIRY names the device")
    check(lines(ctl).contains { $0.utf8.elementsEqual("geometry 131072 512".utf8) }, "its geometry is READ CAPACITY's: 64 MiB of 512-byte sectors")
    guard let start = partitionStart(ctl, "taisce") else {
      Log.error("usb-test: FAILED: \(failures + 1) failed")
      Process.exit(code: 1)
    }

    // What `vx disk` wrote: the protective MBR and the GPT header.
    let head = read(ns, "\(disk)/data", at: 0, count: 1024) ?? []
    check(head.count == 1024 && head[510] == 0x55 && head[511] == 0xAA, "the protective MBR's signature reads back")
    check(head.count == 1024 && Array(head[512..<520]) == Array("EFI PART".utf8), "the GPT's header reads back at sector 1")
    // The partition is the disk from its first sector.
    let inside = read(ns, "\(disk)/taisce", at: 0, count: 8192)
    let whole = read(ns, "\(disk)/data", at: start * 512, count: 8192)
    check(inside != nil && inside == whole, "the partition's first bytes are the disk's at its start sector")

    // 160 KiB written past the volume's first bytes, read back through the
    // partition and the disk; and 100 bytes at an offset no sector starts at.
    var seed = UInt64(truncatingIfNeeded: Clock.monotonic()) | 1
    var bytes = [UInt8](repeating: 0, count: 160 * 1024)
    for i in 0..<bytes.count {
      seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
      bytes[i] = UInt8(truncatingIfNeeded: seed)
    }
    let at: UInt64 = 64 * 1024
    // A file opened before the stick is pulled.
    var stale = try? ns.open("\(disk)/taisce")
    check(write(ns, "\(disk)/taisce", at: at, bytes), "160 KiB are written to the partition")
    check(read(ns, "\(disk)/taisce", at: at, count: bytes.count) == bytes, "they read back the same")
    check(read(ns, "\(disk)/data", at: start * 512 + at, count: bytes.count) == bytes, "and are the disk's at the partition's start")
    check(read(ns, "\(disk)/taisce", at: at + 70_001, count: 100) == Array(bytes[70_001..<70_101]),
          "100 bytes at an offset no sector starts at read back the same")
    check(ns.writeText("\(disk)/ctl", "flush\n"), "flush is answered")
    // Writes that are not whole sectors are refused, as on any disk.
    check(!write(ns, "\(disk)/taisce", at: 3, [1, 2, 3]), "a write that isn't whole sectors fails")
    let status = driverStatus(ns)
    check(holds(status, "disk: reads ") && holds(status, "flushes 1,") && holds(status, "failures 0,"),
          "the driver counted the requests, none failed")

    // Pulled out: the disk is empty, and the file opened on the stick fails.
    print("qemu: device_del stick")
    let gone = waitFor(ns, "\(disk)/ctl") { holds($0, "inquiry none\n") }
    check(holds(gone, "inquiry none\n") && holds(gone, "geometry 0 512\n"), "a stick pulled out leaves a disk of no sectors")
    check(stale != nil && (try? stale!.read(offset: 0, max: 512)) == nil, "a file opened on the stick fails")
    check(holds(waitFor(ns, driverPath(ns)) { holds($0, "disk: no stick") }, "disk: no stick"),
          "the driver says there is no stick")

    // Put back: what was written is there.
    print("qemu: device_add usb-storage,bus=usb.0,drive=stick,id=stick1")
    let back = waitFor(ns, "\(disk)/ctl") { hasStick($0) }
    if !hasStick(back) { for l in lines(driverStatus(ns)) { note("usb-test: xhci: \(l)") } }
    check(hasStick(back), "the stick put back is the disk again")
    check(read(ns, "\(disk)/taisce", at: at, count: bytes.count) == bytes, "what was written reads back from it")
    check(stale != nil && (try? stale!.read(offset: 0, max: 512)) == nil, "the file opened on the first stick still fails")
    stale = nil

    // Pulled out while it is being read: the reads end, and so does the disk.
    print("qemu: device_del stick1")
    var reads = 0
    var ended = false
    let until = Clock.monotonic() + 20_000_000_000
    while Clock.monotonic() < until {
      if read(ns, "\(disk)/taisce", at: at, count: 32768) == nil {
        ended = true
        break
      }
      reads += 1
    }
    note("usb-test: \(reads) reads of 32 KiB before the stick was gone")
    check(ended, "reads under way when the stick is pulled out fail")
    let after = waitFor(ns, "\(disk)/ctl") { holds($0, "inquiry none\n") }
    check(holds(after, "inquiry none\n"), "and its disk is empty")

    // A stick that is write protected is read only.
    print("qemu: device_add usb-storage,bus=usb.0,drive=stickro,id=stickro")
    let readOnly = waitFor(ns, "\(disk)/ctl") { hasStick($0) }
    check(hasStick(readOnly), "a write protected stick is a disk")
    check(holds(driverStatus(ns), ", read only\n"), "the driver says it is read only")
    check(read(ns, "\(disk)/data", at: 512, count: 8) == Array("EFI PART".utf8), "its table reads")
    check(!write(ns, "\(disk)/taisce", at: 0, [UInt8](repeating: 1, count: 512)), "a write to it is refused")

    // A mouse plugged in where sticks were: its endpoint is armed, and the
    // pointer's reports reach the driver.
    print("qemu: device_del stickro")
    check(holds(waitFor(ns, driverPath(ns)) { holds($0, "disk: no stick") }, "disk: no stick"), "the last stick is pulled out")
    print("qemu: device_add usb-mouse,bus=usb.0,port=4.2,id=mouse1")
    let plugged = waitFor(ns, driverPath(ns)) { holds($0, ": mouse") }
    check(holds(plugged, ": mouse"), "a mouse plugged in after the sticks is a mouse")
    let before = pointerReports(plugged)
    var moved = before
    var tries = 0
    while moved == before && tries < 40 {
      print("qemu: mouse_move 5 5")
      moved = pointerReports(waitFor(ns, driverPath(ns), seconds: 2) { pointerReports($0) != before })
      tries += 1
    }
    check(moved != before, "its reports reach the driver")
    keyboard(ns)

    Process.exit(code: finish())
  }
}
