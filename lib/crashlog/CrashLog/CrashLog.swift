// SPDX-License-Identifier: BSD-3-Clause

// The kernel panic record (D191, crashlog(6)): a header and text sections
// in a region of RAM that the loader reserves and the next boot reads. The
// kernel writes it from its panic path, so the writer allocates nothing and
// takes no lock; the reader (the next kernel, crashd, the host tests) checks
// it before believing a byte: a magic, a version, a length that fits, and a
// CRC-32C over everything but the state word.
//
// Layout (little-endian; 128-byte header, then sections):
//   0   u64  magic            "CROICRSH"
//   8   u32  version          1
//   12  u32  state            Fresh (1) written by a panic, Shown (2) the
//                             next kernel printed it; anything else isn't
//                             a record. Not under the CRC.
//   16  u32  length           bytes after the header
//   20  u32  crc              CRC-32C of bytes 16..<20 and 24..<128+length
//   24  u64  sequence         panics this region has held since power-on
//   32  u32  overwritten      records a panic replaced unread
//   36  u32  cpu              the panicking CPU
//   40  u64  time             nanoseconds since boot
//   48  u64  imageBase        where the kernel image ran
//   56  u64  linkBase         where it was linked, to symbolize with
//   64  u32  arch             1 amd64, 2 arm64, 3 rv64
//   68  u32  sectionCount
//   72  ..   reserved, zero
// A section is a u32 tag, a u32 length, the bytes, padded to 8.

public enum CrashLog {
    public static let magic: UInt64 = 0x4853_5243_494F_5243  // "CROICRSH" little-endian
    public static let version: UInt32 = 1
    public static let headerSize = 128

    public enum State {
        public static let fresh: UInt32 = 1
        public static let shown: UInt32 = 2
    }

    /// A section's tag.
    public enum Tag {
        /// The panic's message, text.
        public static let message: UInt32 = 1
        /// The exception report with the registers, text (absent for a panic that wasn't an exception).
        public static let report: UInt32 = 2
        /// Return addresses, one `0x...` a line, innermost first.
        public static let backtrace: UInt32 = 3
        /// The debuglog's last lines, as the console prints them.
        public static let log: UInt32 = 4
    }

    public enum Arch {
        public static let amd64: UInt32 = 1
        public static let arm64: UInt32 = 2
        public static let rv64: UInt32 = 3
    }

    // Header offsets.
    static let oState = 12, oLength = 16, oCRC = 20, oSequence = 24, oOverwritten = 32, oCPU = 36
    static let oTime = 40, oImageBase = 48, oLinkBase = 56, oArch = 64, oCount = 68

    /// CRC-32C (Castagnoli, reflected 0x82F63B78), without a table: a panic
    /// path has no allocation, and the record is small.
    public static func crc32c(_ crc: UInt32, _ bytes: RawSpan, _ range: Range<Int>) -> UInt32 {
        var c = crc
        for i in range {
            c ^= UInt32(bytes.load(fromByteOffset: i, as: UInt8.self))
            for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0x82F6_3B78 : c >> 1 }
        }
        return c
    }

    /// What a header says.
    public struct Info: Equatable {
        public var state: UInt32
        public var length: Int
        public var sequence: UInt64
        public var overwritten: UInt32
        public var cpu: UInt32
        public var time: UInt64
        public var imageBase: UInt64
        public var linkBase: UInt64
        public var arch: UInt32
        public var sections: Int
    }

    /// The checksum of the record in `bytes`, as it should be stored.
    static func checksum(_ bytes: RawSpan, length: Int) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        c = crc32c(c, bytes, oLength..<oCRC)
        c = crc32c(c, bytes, (oCRC + 4)..<(headerSize + length))
        return c ^ 0xFFFF_FFFF
    }

    /// Reads a record from `bytes`: nil unless it is whole and its checksum
    /// holds. Nothing in it is believed before that.
    public static func parse(_ bytes: RawSpan) -> Info? {
        guard bytes.byteCount >= headerSize,
              bytes.load(fromByteOffset: 0, as: UInt64.self) == magic,
              bytes.load(fromByteOffset: 8, as: UInt32.self) == version
        else { return nil }
        let state = bytes.load(fromByteOffset: oState, as: UInt32.self)
        let length = Int(bytes.load(fromByteOffset: oLength, as: UInt32.self))
        guard state == State.fresh || state == State.shown, length <= bytes.byteCount - headerSize,
              checksum(bytes, length: length) == bytes.load(fromByteOffset: oCRC, as: UInt32.self)
        else { return nil }
        return Info(
            state: state, length: length, sequence: bytes.load(fromByteOffset: oSequence, as: UInt64.self),
            overwritten: bytes.load(fromByteOffset: oOverwritten, as: UInt32.self),
            cpu: bytes.load(fromByteOffset: oCPU, as: UInt32.self),
            time: bytes.load(fromByteOffset: oTime, as: UInt64.self),
            imageBase: bytes.load(fromByteOffset: oImageBase, as: UInt64.self),
            linkBase: bytes.load(fromByteOffset: oLinkBase, as: UInt64.self),
            arch: bytes.load(fromByteOffset: oArch, as: UInt32.self),
            sections: Int(bytes.load(fromByteOffset: oCount, as: UInt32.self)))
    }

    /// Where the section with `tag` is, as offsets into `bytes`, in a
    /// record `parse` accepted; nil if there is none.
    public static func section(_ tag: UInt32, in bytes: RawSpan, _ info: Info) -> Range<Int>? {
        var at = headerSize
        let end = headerSize + info.length
        while at + 8 <= end {
            let found = bytes.load(fromByteOffset: at, as: UInt32.self)
            let size = Int(bytes.load(fromByteOffset: at + 4, as: UInt32.self))
            guard at + 8 + size <= end else { return nil }
            if found == tag { return (at + 8)..<(at + 8 + size) }
            at += 8 + ((size + 7) & ~7)
        }
        return nil
    }

    /// Marks the record at `base` shown: the one word the checksum leaves out.
    @unsafe public static func markShown(_ base: UnsafeMutableRawPointer) {
        unsafe base.storeBytes(of: State.shown, toByteOffset: oState, as: UInt32.self)
    }

    /// Clears the record at `base`: its magic and state go, so nothing reads it again.
    @unsafe public static func clear(_ base: UnsafeMutableRawPointer) {
        unsafe base.storeBytes(of: 0, toByteOffset: 0, as: UInt64.self)
        unsafe base.storeBytes(of: 0, toByteOffset: oState, as: UInt32.self)
    }
}

/// Writes one record into a region a section at a time: `begin` a section,
/// `append` its bytes, then `finish`. Until `finish` stores the checksum
/// the magic is 0, so a panic that dies half way leaves nothing to believe.
@safe public struct CrashLogWriter {
    let base: UnsafeMutableRawPointer
    let capacity: Int
    /// Bytes after the header, section heads and padding included.
    var used = 0
    var sections: UInt32 = 0
    /// The open section: where its head is (an offset after the header), or -1.
    var open = -1
    /// Bytes dropped for want of room.
    public private(set) var dropped = 0

    /// Starts a record in the `capacity` bytes at `base`; `previous` is the
    /// record already there, if it parsed.
    @unsafe public init(base: UnsafeMutableRawPointer, capacity: Int, previous: CrashLog.Info?, cpu: UInt32,
                        time: UInt64, imageBase: UInt64, linkBase: UInt64, arch: UInt32) {
        unsafe self.base = base
        self.capacity = capacity
        guard capacity >= CrashLog.headerSize else { return }
        for i in stride(from: 0, to: CrashLog.headerSize, by: 8) { unsafe base.storeBytes(of: 0, toByteOffset: i, as: UInt64.self) }
        unsafe base.storeBytes(of: CrashLog.version, toByteOffset: 8, as: UInt32.self)
        unsafe base.storeBytes(of: previous.map { $0.sequence + 1 } ?? 1, toByteOffset: CrashLog.oSequence, as: UInt64.self)
        let lost = previous.map { $0.overwritten + ($0.state == CrashLog.State.fresh ? 1 : 0) } ?? 0
        unsafe base.storeBytes(of: lost, toByteOffset: CrashLog.oOverwritten, as: UInt32.self)
        unsafe base.storeBytes(of: cpu, toByteOffset: CrashLog.oCPU, as: UInt32.self)
        unsafe base.storeBytes(of: time, toByteOffset: CrashLog.oTime, as: UInt64.self)
        unsafe base.storeBytes(of: imageBase, toByteOffset: CrashLog.oImageBase, as: UInt64.self)
        unsafe base.storeBytes(of: linkBase, toByteOffset: CrashLog.oLinkBase, as: UInt64.self)
        unsafe base.storeBytes(of: arch, toByteOffset: CrashLog.oArch, as: UInt32.self)
    }

    var room: Int { capacity - CrashLog.headerSize }

    /// Starts section `tag`, closing the one open.
    public mutating func begin(_ tag: UInt32) {
        close()
        guard used + 8 <= room else { return }
        let at = CrashLog.headerSize + used
        unsafe base.storeBytes(of: tag, toByteOffset: at, as: UInt32.self)
        unsafe base.storeBytes(of: 0, toByteOffset: at + 4, as: UInt32.self)
        open = used
        used += 8
        sections += 1
    }

    /// Adds a byte to the open section; one that doesn't fit is counted in `dropped`.
    public mutating func append(_ byte: UInt8) {
        guard open >= 0 else { return }
        guard used < room else {
            dropped += 1
            return
        }
        unsafe base.storeBytes(of: byte, toByteOffset: CrashLog.headerSize + used, as: UInt8.self)
        used += 1
        unsafe base.storeBytes(of: UInt32(used - open - 8), toByteOffset: CrashLog.headerSize + open + 4, as: UInt32.self)
    }

    /// Closes the open section, padding to 8.
    mutating func close() {
        guard open >= 0 else { return }
        open = -1
        while used & 7 != 0, used < room {
            unsafe base.storeBytes(of: 0, toByteOffset: CrashLog.headerSize + used, as: UInt8.self)
            used += 1
        }
    }

    /// Seals the record: length, count and checksum, then the magic and the
    /// `fresh` state last. Returns what was written.
    public mutating func finish() {
        close()
        guard capacity >= CrashLog.headerSize else { return }
        unsafe base.storeBytes(of: UInt32(used), toByteOffset: CrashLog.oLength, as: UInt32.self)
        unsafe base.storeBytes(of: sections, toByteOffset: CrashLog.oCount, as: UInt32.self)
        let crc = unsafe CrashLog.checksum(RawSpan(_unsafeStart: base, byteCount: CrashLog.headerSize + used), length: used)
        unsafe base.storeBytes(of: crc, toByteOffset: CrashLog.oCRC, as: UInt32.self)
        unsafe base.storeBytes(of: CrashLog.State.fresh, toByteOffset: CrashLog.oState, as: UInt32.self)
        unsafe base.storeBytes(of: CrashLog.magic, toByteOffset: 0, as: UInt64.self)
    }
}
