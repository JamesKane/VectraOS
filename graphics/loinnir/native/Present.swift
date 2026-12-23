// SPDX-License-Identifier: BSD-3-Clause

// Loinnir's window on the device (D121, after todhchai's; D174, "Presentation, as designed"): a window's frames are a ring
// of three GPU images (`GPUDevice.makePresentImage`), each given to the window as one of its images with the SDK's
// `addImage`. A frame is rendered into a free one of them and presented. Where the device presents direct (Mali), the
// window's image is the GPU's own and nothing is copied; where it can't (Venus), the GPU copies the frame into memory the CPU
// reads, in the list that presents it, and the CPU copies that into the window's Memory (`copyForVenus`), which it counts. Where the device's timeline is a counter it can hand out
// (`timelineHandle`, Mali's), that is each image's acquire counter and the present names the frame's value, so nothing
// waits for the GPU here; elsewhere the CPU waits for the frame before presenting it.
//
// The GPU is whichever the device offers (D174 section 5): a GPU whose
// driver host offers the `csf` capset gets the native Mali driver (the
// core's mali backend); any other, Venus's, gets the core over Vulkan.

import GPUClient
import GPUCore
import GPUCoreMali
import GPUCoreVulkan
import Sys
import VX

/// Our GPUs are found through the process's namespace (the GPU class
/// connection of the Venus client driver, or of a native driver's).
func loinnirPlatformSetup() {
  if GPUClient.GPUContext.namespace == nil { GPUClient.GPUContext.namespace = processNamespace() }
}

/// The device Loinnir draws with: by what the GPU class offers.
func loinnirOpenDevice() throws(GPUError) -> any GPUDevice {
  if CSFContext.isOffered() { return try MaliDevice() }
  // The heap's storage-image and texel-buffer arrays, where the device has them: the core's cases (loinnir-test) use them.
  return try VulkanDevice(storageImages: true, texelBuffers: true)
}

/// The calling thread, as a number (Loinnir's debug check that an instance is used from one thread): Sys gives a program none, so the
/// check passes for every thread.
func loinnirThreadID() -> UInt { 0 }

/// The size of the Memory behind `vmo`, which stays the caller's; nil if it can't be asked.
func loinnirVmoSize(_ vmo: UInt64) -> Int? {
  let borrowed = Handle(raw: vmo)
  let info = try? Memory.info(borrowed)
  _ = borrowed.release()
  return info.map { Int($0.pages) * 4096 }
}

/// One image of a window's ring: what the GPU draws into, the texture over it, and the window's number for it.
struct PresentSlot {
  let frame: PresentImage
  let texture: Texture
  let image: UInt32
  /// Whether the window reads the device's timeline as the image's acquire counter (no CPU wait before a present).
  let timeline: Bool
}

/// The window and its ring of frames.
final class NativePresentation: LoinnirPresentation {
  /// Images in the ring: one on the glass, one being read by Radharc's next frame, one to draw.
  static let ringSize = 3
  let window: WindowID
  /// The ring's images' format: `.bgra8`, or `.bgra8srgb` for a program whose blends are in linear light (UIGPU's).
  let format: TextureFormat
  var ring: [PresentSlot] = []
  /// The ring's slot being drawn into, until it is presented.
  var drawing: Int?
  /// Frames presented, and frames that found no free image or no credit and were dropped.
  var presented = 0
  var dropped = 0
  /// Frames the CPU copied for the window, which happens under Venus alone.
  var copied = 0
  init(window: WindowID, format: TextureFormat) {
    self.window = window
    self.format = format
  }

  /// The staging memory of the ring's frames, given back when the Loinnir goes (its textures are destroyed with the table's).
  /// The window and its loop may be gone, so the window's numbers are not removed.
  func releaseFrames(_ core: any GPUDevice) {
    for s in ring { if let staging = s.frame.staging { core.free(staging) } }
    ring = []
  }
}

extension Loinnir {
  /// A new handle to `allocation`'s memory, a VMO, for another process
  /// (VK_FUCHSIA_external_memory); nil where the driver can't.
  public func exportVMO(_ allocation: GPUAllocation) -> Handle? {
    guard let raw = core.exportHandle(allocation.memory) else { return nil }
    return Handle(raw: raw)
  }

  /// A new handle to a `scanout` texture's VMO, for a display to show it as it is; nil where the driver can't, or the
  /// texture's rows are not as the display reads them.
  public func exportVMO(_ texture: Texture) -> Handle? {
    guard let image = textures.image(texture), let raw = core.exportHandle(image) else { return nil }
    return Handle(raw: raw)
  }

  /// A GPU for drawing into `window`, whose frames' format is `format`: `.bgra8`, or `.bgra8srgb`, whose bytes are
  /// sRGB, for blending in linear light.
  public static func open(window: WindowID, format: TextureFormat = .bgra8) throws(LoinnirError) -> Loinnir {
    guard format == .bgra8 || format == .bgra8srgb else { throw .unsupported("a window's frames of this format") }
    let gpu = try Loinnir(gpu: try GPUContext())
    gpu.presentation = NativePresentation(window: window, format: format)
    return gpu
  }

  var native: NativePresentation? { presentation as? NativePresentation }

  /// The window, if there is one.
  public var window: WindowID? { native?.window }

  /// Frames presented, frames dropped (no free image in the ring, or no credit from Radharc) and frames the CPU copied for the
  /// window (under Venus, every one; elsewhere none) so far.
  public var presentCounts: (presented: Int, dropped: Int, copied: Int) {
    (native?.presented ?? 0, native?.dropped ?? 0, native?.copied ?? 0)
  }

  /// Takes the ring's images back from the window and the device, once the GPU is done with them.
  func dropRing(_ p: NativePresentation, _ loop: inout Loop) throws(LoinnirError) {
    if !p.ring.isEmpty { try wait(timelineValue) }
    for s in p.ring { releaseSlot(s, p, &loop) }
    p.ring = []
    p.drawing = nil
  }

  /// One slot of a ring given back: the window's number for it, its texture, and the staging memory a copying device has.
  private func releaseSlot(_ s: PresentSlot, _ p: NativePresentation, _ loop: inout Loop) {
    loop.removeImage(p.window, image: s.image)
    releaseFrame(s)
  }

  private func releaseFrame(_ s: PresentSlot) {
    let staging = s.frame.staging
    free(s.texture)
    if let staging { core.free(staging) }
  }

  /// The ring for a window of `width` by `height` pixels: all of its images, or none (one that fails gives back the ones made).
  func makeRing(_ p: NativePresentation, _ loop: inout Loop, width: Int32, height: Int32) throws(LoinnirError) {
    guard width > 0, height > 0 else { throw .unsupported("a window of \(width) by \(height) pixels") }
    var made: [PresentSlot] = []
    do {
      for _ in 0..<NativePresentation.ringSize { made.append(try makeSlot(p, &loop, width: width, height: height)) }
    } catch {
      for s in made { releaseSlot(s, p, &loop) }
      throw error
    }
    p.ring = made
  }

  private func makeSlot(_ p: NativePresentation, _ loop: inout Loop, width: Int32, height: Int32) throws(LoinnirError)
    -> PresentSlot
  {
    let frame: PresentImage
    do { frame = try core.makePresentImage(format: p.format.core, width: width, height: height, usage: .renderTarget) } catch {
      throw LoinnirError(error)
    }
    guard let raw = frame.exportHandle(core) else {
      core.destroy(frame)
      throw .unsupported("the device can't share a frame with a window")
    }
    let vmo = Handle(raw: raw)
    let image: UInt32
    let timeline = core.timelineHandle()
    do {
      if let timeline {
        image = try loop.addImage(p.window, vmo: vmo, width: width, height: height, stride: frame.stridePixels,
                                  acquire: Handle(raw: timeline))
      } else {
        image = try loop.addImage(p.window, vmo: vmo, width: width, height: height, stride: frame.stridePixels)
      }
    } catch {
      core.destroy(frame)
      throw .window("\(error)")
    }
    return PresentSlot(frame: frame, texture: adopt(frame.image, format: p.format), image: image, timeline: timeline != nil)
  }

  /// The image to draw this frame into, sized for `config`: a free one of the window's ring, or nil if Radharc still
  /// reads all of them (the frame is dropped).
  public func frame(_ loop: inout Loop, _ config: Configure) throws(LoinnirError) -> RenderTarget? {
    checkThread()
    guard let p = native else { throw .unsupported("this Loinnir has no window") }
    // A ring is made at one size (`makeRing` takes one), so its first image says the whole ring's.
    if let s = p.ring.first, s.texture.width != config.pixelWidth || s.texture.height != config.pixelHeight {
      try dropRing(p, &loop)
    }
    if p.ring.isEmpty { try makeRing(p, &loop, width: config.pixelWidth, height: config.pixelHeight) }
    // Not the one drawn into last, if another is free, so the one on the glass and the one next in line stay untouched.
    guard let i = p.ring.indices.first(where: { $0 != p.drawing && loop.imageIsFree(p.window, image: p.ring[$0].image) }) else {
      p.dropped += 1
      return nil
    }
    p.drawing = i
    return .texture(p.ring[i].texture)
  }

  /// Presents the frame once the GPU reaches `value`: the copy for Radharc (where the device can't share the image itself)
  /// is the GPU's, and the image is given to the window, which shows it once its acquire counter (the device's timeline, where
  /// the device gives it) says it is drawn; where it doesn't, the CPU waits for it first. A frame the window has no credit
  /// for (its last present is not shown yet) is dropped.
  public func present(_ loop: inout Loop, _ config: Configure, after value: UInt64) throws(LoinnirError) {
    checkThread()
    guard let p = native, let i = p.drawing else { return }
    p.drawing = nil
    let slot = p.ring[i]
    var drawn = value
    if let staging = slot.frame.staging {
      var cmd = try commands()
      try cmd.copy(slot.texture, to: GPUAllocation(staging))
      drawn = try submit(cmd)
    }
    if slot.timeline { reclaim() } else { try wait(drawn) }
    if slot.frame.copyForVenus() { p.copied += 1 }
    do {
      try loop.presentImage(p.window, image: slot.image, configSeq: config.configSeq, drawnAt: slot.timeline ? drawn : nil)
      p.presented += 1
    } catch {
      if error == .noCredit || error == .staleConfig {
        p.dropped += 1
        return
      }
      throw .window("\(error)")
    }
  }

  /// Clears a frame to `color` and presents it.
  @discardableResult
  public func clear(_ color: (Float, Float, Float, Float), loop: inout Loop, config: Configure) throws(LoinnirError)
    -> Bool
  {
    guard let target = try frame(&loop, config) else { return false }
    var cmd = try commands()
    try cmd.render(to: target, clear: color) { _ in }
    try present(&loop, config, after: try submit(cmd))
    return true
  }
}
