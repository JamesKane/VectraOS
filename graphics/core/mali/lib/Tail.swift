// SPDX-License-Identifier: BSD-3-Clause

// What lies on both sides of a buffer in the VM (gpucore(2), "The Mali backend"). The tiler shades vertices in groups of four that
// start at a multiple of four (seen on the Mali-G720, architecture 12.8: indices 9 to 14 shade vertices 8 to 15; Mesa's panvk says
// that only from architecture 13 are no invalid indices shaded), so a draw of six from a vertex buffer read through a pointer reads
// where the seventh and eighth would be, and an unmapped page there ends the group. Every range bound here therefore has 12 KiB of
// zeros before it and after it, one buffer's, read-only for the GPU: no memory of its own, and a write past either end still faults.

import GPUCore

#if canImport(MaliCore)
  import MaliCore
#endif

extension MaliDevice {
  /// The largest distance between vertices the layers above have read in place: Vulkan's `maxVertexInputBindingStride` is 2048, and
  /// the GL layer copies what is further apart than `VertexLayout.maxStride`; their tests hold them to this.
  public static let vertexBytes = 4096
  /// A draw's last vertex ends inside its memory, so the three after it end less than three strides past, and the three before
  /// its first start at most three strides before: a whole number of pages.
  static let tailBytes = (3 * vertexBytes + 4095) & ~4095

  /// `size` bytes' address, and the zeros before and after them, with `bind` mapping the bytes there: nothing is mapped or taken if it throws.
  func placed(_ size: Int, window: Bool = false, alignment: UInt64 = 4096, _ bind: (UInt64) throws(GPUError) -> Void) throws(GPUError) -> UInt64 {
    let zeros: any MaliBuffer
    if let t = tail { zeros = t } else {
      zeros = try transport.createBuffer(size: Self.tailBytes, cpuCached: false)
      tail = zeros
    }
    let address = try takeAddress(size + Self.tailBytes, before: UInt64(Self.tailBytes), window: window, alignment: alignment)
    do throws(GPUError) {
      try bind(address)
      try transport.bindReadOnly(vm: vm, buffer: zeros, size: Self.tailBytes, address: address - UInt64(Self.tailBytes))
      try transport.bindReadOnly(vm: vm, buffer: zeros, size: Self.tailBytes, address: address + UInt64(size))
    } catch {
      displace(address, size)
      throw error
    }
    return address
  }

  /// Unmaps what `placed` mapped, and gives its addresses back.
  func displace(_ address: UInt64, _ size: Int) {
    transport.unbind(vm: vm, address: address - UInt64(Self.tailBytes), size: size + 2 * Self.tailBytes)
    giveBack(address - UInt64(Self.tailBytes), UInt64(size + 2 * Self.tailBytes))
  }
}
