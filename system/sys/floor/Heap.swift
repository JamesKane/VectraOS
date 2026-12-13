// SPDX-License-Identifier: BSD-3-Clause

// The heap: memory from VMOs mapped into the root VMAR. Requests of up to
// 128 KiB (with their 16-byte header) at alignments up to 64 come from size
// classes (32 B to 128 KiB, powers of two) carved from 1 MiB chunks and
// kept on per-class free lists; anything else gets a mapping of its own,
// unmapped when freed. The classes reach that far because a mapping costs
// system calls, page faults and, unmapped, a TLB shootdown: a 4 KiB block
// with its header, or a channel's largest message, must not (M3e measured
// a channel read at 137 us when its 64 KiB buffer was a mapping). Embedded Swift allocates through posix_memalign and
// free. Correct first, then measured (principle 9).

import CroiSyscall
import TDNative

enum Heap {
  static let classes = 13
  static let smallest = 32
  static let chunkSize = 1024 * 1024
  static let pageSize = 4096
  /// A header's tag: a class index (low byte) and how far the block's user pointer
  /// was moved up for its alignment (the next byte), or this bit and a mapping's length.
  static let largeBit: UInt64 = 1 << 63

  nonisolated(unsafe) static var vmar: UInt32 = 0
  nonisolated(unsafe) static var free = InlineArray<13, UInt>(repeating: 0)
  nonisolated(unsafe) static var chunk: UInt = 0
  nonisolated(unsafe) static var chunkLeft = 0
  static let lock = RuntimeLock()

  /// A fresh read-write mapping of `length` bytes (a page multiple), or 0.
  static func map(_ length: Int) -> UInt {
    var vmo: UInt32 = 0
    let made = unsafe withUnsafeMutablePointer(to: &vmo) { p in
      unsafe croi_syscall(CROI_SYS_VMO_CREATE, UInt64(length), 0, UInt64(UInt(bitPattern: p)), 0, 0)
    }
    guard made == 0 else { return 0 }
    defer { _ = croi_handle_close(vmo) }
    var address: UInt64 = 0
    let mapped = unsafe croi_vmar_map(vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, vmo, 0, UInt64(length), &address)
    return mapped == 0 ? UInt(address) : 0
  }

  static func unmap(_ address: UInt, _ length: Int) {
    _ = croi_vmar_unmap(vmar, UInt64(address), UInt64(length))
  }

  static func classIndex(_ size: Int) -> Int? {
    var c = 0
    var block = smallest
    while block < size + 16 {
      c += 1
      block <<= 1
      if c == classes { return nil }
    }
    return c
  }

  /// The largest request (and alignment) honoured: C's size_t arrives as a
  /// signed Int, so a request of 2^63 or more is negative here, and anything
  /// near it would overflow the arithmetic below. Past 1 EiB (2^60: the sum of size, alignment and header stays in range), no memory.
  static let limit = 1 << 60

  static func allocate(_ size: Int, _ alignment: Int) -> UInt {
    guard size >= 0, size <= limit, alignment <= limit else { return 0 }
    // Up to 64, a block of the class that holds the size and the padding: the
    // user pointer moves up to its alignment, and its header says how far.
    let pad = alignment > 16 ? alignment - 16 : 0
    if alignment <= 64, let c = classIndex(size + pad) {
      return lock.locked { () -> UInt in
        var block = free[c]
        if block != 0 {
          free[c] = unsafe UnsafePointer<UInt>(bitPattern: block)!.pointee
        } else {
          let blockSize = smallest << c
          if chunkLeft < blockSize {
            // A failed refill leaves what is left of the chunk as it was.
            let fresh = map(chunkSize)
            guard fresh != 0 else { return 0 }
            chunk = fresh
            chunkLeft = chunkSize
          }
          block = chunk
          chunk += UInt(blockSize)
          chunkLeft -= blockSize
        }
        let a = UInt(max(alignment, 16))
        let user = (block + 16 + a - 1) & ~(a - 1)
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: user - 16)!.pointee = UInt64(c) | UInt64(user - block - 16) << 8
        return user
      }
    }
    let align = max(alignment, 16)
    let length = (size + align + 16 + pageSize - 1) & ~(pageSize - 1)  // at most 2^63 - 1: size and align are 2^60 or less
    let base = map(length)
    guard base != 0 else { return 0 }
    let user = (base + 16 + UInt(align) - 1) & ~(UInt(align) - 1)
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: user - 16)!.pointee = largeBit | UInt64(length)
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: user - 8)!.pointee = UInt64(base)
    return user
  }

  /// The bytes a block from `allocate` may hold.
  static func usable(_ user: UInt) -> Int {
    let tag = unsafe UnsafePointer<UInt64>(bitPattern: user - 16)!.pointee
    if tag & largeBit != 0 {
      let base = unsafe UnsafePointer<UInt64>(bitPattern: user - 8)!.pointee
      return Int(tag & ~largeBit) - Int(user - UInt(base))
    }
    let c = Int(tag & 0xff), padding = Int((tag >> 8) & 0xff)
    return (smallest << c) - 16 - padding
  }

  static func release(_ user: UInt) {
    let tag = unsafe UnsafePointer<UInt64>(bitPattern: user - 16)!.pointee
    if tag & largeBit != 0 {
      let base = unsafe UnsafePointer<UInt64>(bitPattern: user - 8)!.pointee
      unmap(UInt(base), Int(tag & ~largeBit))
      return
    }
    let c = Int(tag & 0xff)
    precondition(c < classes, "free: not a heap block")
    let block = user - 16 - UInt((tag >> 8) & 0xff)
    lock.locked {
      unsafe UnsafeMutablePointer<UInt>(bitPattern: block)!.pointee = free[c]
      free[c] = block
    }
  }
}

@c public func posix_memalign(
  _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>, _ alignment: Int, _ size: Int
) -> Int32 {
  guard alignment >= 8, alignment & (alignment - 1) == 0 else { return 22 }  // EINVAL: a power of two, a pointer's multiple
  let p = Heap.allocate(size, alignment)
  guard p != 0 else { return 12 }  // ENOMEM
  unsafe out.pointee = UnsafeMutableRawPointer(bitPattern: p)
  return 0
}

/// C23's aligned_alloc: any power-of-two alignment (C leaves others to the
/// implementation: here they fail).
@c public func aligned_alloc(_ alignment: Int, _ size: Int) -> UnsafeMutableRawPointer? {
  guard alignment > 0, alignment & (alignment - 1) == 0 else { return nil }
  return unsafe UnsafeMutableRawPointer(bitPattern: Heap.allocate(size, alignment))
}

/// glibc's malloc_usable_size: the bytes a block can hold, which Swift's
/// collections grow into (0 for a null pointer).
@c public func malloc_usable_size(_ p: UnsafeMutableRawPointer?) -> Int {
  guard let p = unsafe p else { return 0 }
  return Heap.usable(UInt(bitPattern: p))
}

@c public func malloc(_ size: Int) -> UnsafeMutableRawPointer? {
  unsafe UnsafeMutableRawPointer(bitPattern: Heap.allocate(size, 16))
}

@c public func free(_ p: UnsafeMutableRawPointer?) {
  guard let p = unsafe p else { return }
  Heap.release(UInt(bitPattern: p))
}

/// calloc (C23 §7.24.3.2): `count` objects of `size` bytes, zeroed; null if
/// the product overflows.
@c public func calloc(_ count: Int, _ size: Int) -> UnsafeMutableRawPointer? {
  let (bytes, overflow) = count.multipliedReportingOverflow(by: size)
  guard !overflow, bytes >= 0, let p = unsafe malloc(bytes) else { return nil }
  unsafe p.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
  return unsafe p
}

/// realloc (C23 §7.24.3.7): the block grown or shrunk, its contents kept up
/// to the smaller size. In place when it already fits; a size of zero
/// frees it and gives null, as glibc does.
@c public func realloc(_ p: UnsafeMutableRawPointer?, _ size: Int) -> UnsafeMutableRawPointer? {
  guard let p = unsafe p else { return unsafe malloc(size) }
  guard size >= 0, size <= Heap.limit else { return nil }  // the block is kept
  if size == 0 {
    unsafe free(p)
    return nil
  }
  let have = Heap.usable(UInt(bitPattern: p))
  if size <= have { return unsafe p }
  guard let q = unsafe malloc(size) else { return nil }
  unsafe q.copyMemory(from: p, byteCount: have)
  unsafe free(p)
  return unsafe q
}
