// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's checks of the memory the CPUs and a Mali share (mali(3)): the GPU doesn't see the CPUs' caches and no program can clean them,
// so what both touch must be memory that no mapping caches, and cached memory must be refused. Then the caches there are, the GPU's own and any
// the CPUs should not be using: the same words written, copied by the GPU and read again and again, and written by one context of the GPU and
// read by another through an import, where a line kept from the round before shows as the round before's words.

import GPUCore
import GPUCoreMali
import Sys

extension CoreCases {
  func memoryCases() {
    attempt("uncached") { () throws(GPUError) in try self.uncached() }
    attempt("caches") { () throws(GPUError) in try self.caches() }
    attempt("caches across contexts") { () throws(GPUError) in try self.cachesAcrossContexts() }
  }

  /// Memory the device shares is uncached, the other kinds are not shared at all, and a cached Memory is refused as one to import.
  func uncached() throws(GPUError) {
    guard f.importHandle else { return skip("uncached", "the device can't import handles") }
    let m = try allocate(.shared, bytes: 4096)
    guard let raw = d.exportHandle(m) else { throw .invalid("the device exported no handle for shared memory") }
    let handle = Handle(raw: raw)
    let uncached = (try? Memory.isUncached(handle)) ?? false
    if !uncached { bad("uncached: shared memory is cached") }
    // (They may share pages with memory that is nobody else's to see.)
    var given = 0
    for (intent, name) in [(MemoryIntent.upload, "upload"), (.readback, "readback"), (.device, "device")] {
      guard let raw = d.exportHandle(try allocate(intent, bytes: 4096)) else { continue }
      _ = Handle(raw: raw)
      given += 1
      bad("uncached: \(name) memory is given to another process")
    }
    let plain: Handle
    do throws(Status) { plain = try Memory.create(pages: 1, eager: true) } catch { throw .invalid("no page of this program's own") }
    var refused = false
    do throws(GPUError) { d.free(try d.importHandle(plain.raw, intent: .upload, bytes: 4096)) } catch { refused = error != .lost }
    _ = consume plain
    if !refused { bad("uncached: a cached Memory was imported") }
    if uncached && given == 0 && refused { ok("uncached: shared memory is uncached, no other is given away, and a cached Memory is refused as an import") }
  }

  /// Word `i` of round `n`: another in each round, whatever the word.
  func word(round n: Int, _ i: Int) -> UInt32 { UInt32(truncatingIfNeeded: (n + 1) * 0x0100_0193) ^ UInt32(truncatingIfNeeded: i * 0x9E37) }

  /// How many of the `count` words of `m` are not round `n`'s, and how many of those are the round before's.
  func stale(_ m: GPUMemory, _ count: Int, round n: Int) -> (wrong: Int, before: Int) {
    var wrong = 0, before = 0
    for i in 0..<count {
      let v = unsafe m.pointer!.load(fromByteOffset: 4 * i, as: UInt32.self)
      if v != word(round: n, i) {
        wrong += 1
        if n > 0 && v == word(round: n - 1, i) { before += 1 }
      }
    }
    return (wrong, before)
  }

  static let cacheBytes = 65536, cacheRounds = 32

  /// The CPU writes, the GPU copies twice, the CPU reads: the same three buffers 32 times over.
  func caches() throws(GPUError) {
    let bytes = Self.cacheBytes, count = bytes / 4
    let from = try allocate(.upload, bytes: bytes)
    let middle = try allocate(.device, bytes: bytes)
    let to = try allocate(.readback, bytes: bytes)
    for n in 0..<Self.cacheRounds {
      for i in 0..<count { unsafe from.pointer!.storeBytes(of: word(round: n, i), toByteOffset: 4 * i, as: UInt32.self) }
      var first = GPUCommandList()
      first.copy(from, to: middle, bytes: bytes)
      try run(first)
      var second = GPUCommandList()
      second.copy(middle, to: to, bytes: bytes)
      try run(second)
      let s = stale(to, count, round: n)
      if s.wrong != 0 { return bad("caches: round \(n): \(s.wrong) of \(count) words are wrong, \(s.before) of them the round before's") }
    }
    ok("caches: \(count) words written by the CPU, copied twice by the GPU and read by the CPU, \(Self.cacheRounds) times over in the same memory, exact")
  }

  /// This device's context writes, another's reads the same pages through an import: 32 times over.
  func cachesAcrossContexts() throws(GPUError) {
    guard f.importHandle, d.backend.utf8.elementsEqual("mali".utf8) else { return skip("caches across contexts", "not the Mali backend's import") }
    let bytes = Self.cacheBytes, count = bytes / 4
    let other = try MaliDevice()
    let from = try allocate(.upload, bytes: bytes)
    let shared = try allocate(.shared, bytes: bytes)
    guard let raw = d.exportHandle(shared) else { throw .invalid("the device exported no handle for memory") }
    let handle = Handle(raw: raw)
    let theirs = try other.importHandle(handle.raw, intent: .device, bytes: bytes)
    let to = try other.allocate(.readback, bytes: bytes)
    var wrong = (wrong: 0, before: 0), at = 0
    for n in 0..<Self.cacheRounds where wrong.wrong == 0 {
      for i in 0..<count { unsafe from.pointer!.storeBytes(of: word(round: n, i), toByteOffset: 4 * i, as: UInt32.self) }
      var write = GPUCommandList()
      write.copy(from, to: shared, bytes: bytes)
      try run(write)
      var read = GPUCommandList()
      read.copy(theirs, to: to, bytes: bytes)
      try other.run(read, signal: UInt64(n + 1))
      wrong = stale(to, count, round: n)
      at = n
    }
    other.free(theirs)
    other.free(to)
    _ = consume handle
    if wrong.wrong != 0 {
      return bad("caches across contexts: round \(at): \(wrong.wrong) of \(count) words are wrong, \(wrong.before) of them the round before's")
    }
    ok("caches across contexts: \(count) words copied by one context and read by another through an import, \(Self.cacheRounds) times over, exact")
  }
}
