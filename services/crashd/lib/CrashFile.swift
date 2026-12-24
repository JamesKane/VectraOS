// SPDX-License-Identifier: BSD-3-Clause

// crashd's records (D191, crash(6)): the text file a crash leaves in
// /data/crash, whether a user process's or the kernel's. The first line is
// an ndb(6) tuple line (`crash=user pid=... program=...`), so a reader
// that knows nothing else can find the record's kind and cause; sections
// follow, each opened by a `[name]` line. Nothing here touches the kernel:
// crashd gives it the words it read.

import CrashLog

/// One of the process's mappings, as the record lists the loaded objects
/// (D124's linkmap, from the kernel's view of the address space).
public struct CrashObject: Equatable, Sendable {
  public var base: UInt64
  public var size: UInt64
  /// `r`, `w`, `x` as the mapping permits.
  public var permissions: String
  /// Where in the object this mapping starts.
  public var offset: UInt64
  public var name: String

  public init(base: UInt64, size: UInt64, permissions: String, offset: UInt64, name: String) {
    (self.base, self.size, self.permissions, self.offset, self.name) = (base, size, permissions, offset, name)
  }

  // Bytewise: String's == needs Unicode tables, which programs on the device don't carry.
  public static func == (a: CrashObject, b: CrashObject) -> Bool {
    a.base == b.base && a.size == b.size && a.offset == b.offset && a.permissions.utf8.elementsEqual(b.permissions.utf8)
      && a.name.utf8.elementsEqual(b.name.utf8)
  }
}

/// What crashd learned of a user crash.
public struct UserCrash: Sendable {
  public var program: String
  public var pid: UInt64
  public var tid: UInt64
  /// Seconds since the epoch, UTC.
  public var time: Int64
  /// `fatal-page-fault`, `undefined-instruction`, ...
  public var exception: String
  /// The faulting address (a page fault's), else 0.
  public var address: UInt64
  public var pc: UInt64
  public var sp: UInt64
  /// Each thread's registers, by thread koid, as the kernel's general registers name them.
  public var threads: [(tid: UInt64, registers: [(String, UInt64)])]
  /// Return addresses of the faulting thread, innermost first.
  public var backtrace: [UInt64]
  public var objects: [CrashObject]
  /// How many times this crash happened, merged into one record.
  public var count: Int

  public init(program: String, pid: UInt64, tid: UInt64, time: Int64, exception: String, address: UInt64, pc: UInt64,
              sp: UInt64, threads: [(tid: UInt64, registers: [(String, UInt64)])], backtrace: [UInt64],
              objects: [CrashObject], count: Int = 1) {
    (self.program, self.pid, self.tid, self.time, self.exception) = (program, pid, tid, time, exception)
    (self.address, self.pc, self.sp, self.threads, self.backtrace, self.objects, self.count) =
      (address, pc, sp, threads, backtrace, objects, count)
  }

}

public enum CrashFile {
  /// The architecture this code runs on, as CrashLog.Arch names it.
  public static var hostArch: UInt32 {
    #if arch(x86_64)
    CrashLog.Arch.amd64
    #elseif arch(arm64)
    CrashLog.Arch.arm64
    #else
    CrashLog.Arch.rv64
    #endif
  }

  /// Whether an arm64 fault's `syndrome` (ESR_EL1) is an external abort: what was accessed, or the interconnect on the way to it,
  /// refused the access. An SError (class 0x2F) is told after the access, and has no address; a data or instruction abort
  /// whose status is 0x10 to 0x17 is told at it.
  public static func isExternalAbort(syndrome: UInt64) -> Bool {
    let why = syndrome >> 26 & 0x3f, status = syndrome & 0x3f
    if why == 0x2f { return true }
    return (why == 0x20 || why == 0x24) && status >= 0x10 && status <= 0x17
  }

  public static func hex(_ value: UInt64) -> String {
    var digits: [UInt8] = []
    var v = value
    repeat {
      let d = UInt8(truncatingIfNeeded: v & 0xF)
      digits.append(d < 10 ? 48 + d : 87 + d)
      v >>= 4
    } while v != 0
    digits.append(UInt8(ascii: "x"))
    digits.append(UInt8(ascii: "0"))
    return String(decoding: digits.reversed(), as: UTF8.self)
  }

  /// `address` as an offset into the object it is in (and the object's offset into its file), or
  /// unchanged: the same crash of one program has the same one on every run, whatever address
  /// the program was loaded at.
  public static func relative(_ address: UInt64, _ objects: [CrashObject]) -> UInt64 {
    for o in objects where address >= o.base && address - o.base < o.size { return address - o.base + o.offset }
    return address
  }

  /// `name+0xoffset` for the object `address` is in, or just the address.
  public static func locate(_ address: UInt64, _ objects: [CrashObject]) -> String {
    for o in objects where address >= o.base && address - o.base < o.size {
      return o.name + "+" + hex(address - o.base + o.offset)
    }
    return hex(address)
  }

  /// The general registers a thread-state read returns, named for `arch`
  /// (CrashLog.Arch), in the kernel's layout (croi_thread_state_general_regs_t).
  public static func registers(_ words: [UInt64], arch: UInt32) -> [(String, UInt64)] {
    var names: [String]
    switch arch {
    case CrashLog.Arch.amd64:
      names = ["rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp", "r8", "r9", "r10", "r11", "r12", "r13", "r14",
               "r15", "rip", "rflags", "fs_base", "gs_base"]
    case CrashLog.Arch.arm64:
      names = (0..<30).map { "x" + String($0) } + ["lr", "sp", "pc", "cpsr", "tpidr"]
    default:
      names = ["pc", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1", "a0", "a1", "a2", "a3", "a4", "a5", "a6",
               "a7", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11", "t3", "t4", "t5", "t6"]
    }
    var out: [(String, UInt64)] = []
    for i in 0..<min(names.count, words.count) { out.append((names[i], words[i])) }
    return out
  }

  /// Where the frame pointer, stack pointer, program counter and link
  /// register (-1: none) are in a general-registers read (indices into the
  /// words), and where a frame
  /// record keeps the caller's frame and the return address, relative to
  /// the frame pointer (amd64 and arm64 at 0 and 8, rv64 just below).
  public static func anchors(arch: UInt32) -> (fp: Int, sp: Int, pc: Int, link: Int, record: Int64) {
    switch arch {
    case CrashLog.Arch.amd64: return (6, 7, 16, -1, 0)
    case CrashLog.Arch.arm64: return (29, 31, 32, 30, 0)
    default: return (8, 2, 0, 1, -16)
    }
  }

  /// Return addresses from the frame pointer chain, innermost first,
  /// reading memory with `read` (address, byte count) -> bytes. It stops
  /// at a frame pointer that is null, unaligned or not above the last, at a
  /// failed read, and after `limit` frames.
  public static func backtrace(pc: UInt64, fp: UInt64, link: UInt64 = 0, record: Int64, limit: Int = 32,
                               read: (UInt64, Int) -> [UInt8]?) -> [UInt64] {
    var out: [UInt64] = pc != 0 ? [pc] : []
    var frame = fp
    while out.count < limit, frame != 0, frame & 7 == 0 {
      guard let bytes = read(UInt64(bitPattern: Int64(bitPattern: frame) &+ record), 16), bytes.count == 16 else { break }
      var previous: UInt64 = 0
      var ret: UInt64 = 0
      for i in 0..<8 {
        previous |= UInt64(bytes[i]) << UInt64(8 * i)
        ret |= UInt64(bytes[8 + i]) << UInt64(8 * i)
      }
      guard ret != 0 else { break }
      out.append(ret)
      guard previous > frame else { break }
      frame = previous
    }
    // A function that saved no frame record leaves its caller only in the link
    // register: put it second unless the chain already has it there.
    if link != 0, out.count < limit, out.count < 2 || out[1] != link { out.insert(link, at: Swift.min(1, out.count)) }
    return out
  }

  /// A line for notices(4)'s `post`: the title and body in quotes, with what a quote would
  /// break left out, cut to the longest it accepts (80 and 400 bytes).
  public static func noticeLine(title: String, body: String, lamp: String) -> String {
    func clean(_ s: String, _ most: Int) -> String {
      let kept = s.utf8.filter { $0 != 0x22 && $0 != 0x0A && $0 != 0x0D }
      return String(decoding: kept.prefix(most), as: UTF8.self)
    }
    return "title=\"" + clean(title, 80) + "\" body=\"" + clean(body, 400) + "\" lamp=" + lamp + "\n"
  }

  /// The record's text for a user crash.
  public static func render(_ c: UserCrash) -> String {
    var s = "crash=user pid=\(c.pid) tid=\(c.tid) program=\(c.program) time=\(c.time) exception=\(c.exception)"
    s += " address=\(hex(c.address)) pc=\(hex(c.pc)) sp=\(hex(c.sp)) count=\(c.count)\n"
    s += "[registers]\n"
    for t in c.threads {
      s += "thread \(t.tid)" + (t.tid == c.tid ? " (faulted)" : "") + "\n"
      var line = ""
      for (n, v) in t.registers {
        line += (line.isEmpty ? "" : " ") + n + "=" + hex(v)
        if line.utf8.count > 100 {
          s += line + "\n"
          line = ""
        }
      }
      if !line.isEmpty { s += line + "\n" }
    }
    s += "[backtrace]\n"
    for (i, a) in c.backtrace.enumerated() { s += "\(i) \(hex(a)) \(locate(a, c.objects))\n" }
    s += "[objects]\n"
    for o in c.objects {
      s += hex(o.base) + " " + hex(o.size) + " " + o.permissions + " " + hex(o.offset) + " " + o.name + "\n"
    }
    return s
  }

  /// The architecture's name in a record's first line.
  public static func archName(_ arch: UInt32) -> String {
    switch arch {
    case CrashLog.Arch.amd64: "amd64"
    case CrashLog.Arch.arm64: "arm64"
    case CrashLog.Arch.rv64: "rv64"
    default: "unknown"
    }
  }

  /// The text for a kernel panic record, read from the region's bytes; nil
  /// if it isn't one (CrashLog.parse). `time` is when it is published.
  public static func renderPanic(_ bytes: RawSpan, time: Int64) -> (text: String, message: String)? {
    guard let info = CrashLog.parse(bytes) else { return nil }
    func text(_ tag: UInt32) -> String {
      guard let r = CrashLog.section(tag, in: bytes, info) else { return "" }
      return bytes.withUnsafeBytes { unsafe String(decoding: UnsafeRawBufferPointer(rebasing: $0[r]), as: UTF8.self) }
    }
    var raw = Array(text(CrashLog.Tag.message).utf8)
    while raw.last == 10 { raw.removeLast() }
    let message = String(decoding: raw, as: UTF8.self)
    var s = "crash=kernel arch=\(archName(info.arch)) sequence=\(info.sequence) overwritten=\(info.overwritten)"
    s += " cpu=\(info.cpu) uptime_ms=\(info.time / 1_000_000) published=\(time) image=\(hex(info.imageBase))"
    s += " link=\(hex(info.linkBase)) message=\(String(decoding: raw.map { $0 == 32 ? 95 : $0 }, as: UTF8.self))\n"
    s += "[message]\n" + message + "\n"
    let report = text(CrashLog.Tag.report)
    if !report.isEmpty { s += "[registers]\n" + report }
    s += "[backtrace]\n" + text(CrashLog.Tag.backtrace)
    s += "[log]\n" + text(CrashLog.Tag.log)
    return (s, message)
  }
}
