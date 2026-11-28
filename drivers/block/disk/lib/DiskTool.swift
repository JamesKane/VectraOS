// SPDX-License-Identifier: BSD-3-Clause

// disk(1)'s work (D185): a disk's partition table, listed and edited through
// the sd(3) directory that serves it. The table is `GPT.Table`'s, read
// through `data`; an edit is written through `data` too (the backup copy
// first, the primary last), made durable by ctl's `flush`, and read by sd
// again with ctl's `reread`. It never moves or resizes a partition and
// never writes a sector outside the table's. Shared by bin/disk and the
// test that runs it (bin/disk-test); a program says its output through
// `say`.

import IPC
import Node
import Sd
import Sys

struct DiskFailure: Error {
  let text: String
}

enum DiskTool {
  static let usage = """
    usage: disk SD [create NAME TYPE SIZE | delete NAME | name NAME NEWNAME]
    """

  /// A failure of the disk's files, in Plan 9's words.
  static func words(_ e: NodeIPC.NodeClient.Failure) -> String {
    switch e {
    case .remote(.notFound): "file does not exist"
    case .remote(.exists): "file already exists"
    case .remote(.invalid): "bad arg in system call"
    case .remote(.denied): "permission denied"
    case .remote(.isDirectory): "is a directory"
    case .remote(.unsupported): "operation not supported"
    case .remote: "i/o error"
    case .transport: "i/o on hungup channel"
    case .wire: "protocol error"
    }
  }

  /// A decimal number.
  static func number(_ text: String) -> UInt64? {
    let digits = Array(text.utf8)
    guard !digits.isEmpty, digits.count <= 18 else { return nil }
    var n: UInt64 = 0
    for d in digits {
      guard d >= 0x30, d <= 0x39 else { return nil }
      n = n * 10 + UInt64(d - 0x30)
    }
    return n
  }

  /// A size of bytes: digits, then `K`, `M`, `G` or `T` (binary), or none.
  static func bytes(_ text: String) -> UInt64? {
    var digits = Array(text.utf8)
    var unit: UInt64 = 1
    if let last = digits.last, last > 0x39 {
      switch last {
      case 0x4B, 0x6B: unit = 1 << 10
      case 0x4D, 0x6D: unit = 1 << 20
      case 0x47, 0x67: unit = 1 << 30
      case 0x54, 0x74: unit = 1 << 40
      default: return nil
      }
      digits.removeLast()
    }
    guard !digits.isEmpty, digits.count <= 15 else { return nil }
    var n: UInt64 = 0
    for d in digits {
      guard d >= 0x30, d <= 0x39 else { return nil }
      n = n * 10 + UInt64(d - 0x30)
    }
    let (product, overflow) = n.multipliedReportingOverflow(by: unit)
    return overflow ? nil : product
  }

  /// Bytes as `16M`, when exact, else as they are.
  static func size(_ n: UInt64) -> String {
    if n == 0 { return "0" }
    for (unit, letter) in [(UInt64(1) << 40, "T"), (1 << 30, "G"), (1 << 20, "M"), (1 << 10, "K")] where n % unit == 0 {
      return "\(n / unit)\(letter)"
    }
    return "\(n)"
  }

  /// A disk's files, and what its `ctl` says of its geometry.
  struct Device: ~Copyable {
    var data: NodeIPC.NodeClient
    var ctl: NodeIPC.NodeClient
    let sectors: UInt64
    let sectorSize: Int
  }

  static func node(_ path: String, in ns: Namespace) throws(DiskFailure) -> NodeIPC.NodeClient {
    do throws(NamespaceError) { return try ns.open(path) } catch {
      throw DiskFailure(text: "can't open \(path): not a disk")
    }
  }

  static func open(_ dir: String, in ns: Namespace) throws(DiskFailure) -> Device {
    var trimmed = Array(dir.utf8)
    while trimmed.count > 1, trimmed.last == 0x2F { trimmed.removeLast() }
    let path = String(decoding: trimmed, as: UTF8.self)
    var ctl = try node(path + "/ctl", in: ns)
    let data = try node(path + "/data", in: ns)
    let text: String
    do throws(NodeIPC.NodeClient.Failure) { text = try ctl.readText() } catch {
      throw DiskFailure(text: "reading \(path)/ctl: \(words(error))")
    }
    for line in text.utf8.split(separator: 0x0A) {
      let w = line.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
      if w.count == 3, NodeIPC.same(w[0], "geometry"), let n = number(w[1]), let s = number(w[2]), s >= 512,
        s <= 65536, n > 0
      {
        return Device(data: data, ctl: ctl, sectors: n, sectorSize: Int(s))
      }
    }
    throw DiskFailure(text: "\(path)/ctl has no geometry")
  }

  /// The disk's table, read through `data`.
  static func table(_ d: inout Device, _ dir: String) throws(DiskFailure) -> GPT.Table {
    let size = UInt64(d.sectorSize)
    let sectorSize = d.sectorSize
    let table = GPT.Table.read(sectorSize: sectorSize, sectors: d.sectors) { sector, count -> [UInt8]? in
      var out: [UInt8] = []
      out.reserveCapacity(count * sectorSize)
      var at = sector * size
      let end = (sector + UInt64(count)) * size
      while at < end {
        let part: [UInt8]
        do throws(NodeIPC.NodeClient.Failure) {
          part = try d.data.read(offset: at, max: UInt32(Swift.min(UInt64(NodeIPC.maxIO), end - at)))
        } catch {
          return nil
        }
        if part.isEmpty { return nil }
        out += part
        at += UInt64(part.count)
      }
      return out
    }
    guard let table else { throw DiskFailure(text: "\(dir) has no GUID partition table, or its checksums are wrong") }
    return table
  }

  /// The listing: the disk's geometry, each partition and each free run.
  static func list(_ t: GPT.Table, _ dir: String, say: (String) -> Void) {
    let size = UInt64(t.sectorSize)
    say("disk \(dir) \(t.sectors) sectors of \(t.sectorSize) bytes")
    for e in t.used { say(line(e, size)) }
    for x in t.free() { say("free \(x.first) \(x.last) \(DiskTool.size(x.sectors * size))") }
  }

  static func line(_ e: GPT.Entry, _ size: UInt64) -> String {
    "part \(e.index + 1) \(GPT.name(ofType: e.type)) \(e.first) \(e.last) \(DiskTool.size(e.sectors * size)) \(e.name)"
  }

  /// Writes the table's changes through `data`, flushes, reads the table
  /// back to see it is what was meant, and has sd read it again.
  static func commit(_ d: inout Device, _ t: GPT.Table, _ dir: String) throws(DiskFailure) {
    let step = NodeIPC.maxIO / d.sectorSize * d.sectorSize
    for w in t.writes() {
      var at = 0
      while at < w.bytes.count {
        let n = Swift.min(step, w.bytes.count - at)
        do throws(NodeIPC.NodeClient.Failure) {
          let wrote = try d.data.write(offset: w.offset + UInt64(at), Array(w.bytes[at..<(at + n)]))
          guard Int(wrote) == n else { throw .remote(.io) }
        } catch {
          throw DiskFailure(text: "writing \(dir)/data: \(words(error)); the table may be half written")
        }
        at += n
      }
    }
    do throws(NodeIPC.NodeClient.Failure) { try d.ctl.writeText("flush") } catch {
      throw DiskFailure(text: "flushing \(dir): \(words(error))")
    }
    // What the disk now holds is the table meant, or nothing was done.
    let back = try table(&d, dir)
    guard GPT.same(back.used, t.used) else { throw DiskFailure(text: "\(dir)'s table reads back other than it was written") }
    do throws(NodeIPC.NodeClient.Failure) { try d.ctl.writeText("reread") } catch {
      if case .remote(.denied) = error {
        throw DiskFailure(text: "table written, but \(dir) can't read it while a partition is open: close them and `echo reread >\(dir)/ctl`")
      }
      throw DiskFailure(text: "\(dir)/ctl reread: \(words(error))")
    }
  }


  /// The change `args` ask for (everything after the disk's name), made in
  /// `t`, and what to say of it.
  static func edit(_ args: ArraySlice<String>, _ t: inout GPT.Table) throws(GPT.Failure) -> String {
    let size = UInt64(t.sectorSize)
    let a = Array(args)
    if NodeIPC.same(a[0], "create"), a.count == 4 {
      guard let type = GPT.type(named: a[2]) else {
        throw GPT.Failure(description: "'\(a[2])' is neither esp, taisce nor a GUID")
      }
      var sectors: UInt64?
      if !NodeIPC.same(a[3], "rest"), !NodeIPC.same(a[3], "*") {
        guard let n = bytes(a[3]), n > 0, n % size == 0 else {
          throw GPT.Failure(description: "a size is a number of bytes, a whole number of \(size)-byte sectors, "
            + "with K, M, G or T; or `rest`")
        }
        sectors = n / size
      }
      let random: [UInt8]
      do throws(Status) { random = try CPRNG.draw(count: 16) } catch {
        throw GPT.Failure(description: "no random numbers for a GUID")
      }
      return line(try t.create(name: a[1], type: type, sectors: sectors, guid: GPT.random(from: random)), size)
    } else if NodeIPC.same(a[0], "delete"), a.count == 2 {
      return "deleted " + line(try t.delete(a[1]), size)
    } else if NodeIPC.same(a[0], "name"), a.count == 3 {
      return line(try t.rename(a[1], to: a[2]), size)
    }
    throw GPT.Failure(description: usage)
  }

  /// Runs one command: `args` are the disk's directory and what to do.
  static func run(_ args: [String], in ns: Namespace, say: (String) -> Void) throws(DiskFailure) {
    guard let dir = args.first else { throw DiskFailure(text: usage) }
    var d = try open(dir, in: ns)
    var t = try table(&d, dir)
    if args.count == 1 || (args.count == 2 && NodeIPC.same(args[1], "list")) { return list(t, dir, say: say) }
    let message: String
    do throws(GPT.Failure) { message = try edit(args.dropFirst(), &t) } catch { throw DiskFailure(text: error.description) }
    try commit(&d, t, dir)
    say(message)
  }
}
