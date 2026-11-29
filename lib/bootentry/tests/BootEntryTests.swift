// SPDX-License-Identifier: BSD-3-Clause

// The loader's boot entry (D187): the request file, the device path of the
// loader's own file, the EFI_LOAD_OPTION built from it and BootOrder's
// edits, as bytes.

import BootEntry
import Testing

private func request(_ text: String) -> BootEntry.Request? {
    let raw = Array(text.utf8)
    return BootEntry.parseRequest(raw.span.bytes)
}

/// A request that asks no target and no `next`: what it asks to do.
private func placement(_ text: String) -> BootEntry.Request.Kind? {
    guard let r = request(text), r.target == nil, !r.next else { return nil }
    return r.kind
}

private func parse(_ raw: [UInt8]) -> BootEntry.Request? { BootEntry.parseRequest(raw.span.bytes) }

private let installedGUID = "2c2d6ae0-1f3b-4a4e-9c0d-0123456789ab"
/// The same GUID as the GPT and device paths hold it.
private let installedBytes: [UInt8] = [0xE0, 0x6A, 0x2D, 0x2C, 0x3B, 0x1F, 0x4E, 0x4A, 0x9C, 0x0D, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB]

/// A device path node.
private func node(_ type: UInt8, _ subtype: UInt8, _ body: [UInt8]) -> [UInt8] {
    let length = UInt16(4 + body.count)
    return [type, subtype, UInt8(length & 0xFF), UInt8(length >> 8)] + body
}

private let end = node(0x7F, 0xFF, [])

/// A file path node's UCS-2 name.
private func fileNode(_ name: String) -> [UInt8] {
    node(4, 4, name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } + [0, 0])
}

/// A PCI node and a hard drive node, as the partition's device path.
private let partition: [UInt8] =
    node(1, 1, [0x00, 0x04]) + node(4, 1, [UInt8](repeating: 0x5A, count: 38)) + end
private let fullFile: [UInt8] = Array(partition.dropLast(4)) + fileNode("\\EFI\\BOOT\\BOOTAA64.EFI") + end

/// Runs `body` on a buffer of `capacity` bytes (0xEE-filled); returns the
/// first `size` bytes it reports written, or nil.
private func written(_ capacity: Int, _ body: (inout MutableRawSpan) -> Int?) -> [UInt8]? {
    var out = [UInt8](repeating: 0xEE, count: capacity)
    let size: Int? = out.withUnsafeMutableBytes { buffer in
        var span = MutableRawSpan(_unsafeBytes: buffer)
        return body(&span)
    }
    guard let size else { return nil }
    return Array(out[0..<size])
}

private func ownPath(device: [UInt8]?, file: [UInt8], capacity: Int = 256) -> [UInt8]? {
    written(capacity) { span in
        let device = device ?? []
        return BootEntry.ownPath(device: device.span.bytes, file: file.span.bytes, into: &span)
    }
}

private func loadOption(_ path: [UInt8], capacity: Int = 256) -> [UInt8]? {
    written(capacity) { span in
        BootEntry.loadOption(description: "VectraOS", filePath: path.span.bytes, into: &span)
    }
}

private func pathLength(_ path: [UInt8]) -> Int? { BootEntry.devicePathLength(path.span.bytes) }

private func listRange(_ option: [UInt8]) -> Range<Int>? { BootEntry.filePathList(ofLoadOption: option.span.bytes) }

private func has(_ option: [UInt8], path: [UInt8]) -> Bool {
    BootEntry.loadOption(option.span.bytes, hasFilePath: path.span.bytes)
}

private func descriptionRange(_ option: [UInt8]) -> Range<Int>? { BootEntry.description(ofLoadOption: option.span.bytes) }

private func fileName(_ path: [UInt8]) -> Range<Int>? { BootEntry.lastFileName(inPath: path.span.bytes) }

private func same(_ a: [UInt8], _ b: [UInt8]) -> Bool { BootEntry.same(a.span.bytes, b.span.bytes) }

private func order(_ numbers: [UInt16]) -> BootOrder {
    let raw = numbers.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    return orderFrom(raw)!
}

private func orderFrom(_ raw: [UInt8]) -> BootOrder? { BootOrder(bytes: raw.span.bytes) }

private func list(_ order: BootOrder) -> [UInt16] { (0..<order.count).map { order.numbers[$0] } }

private func name(_ number: UInt16) -> [UInt16] {
    let n = BootEntry.variableName(number)
    return (0..<9).map { n[$0] }
}

private func write(_ order: BootOrder, capacity: Int) -> [UInt8]? {
    written(capacity) { span in order.write(into: &span) }
}

@Suite("the request file")
struct RequestTests {
    @Test func placements() {
        #expect(placement("place=first\n") == .place(.first))
        #expect(placement("place=last\n") == .place(.last))
        #expect(placement("place=last") == .place(.last))
        #expect(placement("list\n") == .list)
        #expect(placement(" list \r\n") == .list)
        #expect(placement("# the installer's\r\n\r\n  place=first \r\n") == .place(.first))
    }

    @Test func malformed() {
        #expect(placement("") == nil)
        #expect(placement("\n\n") == nil)
        #expect(placement("place=middle\n") == nil)
        #expect(placement("place=first\nplace=last\n") == nil)
        #expect(placement("place=first extra\n") == nil)
        #expect(placement("Place=first\n") == nil)
        #expect(placement("first\n") == nil)
        #expect(placement("place=firs\n") == nil)
        #expect(placement("place=first\nsomething=else\n") == nil)
        #expect(placement("list\nplace=last\n") == nil)
        #expect(placement("lists\n") == nil)
        #expect(parse([0xFF, 0x00, 0x80]) == nil)
    }

    @Test func targets() throws {
        let r = try #require(request("place=last\ntarget=\(installedGUID):\\EFI\\vectra\\BOOTAA64.EFI\nnext\n"))
        #expect(r.kind == .place(.last))
        #expect(r.next)
        let t = try #require(r.target)
        #expect(Array((0..<16).map { t.guid[$0] }) == installedBytes)
        #expect(Array((0..<t.pathCount).map { t.path[$0] }) == Array("\\EFI\\vectra\\BOOTAA64.EFI".utf8))
        // A target alone, or next alone, with a place.
        #expect(request("place=first\nnext\n")?.next == true)
        #expect(request("place=first\nnext\n")?.target == nil)
        #expect(request("target=\(installedGUID):\\a\nplace=first")?.target?.pathCount == 2)
        // A GUID in capitals is the same.
        let up = try #require(request("place=first\ntarget=\(installedGUID.uppercased()):\\a")?.target)
        #expect(Array((0..<16).map { up.guid[$0] }) == installedBytes)
    }

    @Test func malformedTargets() {
        let g = installedGUID
        #expect(request("place=first\ntarget=\(g)\\a") == nil)  // no colon
        #expect(request("place=first\ntarget=\(g):a") == nil)  // no backslash
        #expect(request("place=first\ntarget=\(g):\\") == nil)  // a file is named
        #expect(request("place=first\ntarget=\(g):") == nil)
        #expect(request("place=first\ntarget=\(g.dropLast()):\\a") == nil)  // a digit short
        #expect(request("place=first\ntarget=2c2d6ae0_1f3b-4a4e-9c0d-0123456789ab:\\a") == nil)
        #expect(request("place=first\ntarget=2c2d6ae0-1f3b-4a4e-9c0d-0123456789ag:\\a") == nil)
        #expect(request("place=first\ntarget=\(g):\\a\ntarget=\(g):\\b") == nil)  // two
        #expect(request("place=first\nnext\nnext") == nil)
        #expect(request("place=first\ntarget=\(g):\\a/b") == nil)  // a slash
        #expect(request("place=first\ntarget=\(g):\\a\u{7F}") == nil)
        #expect(request("list\nnext") == nil)  // nothing to make an entry of
        #expect(request("list\ntarget=\(g):\\a") == nil)
        #expect(request("next\n") == nil)  // no place
        #expect(request("target=\(g):\\a\n") == nil)
        #expect(request("place=first\ntarget=\(g):\\\(String(repeating: "a", count: 160))") == nil)  // too long
        #expect(request("place=first\ntarget=\(g):\\\(String(repeating: "a", count: 158))") != nil)
    }
}

@Suite("device paths")
struct DevicePathTests {
    @Test func length() {
        #expect(pathLength(partition) == partition.count)
        // Bytes after the end node aren't the path's.
        #expect(pathLength(partition + [1, 2, 3]) == partition.count)
        #expect(pathLength(end) == 4)
    }

    @Test func malformed() {
        #expect(pathLength([]) == nil)
        #expect(pathLength(Array(partition.dropLast())) == nil)  // no end node's last byte
        #expect(pathLength(Array(partition.dropLast(4))) == nil)  // no end node
        // A node that claims less than its header, and one past the buffer.
        #expect(pathLength([1, 1, 3, 0, 0x7F, 0xFF, 4, 0]) == nil)
        #expect(pathLength([1, 1, 40, 0, 0x7F, 0xFF, 4, 0]) == nil)
    }

    @Test func fullFilePathIsKept() {
        #expect(ownPath(device: partition, file: fullFile) == fullFile)
        #expect(ownPath(device: nil, file: fullFile) == fullFile)
    }

    @Test func fileNodeFollowsThePartition() {
        let file = fileNode("\\croi\\loader.efi") + end
        let expected = Array(partition.dropLast(4)) + file
        #expect(ownPath(device: partition, file: file) == expected)
        #expect(ownPath(device: nil, file: file) == nil)
        #expect(ownPath(device: Array(partition.dropLast(4)), file: file) == nil)
    }

    @Test func limits() {
        #expect(ownPath(device: partition, file: fullFile, capacity: fullFile.count) == fullFile)
        #expect(ownPath(device: partition, file: fullFile, capacity: fullFile.count - 1) == nil)
        let file = fileNode("\\a") + end
        #expect(ownPath(device: partition, file: file, capacity: partition.count + file.count - 5) == nil)
        #expect(ownPath(device: partition, file: end) == nil)  // no file at all
    }
}

@Suite("the load option")
struct LoadOptionTests {
    @Test func layout() throws {
        let option = try #require(loadOption(fullFile))
        let description: [UInt8] = "VectraOS".utf16.flatMap { [UInt8($0), 0] } + [0, 0]
        let listLength = Int(option[4]) | Int(option[5]) << 8
        // Attributes: active. The list length. The description, UCS-2 and NUL.
        #expect(Array(option[0..<4]) == [1, 0, 0, 0])
        #expect(listLength == fullFile.count)
        #expect(Array(option[6..<(6 + description.count)]) == description)
        #expect(Array(option[(6 + description.count)...]) == fullFile)
        #expect(option.count == 6 + 18 + fullFile.count)
    }

    @Test func listIsFound() throws {
        let option = try #require(loadOption(fullFile))
        let range = try #require(listRange(option))
        #expect(Array(option[range]) == fullFile)
        #expect(has(option, path: fullFile))
        let other = Array(partition.dropLast(4)) + fileNode("\\EFI\\vectra\\loader.efi") + end
        #expect(!has(option, path: other))
        #expect(!has(option, path: partition))
    }

    @Test func otherSystemsOptionsAreRead() throws {
        // FreeBSD's: a longer description, optional data after the list.
        let description: [UInt8] = "FreeBSD".utf16.flatMap { [UInt8($0), 0] } + [0, 0]
        let head: [UInt8] = [1, 0, 0, 0, UInt8(fullFile.count), 0]
        let option: [UInt8] = head + description + fullFile + [9, 9, 9]
        let range = try #require(listRange(option))
        #expect(Array(option[range]) == fullFile)
        #expect(has(option, path: fullFile))
    }

    @Test func malformedOptions() {
        #expect(listRange([1, 0, 0]) == nil)
        // A description with no NUL.
        #expect(listRange([1, 0, 0, 0, 0, 0, 0x41, 0, 0x42, 0]) == nil)
        // A list longer than what is left.
        #expect(listRange([1, 0, 0, 0, 9, 0, 0, 0]) == nil)
        #expect(!has([1, 0], path: fullFile))
    }

    @Test func refusals() {
        #expect(loadOption(fullFile, capacity: 6 + 18 + fullFile.count - 1) == nil)
        #expect(loadOption(fullFile, capacity: 6 + 18 + fullFile.count) != nil)
        #expect(loadOption(Array(fullFile.dropLast(4))) == nil)  // not a device path
    }

    @Test func sameBytes() throws {
        let option = try #require(loadOption(fullFile))
        var changed = option
        #expect(same(option, changed))
        changed[0] = 0  // inactive
        #expect(!same(option, changed))
        #expect(!same(option, Array(option.dropLast())))
    }

    @Test func parts() throws {
        let option = try #require(loadOption(fullFile))
        let attributes = BootEntry.attributes(ofLoadOption: option.span.bytes)
        #expect(attributes == 1)
        let range = try #require(descriptionRange(option))
        #expect(Array(option[range]) == "VectraOS".utf16.flatMap { [UInt8($0), 0] })
        let file = try #require(fileName(fullFile))
        #expect(Array(fullFile[file]) == "\\EFI\\BOOT\\BOOTAA64.EFI".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        // The last of several file nodes; none.
        let two = Array(partition.dropLast(4)) + fileNode("\\a") + fileNode("\\b") + end
        let last = try #require(fileName(two))
        #expect(Array(two[last]) == [0x5C, 0, 0x62, 0])
        #expect(fileName(partition) == nil)
        #expect(descriptionRange([1, 0, 0, 0, 0, 0, 0x41, 0]) == nil)
    }

    @Test func variableNames() {
        #expect(name(0) == Array("Boot0000".utf16) + [0])
        #expect(name(3) == Array("Boot0003".utf16) + [0])
        #expect(name(0xABCD) == Array("BootABCD".utf16) + [0])
        #expect(name(0xFFFF) == Array("BootFFFF".utf16) + [0])
        #expect(name(0x0A1F) == Array("Boot0A1F".utf16) + [0])
    }
}

@Suite("BootOrder")
struct BootOrderTests {
    @Test func parses() {
        #expect(list(order([1, 0, 0x300])) == [1, 0, 0x300])
        #expect(list(order([])) == [])
        #expect(orderFrom([1, 0, 2]) == nil)  // odd
        #expect(orderFrom([UInt8](repeating: 1, count: 2 * (BootOrder.capacity + 1))) == nil)
        #expect(orderFrom([UInt8](repeating: 1, count: 2 * BootOrder.capacity)) != nil)
    }

    @Test func firstKeepsTheRest() {
        var o = order([4, 1, 7])
        #expect(o.place(2, .first) == true)
        #expect(list(o) == [2, 4, 1, 7])
    }

    @Test func lastKeepsTheRest() {
        var o = order([4, 1, 7])
        #expect(o.place(2, .last) == true)
        #expect(list(o) == [4, 1, 7, 2])
    }

    @Test func emptyOrder() {
        var o = BootOrder()
        #expect(o.place(5, .last) == true)
        #expect(list(o) == [5])
        var p = BootOrder()
        #expect(p.place(5, .first) == true)
        #expect(list(p) == [5])
    }

    @Test func presentIsMovedNotDuplicated() {
        var o = order([4, 2, 7])
        #expect(o.place(2, .first) == true)
        #expect(list(o) == [2, 4, 7])
        #expect(o.place(2, .last) == true)
        #expect(list(o) == [4, 7, 2])
        #expect(o.place(7, .first) == true)
        #expect(list(o) == [7, 4, 2])
    }

    @Test func placedAlreadyChangesNothing() {
        var o = order([2, 4, 7])
        #expect(o.place(2, .first) == false)
        #expect(o.place(7, .last) == false)
        #expect(list(o) == [2, 4, 7])
        var one = order([9])
        #expect(one.place(9, .first) == false)
        #expect(one.place(9, .last) == false)
    }

    @Test func full() {
        var o = BootOrder()
        for n in 0..<UInt16(BootOrder.capacity) { #expect(o.place(n, .last) == true) }
        #expect(o.place(999, .first) == nil)
        #expect(o.count == BootOrder.capacity)
        // A number it holds can still move.
        #expect(o.place(5, .first) == true)
        #expect(o.numbers[0] == 5)
        #expect(o.count == BootOrder.capacity)
    }

    @Test func writesLittleEndian() {
        let o = order([0x0102, 3])
        #expect(write(o, capacity: 6) == [0x02, 0x01, 3, 0])
        #expect(write(o, capacity: 4) == [0x02, 0x01, 3, 0])
        #expect(write(o, capacity: 3) == nil)
    }
}


/// A hard drive node of a GPT partition with `guid`.
private func hardDrive(_ guid: [UInt8], format: UInt8 = 2, signatureType: UInt8 = 2) -> [UInt8] {
    node(4, 1, [1, 0, 0, 0] + [UInt8](repeating: 0, count: 8) + [0, 8, 0, 0, 0, 0, 0, 0] + guid + [format, signatureType])
}

private func guidOf(path: [UInt8]) -> [UInt8]? {
    guard let g = BootEntry.partitionGUID(ofPath: path.span.bytes) else { return nil }
    return (0..<16).map { g[$0] }
}

private func guidOf(text: String, length: Int = 36) -> [UInt8]? {
    let raw = Array(text.utf8)
    guard let g = BootEntry.parseGUID(raw.span.bytes, 0, length) else { return nil }
    return (0..<16).map { g[$0] }
}

private func target(_ path: String) -> BootEntry.Target {
    var t = BootEntry.Target()
    for (i, c) in path.utf8.enumerated() { t.path[i] = c }
    t.pathCount = path.utf8.count
    return t
}

private func targetPath(_ part: [UInt8], _ file: String, capacity: Int = 256) -> [UInt8]? {
    written(capacity) { out in
        BootEntry.targetPath(partition: part.span.bytes, target: target(file), into: &out)
    }
}

@Suite("a target on another partition")
struct TargetTests {
    @Test func partitionGUIDs() {
        let nvme = node(2, 1, [0, 0, 0, 0, 0, 0, 0, 0]) + node(1, 1, [0, 3]) + node(3, 23, [UInt8](repeating: 0, count: 29))
        #expect(guidOf(path: nvme + hardDrive(installedBytes) + end) == installedBytes)
        // The whole disk has no hard drive node; a partition of an MBR or a
        // signature of another kind is not a GPT's; a hard drive node that is
        // not last is another device's.
        #expect(guidOf(path: nvme + end) == nil)
        #expect(guidOf(path: nvme + hardDrive(installedBytes, format: 1) + end) == nil)
        #expect(guidOf(path: nvme + hardDrive(installedBytes, signatureType: 1) + end) == nil)
        #expect(guidOf(path: hardDrive(installedBytes) + fileNode("\\a") + end) == nil)
        #expect(guidOf(path: Array((nvme + hardDrive(installedBytes) + end).dropLast(2))) == nil)  // no end node
    }

    @Test func pathOfTheTargetsFile() throws {
        let part = node(1, 1, [0, 4]) + hardDrive(installedBytes) + end
        let made = try #require(targetPath(part, "\\EFI\\vectra\\BOOTAA64.EFI"))
        // The partition's nodes, the file's node, one end node: what firmware makes of a boot option.
        #expect(made == Array(part.dropLast(4)) + fileNode("\\EFI\\vectra\\BOOTAA64.EFI") + end)
        #expect(pathLength(made) == made.count)
        // Too small, and no partition path.
        #expect(targetPath(part, "\\EFI\\vectra\\BOOTAA64.EFI", capacity: made.count - 1) == nil)
        #expect(targetPath(part, "\\EFI\\vectra\\BOOTAA64.EFI", capacity: made.count) != nil)
        #expect(targetPath(end, "\\a") == nil)
        #expect(targetPath(Array(part.dropLast(4)), "\\a") == nil)
    }

    @Test func guidText() {
        #expect(guidOf(text: installedGUID) == installedBytes)
        #expect(guidOf(text: installedGUID, length: 35) == nil)
    }
}
