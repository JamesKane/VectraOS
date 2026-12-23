// SPDX-License-Identifier: BSD-3-Clause

// The Memory a window shows a frame of Venus's from. On the device this backend draws through Venus alone (loinnir(2)): its
// host-visible memory is a part of the virtual card's, which the driver takes back with the blob, so no other process can be
// given it. The CPU copies the frame here instead (`PresentImage.copyForVenus`).

import GPUCore
import Sys

/// One frame's: the program copies into it from the thread that presents.
final class VenusFrameMemory: VenusFrameCopy, @unchecked Sendable {
  private let memory: Sys.Handle
  private let mapping: Mapping
  private let bytes: Int

  init(bytes: Int) throws(Status) {
    memory = try Memory.create(pages: UInt64((bytes + 4095) / 4096))
    mapping = try Mapping(memory, length: UInt64(bytes))
    self.bytes = bytes
  }

  /// What a window's image needs: to be mapped for reading, and given on.
  func handle() -> UInt64? {
    guard let h = try? memory.duplicate(.grant | .inspect | .mapRead) else { return nil }
    return h.release()
  }

  func copy(from frame: UnsafeRawPointer) { unsafe mapping.address.copyMemory(from: frame, byteCount: bytes) }
}

func makeVenusFrameCopy(bytes: Int) -> (any VenusFrameCopy)? { bytes > 0 ? try? VenusFrameMemory(bytes: bytes) : nil }
