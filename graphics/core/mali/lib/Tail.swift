// SPDX-License-Identifier: BSD-3-Clause

// What follows a buffer in the VM (gpucore(2), "The Mali backend"). The tiler hands out vertex shading in fours (valhall
// 12c section 12c.4.1, inferred there; Mesa's panvk says that only from arch 13 are no invalid indices shaded), so a draw of six from a vertex buffer read through a pointer reads where the
// seventh and eighth would be, and an unmapped page there ends the group. Every range bound here is therefore followed by 12 KiB
// of one buffer of zeros, read-only for the GPU: no memory of its own, and a write past the end still faults.

import GPUCore

#if canImport(MaliCore)
  import MaliCore
#endif

extension MaliDevice {
  /// The largest distance between vertices the layers above have read in place: Vulkan's `maxVertexInputBindingStride` is 2048, and
  /// the GL layer copies what is further apart than `VertexLayout.maxStride`; their tests hold them to this.
  public static let vertexBytes = 4096
  /// A draw's last vertex ends inside its memory, so the three after it end less than three strides past: a whole number of pages.
  static let tailBytes = (3 * vertexBytes + 4095) & ~4095

  /// `size` bytes' address and the tail after them, with `bind` mapping the bytes there: nothing is mapped or taken if it throws.
  func placed(_ size: Int, window: Bool = false, alignment: UInt64 = 4096, _ bind: (UInt64) throws(GPUError) -> Void) throws(GPUError) -> UInt64 {
    let zeros: any MaliBuffer
    if let t = tail { zeros = t } else {
      zeros = try transport.createBuffer(size: Self.tailBytes, cpuCached: false)
      tail = zeros
    }
    let address = try takeAddress(size + Self.tailBytes, window: window, alignment: alignment)
    do throws(GPUError) {
      try bind(address)
      try transport.bindTail(vm: vm, buffer: zeros, size: Self.tailBytes, address: address + UInt64(size))
    } catch {
      displace(address, size)
      throw error
    }
    return address
  }

  /// Unmaps what `placed` mapped, and gives its addresses back.
  func displace(_ address: UInt64, _ size: Int) {
    transport.unbind(vm: vm, address: address, size: size + Self.tailBytes)
    giveBack(address, UInt64(size + Self.tailBytes))
  }
}
