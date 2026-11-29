/// The loader's boot entry (D187), as bytes: the request file that asks
/// for it, the device path of the loader's own file, the `EFI_LOAD_OPTION`
/// that names it and the `BootOrder` it joins (UEFI 2.10, 3.1.3 and 10).
/// Every function reads and writes buffers the caller owns and allocates
/// nothing, for the loader, which has no heap. The loader's `BootEntry.swift`
/// does the firmware calls around them.
public enum BootEntry {
    /// Where the entry goes in `BootOrder`.
    public enum Placement: Equatable {
        /// The default: an installed system's.
        case first
        /// After every other: another system stays the default.
        case last
    }

    /// The longest file name a target has, in ASCII characters.
    public static let targetPathCapacity = 160

    /// A file on another partition than the loader's own (D192): the
    /// partition's unique GUID, as the GPT and `EFI_DEVICE_PATH` hold it
    /// (the first three fields little-endian), and the file's path in it.
    public struct Target: Equatable {
        public var guid = InlineArray<16, UInt8>(repeating: 0)
        public var path = InlineArray<160, UInt8>(repeating: 0)
        public var pathCount = 0

        public init() {}

        public static func == (a: Target, b: Target) -> Bool {
            guard a.pathCount == b.pathCount else { return false }
            for i in 0..<16 where a.guid[i] != b.guid[i] { return false }
            for i in 0..<a.pathCount where a.path[i] != b.path[i] { return false }
            return true
        }
    }

    /// What a request file asks.
    public struct Request: Equatable {
        public enum Kind: Equatable {
            /// Make the entry and put it first or last in `BootOrder`.
            case place(Placement)
            /// Change nothing: report `BootOrder` and its entries.
            case list
        }

        public var kind: Kind
        /// The entry's file is this one, not the loader's own (`place=` only).
        public var target: Target?
        /// Make the entry the next boot's, and reset at once (`place=` only).
        public var next: Bool

        public init(_ kind: Kind, target: Target? = nil, next: Bool = false) {
            self.kind = kind
            self.target = target
            self.next = next
        }
    }

    /// The request file's ask, or nil if it is malformed.
    ///
    /// The file is ASCII lines (spaces around a line are ignored): blank
    /// lines, `#` comments, exactly one of `place=first`, `place=last` and
    /// `list`, and with a `place=` line, at most one `target=GUID:\PATH` and
    /// at most one `next`.
    public static func parseRequest(_ bytes: RawSpan) -> Request? {
        var kind: Request.Kind? = nil
        var target: Target? = nil
        var next = false
        var start = 0
        let count = bytes.byteCount
        while start <= count {
            var end = start
            while end < count, u8(bytes, end) != 0x0A { end += 1 }
            // The line is [from, to) with spaces, tabs and CR trimmed.
            var from = start, to = end
            while from < to, isBlank(u8(bytes, from)) { from += 1 }
            while to > from, isBlank(u8(bytes, to - 1)) { to -= 1 }
            if from < to, u8(bytes, from) != UInt8(ascii: "#") {
                if matches(bytes, from, to, "place=first") || matches(bytes, from, to, "place=last") {
                    guard kind == nil else { return nil }
                    kind = .place(matches(bytes, from, to, "place=first") ? .first : .last)
                } else if matches(bytes, from, to, "list") {
                    guard kind == nil else { return nil }
                    kind = .list
                } else if matches(bytes, from, to, "next") {
                    guard !next else { return nil }
                    next = true
                } else if hasPrefix(bytes, from, to, "target=") {
                    guard target == nil, let parsed = parseTarget(bytes, from + 7, to) else { return nil }
                    target = parsed
                } else {
                    return nil
                }
            }
            start = end + 1
        }
        guard let kind else { return nil }
        if kind == .list, target != nil || next { return nil }
        return Request(kind, target: target, next: next)
    }

    /// `GUID:\PATH` in [from, to): 36 characters of GUID in the text form
    /// (8-4-4-4-12 hex digits), a colon, and a path of 2 to
    /// `targetPathCapacity` printable ASCII characters that starts with a
    /// backslash and has no `/`.
    static func parseTarget(_ bytes: RawSpan, _ from: Int, _ to: Int) -> Target? {
        guard to - from >= 36 + 1 + 2, to - from <= 37 + targetPathCapacity, u8(bytes, from + 36) == UInt8(ascii: ":")
        else { return nil }
        var result = Target()
        guard let guid = parseGUID(bytes, from, from + 36) else { return nil }
        result.guid = guid
        let pathFrom = from + 37
        guard u8(bytes, pathFrom) == UInt8(ascii: "\\") else { return nil }
        for i in pathFrom..<to {
            let c = u8(bytes, i)
            guard c >= 0x20, c < 0x7F, c != UInt8(ascii: "/") else { return nil }
            result.path[i - pathFrom] = c
        }
        result.pathCount = to - pathFrom
        return result
    }

    /// The 16 bytes of the GUID written as text in [from, to), as the GPT
    /// stores it: the first three fields little-endian. Nil unless it is
    /// exactly 8-4-4-4-12 hex digits.
    public static func parseGUID(_ bytes: RawSpan, _ from: Int, _ to: Int) -> InlineArray<16, UInt8>? {
        guard to - from == 36 else { return nil }
        var digits = InlineArray<32, UInt8>(repeating: 0)
        var n = 0
        for i in 0..<36 {
            let c = u8(bytes, from + i)
            if i == 8 || i == 13 || i == 18 || i == 23 {
                guard c == UInt8(ascii: "-") else { return nil }
                continue
            }
            switch c {
            case 0x30...0x39: digits[n] = c - 0x30
            case 0x41...0x46: digits[n] = c - 0x41 + 10
            case 0x61...0x66: digits[n] = c - 0x61 + 10
            default: return nil
            }
            n += 1
        }
        var text = InlineArray<16, UInt8>(repeating: 0)
        for i in 0..<16 { text[i] = digits[2 * i] << 4 | digits[2 * i + 1] }
        // Text order is the big-endian reading of the first three fields.
        var out = InlineArray<16, UInt8>(repeating: 0)
        out[0] = text[3]; out[1] = text[2]; out[2] = text[1]; out[3] = text[0]
        out[4] = text[5]; out[5] = text[4]
        out[6] = text[7]; out[7] = text[6]
        for i in 8..<16 { out[i] = text[i] }
        return out
    }

    /// The unique GUID of the partition `path` names, when `path` is a
    /// partition's device path: its last node before the end is a hard
    /// drive node (type 4, subtype 1) of a GPT partition (format 2,
    /// signature type 2). Nil for the whole disk's path, an MBR partition's
    /// or a malformed one.
    public static func partitionGUID(ofPath path: RawSpan) -> InlineArray<16, UInt8>? {
        guard devicePathLength(path) != nil else { return nil }
        var offset = 0
        var lastType: UInt8 = 0, lastSubtype: UInt8 = 0, lastAt = 0, lastLength = 0
        while true {
            let type = u8(path, offset), subtype = u8(path, offset + 1)
            let length = Int(readU16(path, offset + 2))
            if type == 0x7F && subtype == 0xFF { break }
            lastType = type; lastSubtype = subtype; lastAt = offset; lastLength = length
            offset += length
        }
        guard lastType == 4, lastSubtype == 1, lastLength == 42, u8(path, lastAt + 40) == 2, u8(path, lastAt + 41) == 2
        else { return nil }
        var guid = InlineArray<16, UInt8>(repeating: 0)
        for i in 0..<16 { guid[i] = u8(path, lastAt + 24 + i) }
        return guid
    }

    /// The device path of `target`'s file: `partition` (a partition's device
    /// path, its end node dropped) followed by one file path node with the
    /// target's path, and the end node. Writes it to `out` and returns its
    /// length; nil if `partition` is no device path or `out` is too small.
    public static func targetPath(partition: RawSpan, target: Target, into out: inout MutableRawSpan) -> Int? {
        guard let partitionLength = devicePathLength(partition), partitionLength > 4 else { return nil }
        let head = partitionLength - 4
        let nodeLength = 4 + 2 * (target.pathCount + 1)
        let total = head + nodeLength + 4
        guard total <= out.byteCount, nodeLength <= Int(UInt16.max) else { return nil }
        copy(from: partition, to: &out, at: 0, count: head)
        out.storeBytes(of: 4, toByteOffset: head, as: UInt8.self)
        out.storeBytes(of: 4, toByteOffset: head + 1, as: UInt8.self)
        out.storeBytes(of: UInt16(nodeLength).littleEndian, toByteOffset: head + 2, as: UInt16.self)
        for i in 0..<target.pathCount {
            out.storeBytes(of: UInt16(target.path[i]).littleEndian, toByteOffset: head + 4 + 2 * i, as: UInt16.self)
        }
        out.storeBytes(of: 0, toByteOffset: head + nodeLength - 2, as: UInt16.self)
        out.storeBytes(of: 0x7F, toByteOffset: head + nodeLength, as: UInt8.self)
        out.storeBytes(of: 0xFF, toByteOffset: head + nodeLength + 1, as: UInt8.self)
        out.storeBytes(of: 4, toByteOffset: head + nodeLength + 2, as: UInt8.self)
        out.storeBytes(of: 0, toByteOffset: head + nodeLength + 3, as: UInt8.self)
        return total
    }

    private static func hasPrefix(_ bytes: RawSpan, _ from: Int, _ to: Int, _ text: StaticString) -> Bool {
        guard to - from >= text.utf8CodeUnitCount else { return false }
        return text.withUTF8Buffer { utf8 in
            for i in 0..<utf8.count {
                let expected = unsafe utf8[i]
                if u8(bytes, from + i) != expected { return false }
            }
            return true
        }
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0D }

    private static func matches(_ bytes: RawSpan, _ from: Int, _ to: Int, _ text: StaticString) -> Bool {
        guard to - from == text.utf8CodeUnitCount else { return false }
        return text.withUTF8Buffer { utf8 in
            for i in 0..<utf8.count {
                let expected = unsafe utf8[i]
                if u8(bytes, from + i) != expected { return false }
            }
            return true
        }
    }

    // MARK: Device paths

    /// The length of the device path at the start of `path`, its end node
    /// (type 0x7F, subtype 0xFF) included; nil if a node is shorter than its
    /// header or runs past `path`, or no end node comes.
    public static func devicePathLength(_ path: RawSpan) -> Int? {
        var offset = 0
        while offset + 4 <= path.byteCount {
            let type = u8(path, offset)
            let subtype = u8(path, offset + 1)
            let length = Int(readU16(path, offset + 2))
            guard length >= 4, offset + length <= path.byteCount else { return nil }
            offset += length
            if type == 0x7F && subtype == 0xFF { return offset }
        }
        return nil
    }

    /// The device path of the loader's own file: `device` is its device
    /// handle's path (the partition; empty if it has none), `file` the loaded image's `FilePath`.
    /// Firmware that starts an image from a boot option gives a `FilePath`
    /// that is the whole path; one that makes up a path for a file it found
    /// (a removable medium's fallback) may give the file's node alone, to
    /// follow `device`. Writes the path, one end node, to `out` and returns
    /// its length, or nil if either path is malformed or `out` is too small.
    public static func ownPath(
        device: RawSpan, file: RawSpan, into out: inout MutableRawSpan
    ) -> Int? {
        guard let fileLength = devicePathLength(file), fileLength > 4 else { return nil }
        var length = 0
        // MEDIA_FILEPATH_DP: type 4, subtype 4.
        let fileNodeOnly = u8(file, 0) == 4
            && u8(file, 1) == 4
        if fileNodeOnly {
            guard let deviceLength = devicePathLength(device), deviceLength > 4 else { return nil }
            length = deviceLength - 4  // without its end node
            guard length + fileLength <= out.byteCount else { return nil }
            copy(from: device, to: &out, at: 0, count: length)
        }
        guard length + fileLength <= out.byteCount else { return nil }
        copy(from: file, to: &out, at: length, count: fileLength)
        return length + fileLength
    }

    private static func copy(from source: RawSpan, to out: inout MutableRawSpan, at offset: Int, count: Int) {
        for i in 0..<count {
            out.storeBytes(of: u8(source, i), toByteOffset: offset + i, as: UInt8.self)
        }
    }

    // MARK: EFI_LOAD_OPTION

    /// LOAD_OPTION_ACTIVE.
    public static let loadOptionActive: UInt32 = 1

    /// Writes the `EFI_LOAD_OPTION` for `description` (ASCII) and the file
    /// path list `filePath` to `out`: active, no optional data. Returns its
    /// size, or nil if `filePath` is no device path or `out` is too small.
    public static func loadOption(
        description: StaticString, filePath: RawSpan, into out: inout MutableRawSpan
    ) -> Int? {
        guard let pathLength = devicePathLength(filePath), pathLength <= Int(UInt16.max) else { return nil }
        let descriptionBytes = (description.utf8CodeUnitCount + 1) * 2
        let size = 6 + descriptionBytes + pathLength
        guard size <= out.byteCount else { return nil }
        out.storeBytes(of: loadOptionActive.littleEndian, toByteOffset: 0, as: UInt32.self)
        out.storeBytes(of: UInt16(pathLength).littleEndian, toByteOffset: 4, as: UInt16.self)
        description.withUTF8Buffer { utf8 in
            for i in 0..<utf8.count {
                out.storeBytes(of: UInt16(unsafe utf8[i]).littleEndian, toByteOffset: 6 + 2 * i, as: UInt16.self)
            }
        }
        out.storeBytes(of: 0, toByteOffset: 6 + descriptionBytes - 2, as: UInt16.self)
        copy(from: filePath, to: &out, at: 6 + descriptionBytes, count: pathLength)
        return size
    }

    /// The file path list of the `EFI_LOAD_OPTION` in `option`, as the
    /// range of its bytes; nil if the option is too short or its description
    /// or list runs past it.
    public static func filePathList(ofLoadOption option: RawSpan) -> Range<Int>? {
        guard option.byteCount >= 6 else { return nil }
        let listLength = Int(readU16(option, 4))
        var offset = 6
        while true {  // the description: UCS-2 to its NUL
            guard offset + 2 <= option.byteCount else { return nil }
            let unit = readU16(option, offset)
            offset += 2
            if unit == 0 { break }
        }
        guard listLength <= option.byteCount - offset else { return nil }
        return offset..<(offset + listLength)
    }

    /// The option's attributes (bit 0: active); nil if `option` is shorter
    /// than its header.
    public static func attributes(ofLoadOption option: RawSpan) -> UInt32? {
        guard option.byteCount >= 6 else { return nil }
        return UInt32(littleEndian: unsafe option.unsafeLoadUnaligned(fromByteOffset: 0, as: UInt32.self))
    }

    /// The bytes of the option's description, UCS-2 without its NUL; nil
    /// as `filePathList(ofLoadOption:)` is.
    public static func description(ofLoadOption option: RawSpan) -> Range<Int>? {
        guard filePathList(ofLoadOption: option) != nil else { return nil }
        var offset = 6
        while readU16(option, offset) != 0 { offset += 2 }
        return 6..<offset
    }

    /// The bytes of the name in the last file path node (type 4, subtype 4)
    /// of the device path `path`, UCS-2 without its NUL; nil if there is
    /// none or `path` is malformed.
    public static func lastFileName(inPath path: RawSpan) -> Range<Int>? {
        guard let length = devicePathLength(path) else { return nil }
        var offset = 0
        var found: Range<Int>? = nil
        while offset + 4 <= length {
            let size = Int(readU16(path, offset + 2))
            if u8(path, offset) == 4 && u8(path, offset + 1) == 4 {
                var nameEnd = offset + 4
                while nameEnd + 2 <= offset + size, readU16(path, nameEnd) != 0 { nameEnd += 2 }
                found = (offset + 4)..<nameEnd
            }
            offset += size
        }
        return found
    }

    /// Whether `option`'s file path list is the same bytes as `filePath`.
    public static func loadOption(_ option: RawSpan, hasFilePath filePath: RawSpan) -> Bool {
        guard let range = filePathList(ofLoadOption: option), range.count == filePath.byteCount else { return false }
        for i in 0..<range.count
        where u8(option, range.lowerBound + i)
            != u8(filePath, i) {
            return false
        }
        return true
    }

    /// Whether `option` and `other` are the same bytes.
    public static func same(_ option: RawSpan, _ other: RawSpan) -> Bool {
        guard option.byteCount == other.byteCount else { return false }
        for i in 0..<option.byteCount
        where u8(option, i) != u8(other, i) {
            return false
        }
        return true
    }

    // MARK: Variable names

    /// `Boot` and four uppercase hex digits of `number`, then a NUL, as
    /// UCS-2: the name of the option's variable.
    public static func variableName(_ number: UInt16) -> InlineArray<9, UInt16> {
        var name = InlineArray<9, UInt16>(repeating: 0)
        name[0] = 0x42; name[1] = 0x6F; name[2] = 0x6F; name[3] = 0x74  // "Boot"
        for i in 0..<4 {
            let digit = (number >> UInt16(12 - 4 * i)) & 0xF
            name[4 + i] = digit < 10 ? 0x30 + digit : 0x41 + digit - 10
        }
        return name
    }

    static func u8(_ bytes: RawSpan, _ offset: Int) -> UInt8 {
        unsafe bytes.unsafeLoad(fromByteOffset: offset, as: UInt8.self)
    }

    static func readU16(_ bytes: RawSpan, _ offset: Int) -> UInt16 {
        UInt16(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }
}

/// The `BootOrder` variable: option numbers, the first the one firmware
/// tries first. A fixed capacity, because the loader has no heap.
public struct BootOrder {
    /// The most numbers it holds.
    public static let capacity = 128

    public private(set) var numbers = InlineArray<128, UInt16>(repeating: 0)
    public private(set) var count = 0

    public init() {}

    /// The numbers in the variable's `bytes`; nil if its size is odd or it
    /// holds more than `capacity`.
    public init?(bytes: RawSpan) {
        guard bytes.byteCount % 2 == 0, bytes.byteCount / 2 <= Self.capacity else { return nil }
        for i in 0..<bytes.byteCount / 2 { numbers[i] = BootEntry.readU16(bytes, 2 * i) }
        count = bytes.byteCount / 2
    }

    public func contains(_ number: UInt16) -> Bool { position(of: number) != nil }

    /// Where `number` is, or nil.
    public func position(of number: UInt16) -> Int? {
        for i in 0..<count where numbers[i] == number { return i }
        return nil
    }

    /// Puts `number` first or last, removing it from where it was; every
    /// other number keeps its order. Returns whether the order changed, nil
    /// if `number` is new and the order is full.
    public mutating func place(_ number: UInt16, _ placement: BootEntry.Placement) -> Bool? {
        let old = position(of: number)
        if old == nil && count == Self.capacity { return nil }
        if let old {
            if (placement == .first && old == 0) || (placement == .last && old == count - 1) { return false }
            for i in old..<count - 1 { numbers[i] = numbers[i + 1] }
            count -= 1
        }
        switch placement {
        case .first:
            var i = count
            while i > 0 { numbers[i] = numbers[i - 1]; i -= 1 }
            numbers[0] = number
        case .last:
            numbers[count] = number
        }
        count += 1
        return true
    }

    /// The variable's bytes: little-endian numbers. Returns their size, or
    /// nil if `out` is too small.
    public func write(into out: inout MutableRawSpan) -> Int? {
        guard count * 2 <= out.byteCount else { return nil }
        for i in 0..<count { out.storeBytes(of: numbers[i].littleEndian, toByteOffset: 2 * i, as: UInt16.self) }
        return count * 2
    }
}
