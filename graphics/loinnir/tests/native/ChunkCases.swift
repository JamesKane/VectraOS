// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's check of the chunks Venus's blobs are mapped in (virtio-gpu(3)): straight through the GPU class's client, with blobs of shared
// memory. One context's share a chunk and another's are in a chunk of its own; what each wrote is what each reads; and an address kept past its
// blob's release, in a chunk that lives on, reads nothing of another context's.

import GPUClient
import Sys

enum ChunkCases {
  static let venus: UInt32 = 4, bytes = 65536

  /// Every word of a blob, volatile as far as Swift says so: the memory is the host's too.
  static func fill(_ p: UnsafeMutableRawPointer, _ v: UInt32) {
    for i in 0..<(bytes / 4) { unsafe p.storeBytes(of: v &+ UInt32(i), toByteOffset: 4 * i, as: UInt32.self) }
  }
  static func holds(_ p: UnsafeMutableRawPointer, _ v: UInt32) -> Bool {
    for i in 0..<(bytes / 4) where unsafe p.load(fromByteOffset: 4 * i, as: UInt32.self) != v &+ UInt32(i) { return false }
    return true
  }

  static func run() {
    do throws(GPUClientError) {
      let a = try GPUContext(capset: venus), b = try GPUContext(capset: venus)
      let before = Memory.mappings
      var ours: [(resource: UInt32, at: UnsafeMutableRawPointer)] = [], theirs: [(resource: UInt32, at: UnsafeMutableRawPointer)] = []
      for i in 0..<16 {
        // Mappable shared memory, of one context and the other in turn.
        let x = try a.createBlob(id: 0, size: bytes, flags: 1), y = try b.createBlob(id: 0, size: bytes, flags: 1)
        guard let p = unsafe x.address, let q = unsafe y.address else { return check(false, "chunks: a mappable blob has an address") }
        unsafe fill(p, UInt32(i) << 24 | 0x00A0_0000)
        unsafe fill(q, UInt32(i) << 24 | 0x00B0_0000)
        unsafe ours.append((x.resource, p))
        unsafe theirs.append((y.resource, q))
      }
      let made = Memory.mappings - before
      check(made == 2, "chunks: 32 blobs of two contexts take a mapping a context (\(made))")
      var right = 0
      for i in 0..<16 {
        if unsafe holds(ours[i].at, UInt32(i) << 24 | 0x00A0_0000) && holds(theirs[i].at, UInt32(i) << 24 | 0x00B0_0000) { right += 1 }
      }
      check(right == 16, "chunks: each blob holds what its own context wrote (\(right) of 16 pairs)")
      // The first released, and the other context's next made and written: the address kept reads nothing of it.
      a.release(resource: ours[0].resource)
      let after = try b.createBlob(id: 0, size: bytes, flags: 1)
      if let q = unsafe after.address { unsafe fill(q, 0x77B0_0000) }
      let old = unsafe ours[0].at.load(as: UInt32.self)
      check(old >> 16 & 0xFF != 0xB0, "chunks: a released blob's address reads nothing of another context's (\(old))")
      // And this context's next goes where it was, whole.
      let again = try a.createBlob(id: 0, size: bytes, flags: 1)
      if let p = unsafe again.address {
        unsafe fill(p, 0x55A0_0000)
        let same = unsafe p == ours[0].at
        check(unsafe holds(p, 0x55A0_0000) && same, "chunks: the place is this context's next blob's")
      }
      for r in ours.dropFirst() { a.release(resource: r.resource) }
      a.release(resource: again.resource)
      for r in theirs { b.release(resource: r.resource) }
      b.release(resource: after.resource)
      check(Memory.mappings == before, "chunks: with the last blob of each its chunk is unmapped (\(before) mappings before, \(Memory.mappings) after)")
    } catch {
      check(false, "chunks: two contexts of the GPU class (\(error == .noDevice ? "no device" : "a call failed"))")
    }
  }
}
