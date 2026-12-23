// SPDX-License-Identifier: BSD-3-Clause

@testable import ImageFormats
import Testing

@Test func bootfsRoundTrips() throws {
  let image = try Bootfs.image([("bin/m2", [1, 2, 3]), ("lib/x.so", [UInt8](repeating: 7, count: 5000))])
  #expect(image.u32(0) == Bootfs.magic)
  // Two entries: 12 + "bin/m2\0" (7) -> 20; 12 + "lib/x.so\0" (9) -> 24.
  #expect(image.u32(4) == 44)
  #expect(image.count == 4096 + 4096 + 8192)  // header page, then each file page aligned
  #expect(image.u32(16 + 8) == 4096)  // first file's offset
  #expect(Array(image[4096..<4099]) == [1, 2, 3])
  #expect(Bootfs.names(image) == ["bin/m2", "lib/x.so"])
  #expect(Bootfs.names([0, 1, 2]) == [])
}

@Test func bootfsKeepsOneCopyOfTheSameContents() throws {
  let program = [UInt8](repeating: 9, count: 5000)
  let image = try Bootfs.image([("bin/ls", program), ("etc/x", [1]), ("bin/cat", program)])
  #expect(image.count == 4096 + 8192 + 4096)  // the program once, then etc/x
  // Each entry's offset: ls at 4096, x after the program, cat at ls's.
  let first = 16, second = first + 20, third = second + 20
  #expect(image.u32(first + 8) == 4096 && image.u32(second + 8) == 4096 + 8192 && image.u32(third + 8) == 4096)
  #expect(image.u32(third + 4) == 5000)
  #expect(Bootfs.names(image) == ["bin/ls", "etc/x", "bin/cat"])
}

@Test func bootfsRefusesBadNames() {
  #expect(throws: FormatError.self) { try Bootfs.image([("/abs", [])]) }
  #expect(throws: FormatError.self) { try Bootfs.image([("a", []), ("a", [])]) }
  #expect(throws: FormatError.self) { try Bootfs.image([(String(repeating: "n", count: 256), [])]) }
}

@Test func baseRelocationBlocksArePaddedPerPage() {
  // Two offsets in page 0 and one in page 1: the second block is padded
  // with an ABSOLUTE entry to stay 32-bit aligned.
  let blocks = baseRelocations([0x10, 0x18, 0x1008])
  #expect(blocks.count == (8 + 4) + (8 + 4))
  #expect(blocks.u32(0) == 0 && blocks.u32(4) == 12)
  #expect(blocks.u16(8) == 0xA010 && blocks.u16(10) == 0xA018)
  #expect(blocks.u32(12) == 0x1000 && blocks.u32(16) == 12)
  #expect(blocks.u16(20) == 0xA008 && blocks.u16(22) == 0)
}

@Test func elfToEfiRefusesWhatItCantConvert() {
  #expect(throws: FormatError("not a little-endian ELF64 file")) { try elfToEfi([UInt8](repeating: 0, count: 64)) }
  var exec = [UInt8](repeating: 0, count: 64)
  exec.replaceSubrange(0..<6, with: [0x7F, 0x45, 0x4C, 0x46, 2, 1])
  exec.put16(16, 2)  // ET_EXEC
  #expect(throws: FormatError("expected ET_DYN (link with -static -pie)")) { try elfToEfi(exec) }
}


/// A little-endian ELF64 with one PT_LOAD (file offset 0x1000 at
/// `vaddr`) and a .symtab of `symbols` (name, value, size, type).
func elf(vaddr: UInt64, symbols: [(String, UInt64, UInt64, UInt8)]) -> [UInt8] {
  func le(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
  var strtab: [UInt8] = [0]
  var symtab = [UInt8](repeating: 0, count: 24)
  for (name, value, size, type) in symbols {
    let at = strtab.count
    strtab += Array(name.utf8) + [0]
    symtab += le(UInt64(at), 4) + [type, 0] + le(1, 2) + le(value, 8) + le(size, 8)
  }
  let symAt = 0x2000, strAt = symAt + symtab.count, shAt = (strAt + strtab.count + 7) & ~7
  var f = [UInt8](repeating: 0, count: 64)
  f[0...5] = [0x7F, 0x45, 0x4C, 0x46, 2, 1]
  f.replaceSubrange(0x20..<0x28, with: le(64, 8))  // e_phoff
  f.replaceSubrange(0x28..<0x30, with: le(UInt64(shAt), 8))
  f.replaceSubrange(0x36..<0x3A, with: le(56, 2) + le(1, 2))
  f.replaceSubrange(0x3A..<0x3E, with: le(64, 2) + le(3, 2))
  f += le(1, 4) + le(5, 4) + le(0x1000, 8) + le(vaddr, 8) + le(vaddr, 8) + le(0x1000, 8) + le(0x1000, 8) + le(0x1000, 8)
  f += [UInt8](repeating: 0, count: symAt - f.count) + symtab + strtab
  f += [UInt8](repeating: 0, count: shAt - f.count)
  f += [UInt8](repeating: 0, count: 64)  // the null section
  f += le(0, 4) + le(2, 4) + le(0, 8) + le(0, 8) + le(UInt64(symAt), 8) + le(UInt64(symtab.count), 8)
    + le(2, 4) + le(0, 4) + le(8, 8) + le(24, 8)
  f += le(0, 4) + le(3, 4) + le(0, 8) + le(0, 8) + le(UInt64(strAt), 8) + le(UInt64(strtab.count), 8)
    + le(0, 4) + le(0, 4) + le(1, 8) + le(0, 8)
  return f
}

/// An ELF's functions by address: sized ones hold what is inside them, an
/// untyped label what follows it; a file offset maps through its segment.
@Test func elfSymbolsNameAddresses() throws {
  let e = try ElfSymbols(elf(vaddr: 0x40_0000, symbols: [("main", 0x40_0010, 0x20, 2), ("helper", 0x40_0100, 0x10, 2),
                                                           ("entry", 0x40_0000, 0, 0)]))
  #expect(e.base == 0x40_0000)
  #expect(e.address(ofFileOffset: 0x1010) == 0x40_0010)
  #expect(e.address(ofFileOffset: 0x10) == nil)
  #expect(e.function(at: 0x40_0018).map { "\($0.name)+\($0.offset)" } == "main+8")
  #expect(e.function(at: 0x40_0104).map { "\($0.name)+\($0.offset)" } == "helper+4")
  #expect(e.function(at: 0x40_0004).map { $0.name } == "entry")
  #expect(e.function(at: 0x40_0050).map { $0.name } == "entry")  // past main: the label before it
  #expect(e.function(at: 0x3F_0000) == nil)
}

/// A Symbolizer finds a program in bootfs by the offset in the image, or
/// in one of its files, and the kernel by its offset from its start; a
/// return address is looked up a byte back.
@Test func symbolizerFindsTheImage() throws {
  let program = elf(vaddr: 0x1000, symbols: [("run", 0x1000, 0x40, 2), ("next", 0x1040, 0x40, 2)])
  let image = try Bootfs.image([("etc/x", Array("x".utf8)), ("bin/net", program)])
  let at = try #require(Bootfs.files(image).first { $0.name == "bin/net" })
  #expect(at.size == program.count && at.offset % 4096 == 0)
  let kernel = elf(vaddr: 0xFFFF_FFFF_8000_0000, symbols: [("kernel_main", 0xFFFF_FFFF_8000_0100, 0x100, 2)])
  let s = Symbolizer(kernel: kernel, bootfs: image, pushed: ["plumber": program])
  #expect(s.symbol(image: "bootfs", offset: UInt64(at.offset) + 0x1010).map { "\($0.function) \($0.image)" } == "run bin/net")
  #expect(s.symbol(image: "bin/net", offset: 0x1048).map { $0.function } == "next")
  #expect(s.symbol(image: "bin/net", offset: 0x1040, returnAddress: true).map { $0.function } == "run")
  #expect(s.symbol(image: "kernel", offset: 0x180).map { "\($0.function) \($0.image)" } == "kernel_main kernel")
  #expect(s.symbol(image: "push:plumber", offset: 0x1000).map { "\($0.function) \($0.image)" } == "run push:plumber")
  #expect(s.symbol(image: "push:other", offset: 0x1000) == nil)
  #expect(s.symbol(image: "etc/x", offset: 0) == nil)
}

// vx library-note (D124): a shared object's soname and build ID, read
// from one ld.lld links, and the note that records them. Skips without
// clang and ld.lld.

import Foundation

enum NoteTools {
  static func find(_ name: String) -> String? {
    var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    dirs.append("\(NSHomeDirectory())/.local/share/swiftly/toolchains/6.4.0/usr/bin")
    return dirs.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
  }
  static let clang = find("clang"), lld = find("ld.lld")

  /// A shared object named `soname`, linked with or without a build ID.
  static func library(_ soname: String, buildID: Bool, source: String = "int x(void) { return 1; }\n") throws -> [UInt8] {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("note-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let c = dir.appendingPathComponent("x.c").path, o = dir.appendingPathComponent("x.o").path
    let so = dir.appendingPathComponent(soname).path
    try source.write(toFile: c, atomically: true, encoding: .utf8)
    for (tool, args) in [(clang!, ["--target=x86_64-unknown-none-elf", "-fPIC", "-c", c, "-o", o]),
                         (lld!, ["-shared", "-soname", soname, o, "-o", so] + (buildID ? ["--build-id=sha1"] : []))] {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: tool)
      p.arguments = args
      try p.run()
      p.waitUntilExit()
    }
    return [UInt8](try Data(contentsOf: URL(fileURLWithPath: so)))
  }
}

@Test(.enabled(if: NoteTools.clang != nil && NoteTools.lld != nil))
func aLibrarysSonameAndBuildIDAreRead() throws {
  let (soname, id) = try sonameAndBuildID(NoteTools.library("libx.so", buildID: true))
  #expect(soname == Array("libx.so".utf8))
  #expect(id.count == 20)
  #expect(throws: FormatError.self) { try sonameAndBuildID(NoteTools.library("liby.so", buildID: false)) }
}

// What library-note refuses two of: a library that defines the registry's symbol, not one that only uses it.
@Test(.enabled(if: NoteTools.clang != nil && NoteTools.lld != nil))
func aDefinedDynamicSymbolIsFound() throws {
  let symbol = Array(vulkanRegistrySymbol.utf8)
  let defines = try NoteTools.library("liba.so", buildID: true, source: "int td_vulkan_driver(void) { return 1; }\n")
  let uses = try NoteTools.library("libb.so", buildID: true,
                                   source: "int td_vulkan_driver(void); int y(void) { return td_vulkan_driver(); }\n")
  #expect(try definesDynamicSymbol(defines, symbol))
  #expect(try !definesDynamicSymbol(uses, symbol))
}

/// A program with one PT_NOTE of `notes`, at 128.
private func program(notes: [UInt8]) -> [UInt8] {
  var elf = [UInt8](repeating: 0, count: 128)
  elf.put32(0x20, 64)
  elf.put16(0x36, 56)
  elf.put16(0x38, 1)
  elf.put32(64, 4)
  elf.put32(64 + 8, 128)
  elf.put32(64 + 32, UInt32(notes.count))
  return elf + notes
}

@Test func theStampIsTheNoteOfItsOwnerAndType() throws {
  func note(_ type: UInt8, _ owner: String) -> [UInt8] { [8, 0, 0, 0, 8, 0, 0, 0, type, 1, 0, 0] + Array(owner.utf8) + [1, 2, 3, 4, 5, 6, 7, 8] }
  let libraries = libraryNotes([(Array("liba.so".utf8), [1, 2, 3])])
  #expect(try interfaceStamp(program(notes: libraries + note(1, "athanor\0"))) == 0x0807_0605_0403_0201)
  #expect(try interfaceStamp(program(notes: libraries)) == nil)
  #expect(try interfaceStamp(program(notes: note(0, "athanor\0"))) == nil)
  #expect(try interfaceStamp(program(notes: note(1, "someone\0"))) == nil)
  #expect(throws: FormatError.self) { try interfaceStamp(program(notes: Array(note(1, "athanor\0").dropLast(4)))) }
}

@Test func theNoteHoldsEachLibrarysBuildIDAndSoname() {
  let notes = libraryNotes([(Array("liba.so".utf8), [1, 2, 3]), (Array("libbb.so".utf8), [9])])
  // namesz 5, descsz 4 + 3 + 7, type 0x100, "croi\0" padded to 8.
  #expect(notes.u32(0) == 5 && notes.u32(4) == 14 && notes.u32(8) == libraryNoteType)
  #expect(Array(notes[12..<17]) == Array("croi\0".utf8))
  #expect(notes.u32(20) == 3 && Array(notes[24..<27]) == [1, 2, 3] && Array(notes[27..<34]) == Array("liba.so".utf8))
  // The next note starts at the next word: 20 + 14 -> 36.
  #expect(notes.u32(36) == 5 && notes.u32(40) == 4 + 1 + 8)
  #expect(notes.count % 4 == 0)
  #expect(libraryNoteSource([(Array("liba.so".utf8), [1])]).contains(".note.croi.libraries"))
}
