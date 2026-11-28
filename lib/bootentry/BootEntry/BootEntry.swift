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

    /// What a request file asks.
    public enum Request: Equatable {
        /// Make the entry and put it first or last in `BootOrder`.
        case place(Placement)
        /// Change nothing: report `BootOrder` and its entries.
        case list
    }

    /// The request file's ask, or nil if it is malformed.
    ///
    /// The file is ASCII lines: blank lines, `#` comments and exactly one
    /// of `place=first`, `place=last` and `list` (spaces around a line are
    /// ignored).
    public static func parseRequest(_ bytes: RawSpan) -> Request? {
        var request: Request? = nil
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
                guard request == nil else { return nil }
                if matches(bytes, from, to, "place=first") {
                    request = .place(.first)
                } else if matches(bytes, from, to, "place=last") {
                    request = .place(.last)
                } else if matches(bytes, from, to, "list") {
                    request = .list
                } else {
                    return nil
                }
            }
            start = end + 1
        }
        return request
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
