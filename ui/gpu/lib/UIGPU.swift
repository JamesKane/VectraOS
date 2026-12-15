// SPDX-License-Identifier: BSD-3-Clause

// UIGPU (D121 part 8, D193): a Painter's display list drawn by Loinnir into a window's frame, the CPU renderer's twin
// (UICore's `CPURenderer`, which stays the reference and the fallback). One draw a frame: the list lowered into
// instances (Lowering.swift), the atlases the glyphs and images are read from mirrored in textures, and a shader
// (shaders/ui.*) that finds each pixel's colour and coverage as the CPU renderer does, into an sRGB target so that the
// blender works in linear light as Light does (D110).
//
// What reaches the GPU:
//  - glyphs: the painter's own atlases, which the CPU renderer reads too. The coverage atlas (a byte a texel) and the
//    distance fields' (four) are mirrored in textures, made when the first quad of their kind is drawn and
//    uploaded whole when the atlas has changed since (its generation or its count), through a staging allocation that
//    is not written again until the GPU is done with the copy it last made;
//  - images and icons: the colour atlas, mirrored the same way;
//  - the instances: one buffer of three, as each is free (the GPU is past the frame that drew from it).
// A frame the GPU fails (a texture it can't make, a submit it refuses) throws, and the caller draws the frame on the
// CPU: the mirrors are then marked unknown and uploaded again with the next frame.

import GlyphAtlas
import Light
import Loinnir
import UICore
import UIGPULowering

public final class UIGPURenderer {
  let gpu: Loinnir
  let pipeline: Pipeline

  /// An atlas on the GPU: its texture, the memory it is copied from, and what of the atlas it holds.
  struct Mirror {
    var texture: Texture?
    var staging: GPUAllocation?
    var generation = -1
    var count = -1
    /// The timeline value of the last submission that copies from `staging`.
    var value: UInt64 = 0
  }
  var coverage = Mirror(), field = Mirror(), image = Mirror()

  var buffers: [GPUAllocation?] = [nil, nil, nil]
  var bufferValue: [UInt64] = [0, 0, 0]
  var next = 0

  /// Frames drawn.
  public private(set) var frames = 0
  /// Uploads of an atlas, over the renderer's life.
  public private(set) var uploads = 0
  /// Instances in the last frame.
  public private(set) var lastInstances = 0
  /// The most quads a frame may have, a bound on the buffer the GPU reads: a frame past it is refused (`draw` throws)
  /// and its caller draws it on the CPU.
  public var maxInstances = 1 << 18

  /// A renderer drawing with `gpu` into targets of `format` (an sRGB one, `.bgra8srgb`, for the blends to be Light's).
  public init(_ gpu: Loinnir, target format: TextureFormat = .bgra8srgb) throws(LoinnirError) {
    self.gpu = gpu
    pipeline = try gpu.pipeline(vertex: UIShaders.uiVert, fragment: UIShaders.uiFrag, target: format)
  }

  /// Whether the list has any quad that reads an atlas of each kind.
  static func uses(_ list: DisplayList) -> (coverage: Bool, field: Bool, image: Bool) {
    var u = (coverage: false, field: false, image: false)
    for q in list.quads {
      switch q.kind {
      case UIQuad.coverageGlyph: u.coverage = true
      case UIQuad.fieldGlyph: u.field = true
      case UIQuad.image: u.image = true
      default: break
      }
    }
    return u
  }

  /// Brings `m` up to `atlas`: its texture made (or made again, taller) and the atlas's pixels copied in if it has
  /// changed. The copy is recorded in `cmd`.
  func sync(_ m: inout Mirror, _ atlas: Atlas, _ format: TextureFormat, _ cmd: inout CommandList) throws(LoinnirError) {
    let rows = min(atlas.maxHeight, max(256, (atlas.height + 255) / 256 * 256))
    if let t = m.texture, Int(t.height) < rows {
      // The atlas has grown past its texture: a taller one, filled again.
      if m.value > gpu.completed { try gpu.wait(m.value) }
      gpu.free(t)
      if let s = m.staging { gpu.free(s) }
      m = Mirror()
    }
    if m.texture == nil {
      m.texture = try gpu.texture(format, width: Int32(atlas.width), height: Int32(rows))
      m.staging = try gpu.alloc(.upload, bytes: atlas.width * rows * atlas.bytesPerPixel)
      m.generation = -1
    }
    guard m.generation != atlas.generation || m.count != atlas.count, let texture = m.texture, let staging = m.staging
    else { return }
    // The last copy from the staging memory is done before it is written again.
    if m.value > gpu.completed { try gpu.wait(m.value) }
    let bytes = atlas.pixels.count
    atlas.pixels.withUnsafeBytes { source in
      if let from = source.baseAddress, bytes > 0 { unsafe staging.pointer!.copyMemory(from: from, byteCount: bytes) }
    }
    try cmd.copy(staging, to: texture)
    m.generation = atlas.generation
    m.count = atlas.count
    uploads += 1
  }

  /// Draws `painter`'s display list (its frame, as `UI.end` left it) into `target`, a `width` by `height` frame of
  /// the sRGB format, after filling it with `background` (0x00RRGGBB, the window's colour) when `clear`; the whole
  /// frame, not a region of it. Returns the timeline value at which the GPU is done, for `present(after:)`.
  /// Throws when the GPU can't draw it: the caller then draws it on the CPU.
  public func draw(_ painter: Painter, width: Int, height: Int, background: UInt32, clear: Bool = true,
                   to target: RenderTarget) throws(LoinnirError) -> UInt64
  {
    do throws(LoinnirError) {
      return try drawFrame(painter, width: width, height: height, background: background, clear: clear, to: target)
    } catch {
      // What the mirrors held is not what the atlases say, if the failure was in an upload.
      coverage.generation = -1
      field.generation = -1
      image.generation = -1
      throw error
    }
  }

  func drawFrame(_ painter: Painter, width: Int, height: Int, background: UInt32, clear: Bool, to target: RenderTarget)
    throws(LoinnirError) -> UInt64
  {
    let list = painter.list
    guard list.quads.count < maxInstances else { throw .unsupported("the frame has more quads than the renderer's bound") }
    let used = Self.uses(list)
    var cmd = try gpu.commands()
    if used.coverage { try sync(&coverage, painter.cache.coverage, .r8, &cmd) }
    if used.field { try sync(&field, painter.cache.fields, .rgba8, &cmd) }
    if used.image { try sync(&image, painter.images.atlas, .rgba8, &cmd) }

    // The instances, in the next buffer the GPU is done with.
    let slot = next
    next = (next + 1) % buffers.count
    if bufferValue[slot] > gpu.completed { try gpu.wait(bufferValue[slot]) }
    let need = UILowering.bytes(quads: list.quads.count + 1)
    if let b = buffers[slot], b.size < need {
      gpu.free(b)
      buffers[slot] = nil
    }
    if buffers[slot] == nil {
      var size = 64 << 10
      while size < need { size *= 2 }
      buffers[slot] = try gpu.alloc(.upload, bytes: size)
    }
    guard let buffer = buffers[slot], let base = unsafe buffer.pointer else { throw .unsupported("no instance buffer") }
    let heap = UILowering.Heap(coverage: coverage.texture?.heapIndex ?? 0, field: field.texture?.heapIndex ?? 0,
                               image: image.texture?.heapIndex ?? 0, contrastStep: UInt32(painter.contrast.step),
                               fieldRange: Float(painter.cache.fieldRange))
    guard let count = unsafe UILowering.lower(list, width: width, height: height, heap: heap, ground: background, clear: clear,
                                       into: base, capacity: buffer.size)
    else { throw .unsupported("the display list outgrew its buffer") }
    lastInstances = count

    let address = buffer.address
    if count > 0 {
      try cmd.render(to: target, clear: (0, 0, 0, 1)) { r in
        r.draw(pipeline, root: address, vertices: 6, instances: UInt32(count))
      }
    }
    let value = try gpu.submit(cmd)
    bufferValue[slot] = value
    if used.coverage { coverage.value = value }
    if used.field { field.value = value }
    if used.image { image.value = value }
    frames += 1
    return value
  }

  /// Gives the GPU's memory back (the GPU is waited for first).
  public func release() {
    try? gpu.wait(gpu.timelineValue)
    for m in [coverage, field, image] {
      if let t = m.texture { gpu.free(t) }
      if let s = m.staging { gpu.free(s) }
    }
    for b in buffers { if let b { gpu.free(b) } }
    coverage = Mirror()
    field = Mirror()
    image = Mirror()
    buffers = [nil, nil, nil]
  }
}
