// SPDX-License-Identifier: BSD-3-Clause

// What a program that starts another tells the launcher (manifest(6), proc(4)). Each program the launcher starts, and each one
// those start, is given a handle to call it on (`HandleType.launcher`). `Spawned.start` calls it once for the child, before the
// child runs, with a handle to the child's domain and what was loaded; the answer is a handle of the child's own, which its
// faults become calls on and which the child is given for what it starts itself. A program that has no such handle, or whose
// launcher doesn't take the call, starts its children all the same: they are not listed, and a fault just ends them.

/// Code of a program where it runs: an executable segment of the program or of a library, and the file it is from.
public struct LoadedCode: Sendable {
    public var base: UInt64
    public var size: UInt64
    /// Where the segment starts in the file.
    public var offset: UInt64
    /// The file's path in the boot image, or a volume's, as its bytes: a short String kept in a struct has come out of an array of
    /// them damaged on arm64 (CLAUDE.md, the arm64 pitfall).
    public var path: [UInt8]
    public var name: String { String(decoding: path, as: UTF8.self) }
    public init(base: UInt64, size: UInt64, offset: UInt64, path: [UInt8]) {
        self.base = base; self.size = size; self.offset = offset; self.path = path
    }
    public init(base: UInt64, size: UInt64, offset: UInt64, name: String) {
        self.init(base: base, size: size, offset: offset, path: ProgramCall.bytes(name))
    }
}

/// The call on `HandleType.launcher`: tag `tag`, no words but its two handles, the child's Domain (KILL, INSPECT and GRANT) and a
/// Memory of one page (MAP_READ and GRANT) that says what it is. The reply's tag is 0 and its one word the child's own handle, or
/// another tag and no words: not taken.
public enum ProgramCall {
    public static let tag: UInt64 = 1
    /// What the launcher keeps of the Domain handle: enough to end it, to read its state, its threads' registers and its
    /// memory, and to hear of its end.
    public static let rights = Rights.kill | Rights.inspect
    /// How long a start waits for the launcher to take the call.
    static let patience: Int64 = 2_000_000_000

    /// The page: a u32 of the bytes after it, then text: the program's file on a line, and `BASE SIZE OFFSET FILE` (decimal) for
    /// each of `code`, as many as fit.
    public static func page(_ path: [UInt8], _ code: [LoadedCode]) -> [UInt8] {
        var text = clean(path[...]) + [0x0A]
        for c in code {
            let line = bytes("\(c.base) \(c.size) \(c.offset) ") + clean(c.path[...]) + [0x0A]
            if text.count + line.count > 4092 { break }
            text += line
        }
        let n = UInt32(text.count)
        return [UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8), 0, 0] + text
    }

    /// What `page` said; nil for a page that isn't one. The page is another program's: nothing in it is taken on trust.
    public static func parse(_ page: [UInt8]) -> (name: String, code: [LoadedCode])? {
        guard page.count >= 4 else { return nil }
        let n = Int(page[0]) | Int(page[1]) << 8 | Int(page[2]) << 16 | Int(page[3]) << 24
        guard n >= 1, n <= page.count - 4 else { return nil }
        var name: String? = nil
        var code: [LoadedCode] = []
        for line in page[4..<(4 + n)].split(separator: 0x0A) {
            if name == nil { name = String(decoding: clean(line), as: UTF8.self); continue }
            let words = line.split(separator: 0x20)
            guard words.count == 4, let base = number(words[0]), let size = number(words[1]), let offset = number(words[2]),
                  code.count < 64 else { continue }
            code.append(LoadedCode(base: base, size: size, offset: offset, path: clean(words[3])))
        }
        guard let name, !name.utf8.isEmpty else { return nil }
        return (name, code)
    }

    /// A file's name as one word of at most 255 bytes.
    /// In a loop: on arm64 a short String copied as a collection has come out with garbage for its length (as `LoadedCode.path`).
    public static func bytes(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        for b in text.utf8 { out.append(b) }
        return out
    }
    static func clean(_ name: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        for b in name.prefix(255) { out.append(b <= 0x20 || b == 0x7F ? 0x5F : b) }
        return out
    }

    static func number(_ word: ArraySlice<UInt8>) -> UInt64? {
        guard !word.isEmpty, word.count <= 20 else { return nil }
        var n: UInt64 = 0
        for b in word {
            guard b >= 0x30, b <= 0x39 else { return nil }
            let (tens, over) = n.multipliedReportingOverflow(by: 10)
            let (sum, more) = tens.addingReportingOverflow(UInt64(b - 0x30))
            guard !over, !more else { return nil }
            n = sum
        }
        return n
    }

    nonisolated(unsafe) static var raw: UInt64 = 0
    nonisolated(unsafe) static var asked = false
    nonisolated(unsafe) static var guarding: UInt32 = 0
    /// This program's handle to the launcher, borrowed; 0 if it was given none.
    public static var launcher: UInt64 {
        let word = address(of: &guarding)
        lock(word)
        defer { unlock(word) }
        if !asked {
            asked = true
            raw = Startup.current.take(HandleType.launcher)?.release() ?? 0
        }
        return raw
    }

    /// Tells the launcher of `domain`, which this program made: the child's own handle, or nil if it isn't taken.
    public static func tell(_ domain: UInt64, _ path: [UInt8], _ code: [LoadedCode]) -> Handle? {
        let to = launcher
        guard to != 0, let page = try? Memory.create(pages: 1),
              let at = try? Memory.map(page, length: 4096, Prot.read | Prot.write) else { return nil }
        let bytes = Self.page(path, code)
        var i = 0
        while i < bytes.count { store8(at + UInt64(i), UInt64(bytes[i])); i += 1 }
        try? Memory.unmap(at, length: 4096)
        let copy = sys(Call.capCopy, domain, (rights | Rights.grant).bits)
        guard copy.status == 0 else { return nil }
        let its = Handle(raw: copy.r1)
        guard let read = try? page.duplicate(Rights.mapRead | Rights.grant) else { return nil }
        var m = Message()
        m[0] = its.raw
        m[1] = read.raw
        m.count = 2
        m.handleCount = 2
        let r = sys(Call.ipcCall, to, m.address(), m.wordsArgument, tag, UInt64(Message.capacity),
                    UInt64(Clock.monotonic() + patience))
        _ = consume its
        _ = consume read
        guard r.status == 0 else { return nil }
        m.take(words: r.r2)
        guard r.r1 == 0, m.count == 1, m.handleCount == 1 else {
            var h = m.count - m.handleCount
            while h < m.count { close(raw: m[h]); h += 1 }
            return nil
        }
        return Handle(raw: m[0])
    }
}
