// SPDX-License-Identifier: BSD-3-Clause

// Placed images on Mali (gpucore(2), "Placed images"): linear, never AFBC or 64 KiB tiled, with no CRC table (the CPU writes the
// texels, and nothing would tell a table they changed). The record is made with no memory; `place` gives it a region that is a
// slice of the memory's own, at its address plus the offset, so the GPU and the CPU's mapping see the same bytes. Its plane
// descriptors can't follow its texels (the pages are the application's, and they move when it places again), so every view of it
// has an array of its own, as an imported image's has (Import.swift).

import GPUCore

#if canImport(MaliCore)
  import MaliCore
#endif

/// What a region holds before its image is placed: no address and no bytes, so nothing is mapped or let go of.
final class UnplacedBuffer: MaliBuffer {
  let size = 0
  /// Never read: a view of an unplaced image is refused, and any address it has is 0 (a use of one is as Vulkan's, undefined).
  var pointer: UnsafeMutableRawPointer { unsafe UnsafeMutableRawPointer(bitPattern: 0x1000)! }
  func store(_ value: UInt64, at offset: Int) {}
  var cpuCached: Bool { false }
  func cleanInvalidate() {}
  func exportVMO() -> UInt32? { nil }
}

extension MaliDevice {
  /// What placed images may be: every format an image may be, as it is when one sample, drawn into, sampled, stored to and copied.
  func enablePlaced() {
    baseLimits.features.placedImages = true
    for e in baseLimits.formatTable {
      var c = e.capabilities
      c.sampledSamples = .one
      c.renderSamples = .one
      c.storageSamples = .one
      c.depthSamples = .one
      baseLimits.setPlacedFormat(e.format, c)
    }
  }

  func makePlacedImage(_ d: ImageDescriptor) throws(GPUError) -> GPUImage {
    var planes: [AspectPlane] = []
    var offset = 0
    for aspect in singleAspects(d.format.aspects) {
      guard let texel = d.format.texelFormat(aspect: aspect) else { throw .unsupported("an image of \(d.format)") }
      let layout = ImageLayout(format: texel, kind: .linear, width: Int(d.width), height: Int(d.height),
                               depth: d.dimension == .d3 ? Int(d.depth) : 1, levels: Int(d.mipLevels), layers: Int(d.layers), samples: 1)
      planes.append(AspectPlane(aspect: aspect, layout: layout, offset: offset, texel: texel))
      offset += layout.arrayStride * layout.layers
    }
    let layout = planes[0].layout
    let none = Region(buffer: UnplacedBuffer(), address: 0, size: 0, transient: true)
    let record = ImageRecord(region: none, descriptor: d, rowStride: layout.levels[0].rowStride, layout: layout, planeAt: nil)
    record.planes = planes
    record.placedBytes = offset
    return GPUImage(handle: images.insert(record), descriptor: d)
  }

  func placedRecord(_ image: GPUImage) throws(GPUError) -> ImageRecord {
    guard let r = images[image.handle] else { throw .invalid("an image that isn't this device's") }
    guard r.placedBytes != nil else { throw .invalid("an image that isn't placed") }
    return r
  }

  public func placedRequirements(_ image: GPUImage) throws(GPUError) -> PlacedRequirements {
    let r = try placedRecord(image)
    return PlacedRequirements(size: r.placedBytes ?? 0, alignment: ImageLayout.alignment)
  }

  public func placedLayout(_ image: GPUImage, aspect: ImageAspects, mip: UInt32, layer: UInt32) throws(GPUError) -> PlacedLayout {
    let r = try placedRecord(image)
    guard let plane = r.planes.first(where: { $0.aspect == aspect }) else { throw .invalid("an aspect the image's format hasn't") }
    guard mip < image.mipLevels, layer < image.layers else { throw .invalid("a subresource past the image's") }
    let l = plane.layout
    let level = l.levels[Int(mip)]
    return PlacedLayout(offset: plane.offset + Int(layer) * l.arrayStride + level.offset, size: level.surfaceStride * level.depth,
                        rowPitch: level.rowStride, arrayPitch: l.arrayStride, depthPitch: level.surfaceStride)
  }

  public func place(_ image: GPUImage, in memory: GPUMemory, offset: Int) throws(GPUError) {
    let r = try placedRecord(image)
    guard r.parent == nil else { throw .invalid("a placed image placed twice") }
    guard let parent = memories[memory.handle] else { throw .invalid("memory that isn't this device's") }
    guard parent.sparse.isEmpty else { throw .invalid("a placed image in sparse memory") }
    let bytes = r.placedBytes ?? 0
    guard offset >= 0, offset % ImageLayout.alignment == 0 else {
      throw .invalid("a placed image at an offset that isn't a multiple of \(ImageLayout.alignment)")
    }
    guard offset <= parent.size, bytes <= parent.size - offset else { throw .invalid("a placed image past its memory") }
    r.region = Region(buffer: ArenaSlice(parent.buffer, offset: offset, size: bytes), address: parent.address + UInt64(offset), size: bytes,
                      transient: true)
    r.parent = parent
  }
}
