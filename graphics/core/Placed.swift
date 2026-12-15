// SPDX-License-Identifier: BSD-3-Clause

// Placed images (gpucore(2), "Placed images"): an image made with no memory, whose texels the application puts at an offset of
// memory it allocated (`GPUDevice.place`), in rows the device says how far apart (`placedLayout`), so the CPU may map the memory
// and write or read them, and two images placed at one offset alias. The shape is sparse's: the image is made first, the
// memory comes later. Where an ordinary image's layout is the device's own, a placed image's is linear, fixed and told.

/// What a placed image needs of its memory: bytes from the offset it is placed at, and the alignment of that offset.
public struct PlacedRequirements: Sendable, Equatable {
  public var size: Int
  public var alignment: Int
  public init(size: Int, alignment: Int) {
    self.size = size
    self.alignment = alignment
  }
}

/// Where one subresource (an aspect of a mip level of a layer) is in a placed image's memory, in bytes from the image's own start: its
/// offset, its size, and the bytes from one row to the next, from one layer to the next and from one depth slice to the next.
public struct PlacedLayout: Sendable, Equatable {
  public var offset: Int
  public var size: Int
  public var rowPitch: Int
  public var arrayPitch: Int
  public var depthPitch: Int
  public init(offset: Int, size: Int, rowPitch: Int, arrayPitch: Int, depthPitch: Int) {
    self.offset = offset
    self.size = size
    self.rowPitch = rowPitch
    self.arrayPitch = arrayPitch
    self.depthPitch = depthPitch
  }
}

extension DeviceLimits {
  /// What the device does with `format` in a placed image: nothing, for a format it doesn't list there.
  public func placedFormats(_ format: PixelFormat) -> FormatCapabilities {
    for e in placedFormatTable where e.format == format { return e.capabilities }
    return FormatCapabilities()
  }

  /// Lists `format` for placed images with `capabilities` (replacing an earlier entry): what a backend does at start.
  public mutating func setPlacedFormat(_ format: PixelFormat, _ capabilities: FormatCapabilities) {
    for i in 0..<placedFormatTable.count where placedFormatTable[i].format == format {
      placedFormatTable[i].capabilities = capabilities
      return
    }
    placedFormatTable.append(FormatEntry(format: format, capabilities: capabilities))
  }
}

extension ImageDescriptor {
  /// Why a placed image of this descriptor can't be made, nil where it can: not sparse, not shown, one sample.
  func placedError(_ limits: DeviceLimits) -> GPUError? {
    if !placed { return nil }
    if !sparse.isEmpty { return .invalid("a placed image that is sparse") }
    if usage.contains(.scanout) { return .invalid("a placed image that is shown") }
    if samples != 1 { return .invalid("a multisampled placed image") }
    if !limits.features.placedImages { return .unsupported("placed images") }
    return nil
  }
}

extension GPUDevice {
  public func placedRequirements(_ image: GPUImage) throws(GPUError) -> PlacedRequirements {
    throw .unsupported("placed images")
  }
  public func placedLayout(_ image: GPUImage, aspect: ImageAspects, mip: UInt32, layer: UInt32) throws(GPUError) -> PlacedLayout {
    throw .unsupported("placed images")
  }
  public func place(_ image: GPUImage, in memory: GPUMemory, offset: Int) throws(GPUError) {
    throw .unsupported("placed images")
  }
}
