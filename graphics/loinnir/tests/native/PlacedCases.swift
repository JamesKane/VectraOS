// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's cases for placed images (gpucore(2), "Placed images"), on the device Loinnir opened: linear images over memory the
// application mapped, whose rows are the pitch the device reports apart. Each judges every texel, and the padding of the rows the
// GPU must leave alone: texels the CPU wrote read by a copy and by the texture unit, a pass's clear and draw read through the map,
// and two images placed at one offset sharing it.

import GPUCore
import Sys

extension CoreCases {
  private func placedImage(_ width: Int32, _ height: Int32, _ usage: ImageUsage) throws(GPUError) -> GPUImage {
    try d.makeImage(ImageDescriptor(format: .rgba8, width: width, height: height, usage: usage, placed: true))
  }

  /// The texel `c` of (x, y) the CPU writes.
  private func placedTexel(_ x: Int, _ y: Int) -> [UInt8] {
    [UInt8(truncatingIfNeeded: x * 29 + 3), UInt8(truncatingIfNeeded: y * 37 + 5), UInt8(truncatingIfNeeded: x * 7 + y * 13 + 1), 255]
  }

  func placedImages() {
    let before = passed, skippedBefore = skipped
    do throws(GPUError) { try placedImagesRun() } catch { caught("placed images", error) }
    Log.info("loinnir-test: placed images: \(passed - before) checks passed, \(skipped - skippedBefore) skipped")
  }

  private func placedImagesRun() throws(GPUError) {
    guard f.placedImages, d.limits.placedFormats(.rgba8).sampled, d.limits.placedFormats(.rgba8).renderTarget, rgbaTarget else {
      return skip("placed images", "no placed images")
    }
    // Past the start of the memory, where every image of the case may be: the device's alignment, or 256 if that is less.
    let offset = max(256, try d.placedRequirements(try placedImage(10, 10, .sampled | .renderTarget | .copySource | .copyDestination)).alignment)

    // 1. Texels written through the map at the reported pitch, copied out and sampled.
    do {
      let memory = try d.allocate(.upload, bytes: offset + (1 << 16))
      let image = try placedImage(8, 8, .sampled | .copySource)
      let need = try d.placedRequirements(image)
      // Any power of two Vulkan allows; the Mali backend's own is a cache line.
      let most = d.backend.utf8.elementsEqual("mali".utf8) ? 64 : 65536
      if need.alignment <= 0 || need.alignment & (need.alignment - 1) != 0 || need.alignment > most {
        bad("placed: alignment \(need.alignment) is not a power of two of at most \(most)")
      }
      try d.place(image, in: memory, offset: offset)
      let l = try d.placedLayout(image, aspect: .color, mip: 0, layer: 0)
      if l.rowPitch % 64 != 0 || l.rowPitch < 32 { bad("placed: row pitch \(l.rowPitch) is not a multiple of 64 holding a row") }
      let p = unsafe memory.pointer!
      for i in 0..<(need.size) { unsafe p.storeBytes(of: 0xEE, toByteOffset: offset + i, as: UInt8.self) }
      for y in 0..<8 { for x in 0..<8 { for c in 0..<4 {
        unsafe p.storeBytes(of: placedTexel(x, y)[c], toByteOffset: offset + l.offset + y * l.rowPitch + x * 4 + c, as: UInt8.self)
      } } }
      let out = try d.allocate(.readback, bytes: 8 * 8 * 4)
      var list = GPUCommandList()
      list.copy(image, to: out)
      try run(list)
      let got = read(out, 256)
      var wrong = 0
      for y in 0..<8 { for x in 0..<8 where pixel(got, 8, x, y) != placedTexel(x, y) { wrong += 1 } }
      if wrong != 0 { bad("placed: \(wrong) of 64 texels written through the map at pitch \(l.rowPitch) are not copied out as written") }
      ok("placed: 64 texels written through the map at a row pitch of \(l.rowPitch) and copied out, exact")

      try d.writeTexture(textureBase + 150, ImageView(image))
      try d.writeSampler(1, SamplerDescriptor(filter: .nearest, addressMode: .clampToEdge, mipmapMode: .nearest))
      let table = try d.allocate(.upload, bytes: 32)
      params(table, 0, texture: textureBase + 150, sampler: 1, lod: 0)
      let px = try drawTiles(try quadPipeline(LoinnirShaders.lodFrag), table, count: 1, before: GPUCommandList())
      var bad8 = 0
      for y in 0..<8 { for x in 0..<8 where !near(pixel(px, 8, x, y), placedTexel(x, y), 0) { bad8 += 1 } }
      if bad8 != 0 { bad("placed: \(bad8) of 64 texels the texture unit reads from the CPU-written rows are wrong") }
      ok("placed: the same 64 texels sampled by the texture unit, exact")
    }

    // 2. A clear and a draw into a placed colour target, read through the map at the pitch.
    do {
      let memory = try d.allocate(.readback, bytes: offset + (1 << 16))
      let target = try placedImage(10, 10, .renderTarget | .copySource)
      try d.place(target, in: memory, offset: offset)
      let l = try d.placedLayout(target, aspect: .color, mip: 0, layer: 0)
      let p = unsafe memory.pointer!
      // Stale lines: the CPU reads the memory first, so a line it holds from before the pass is the one to be dropped.
      var sum: UInt32 = 0
      for i in 0..<(10 * l.rowPitch) { sum &+= UInt32(unsafe p.load(fromByteOffset: offset + i, as: UInt8.self)) }
      for i in 0..<(10 * l.rowPitch) { unsafe p.storeBytes(of: 0x5A, toByteOffset: offset + i, as: UInt8.self) }
      let rects = [Rect(x0: 2, y0: 3, x1: 8, y1: 7, color: [0, 1, 0, 1])]
      let mesh = try meshBuffer(rects, width: 10, height: 10)
      let pso = try meshPipeline()
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 1, 1))])) { r in
        r.draw(pso, root: mesh.address, vertices: 6)
      }
      try run(list)
      var wrong = 0, padding = 0
      for y in 0..<10 { for x in 0..<10 {
        let want: [UInt8] = x >= 2 && x < 8 && y >= 3 && y < 7 ? [0, 255, 0, 255] : [0, 0, 255, 255]
        var got: [UInt8] = []
        for c in 0..<4 { got.append(unsafe p.load(fromByteOffset: offset + l.offset + y * l.rowPitch + x * 4 + c, as: UInt8.self)) }
        if got != want { wrong += 1 }
      } }
      for y in 0..<10 { for i in 40..<l.rowPitch where unsafe p.load(fromByteOffset: offset + l.offset + y * l.rowPitch + i, as: UInt8.self) != 0x5A { padding += 1 } }
      _ = sum
      if wrong != 0 { bad("placed: \(wrong) of 100 texels of a cleared and drawn target are wrong when read through the map at pitch \(l.rowPitch)") }
      if padding != 0 { bad("placed: \(padding) bytes of row padding were written by the pass") }
      ok("placed: a clear and a draw into a 10x10 placed target read through the map at pitch \(l.rowPitch), 100 texels exact, padding untouched")
    }

    // 3. Two images placed at one offset alias.
    do {
      let memory = try d.allocate(.readback, bytes: offset + (1 << 16))
      let a = try placedImage(8, 8, .copySource | .copyDestination)
      let b = try placedImage(8, 8, .copySource)
      try d.place(a, in: memory, offset: offset)
      try d.place(b, in: memory, offset: offset)
      var list = GPUCommandList()
      list.clear(a, color: .float(0, 1, 0, 1))
      let out = try d.allocate(.readback, bytes: 256)
      list.copy(b, to: out)
      try run(list)
      let got = read(out, 256)
      var wrong = 0
      for y in 0..<8 { for x in 0..<8 where pixel(got, 8, x, y) != [0, 255, 0, 255] { wrong += 1 } }
      if wrong != 0 { bad("placed: \(wrong) of 64 texels of the second image are not what a clear of the first wrote") }
      ok("placed: two images placed at one offset alias, a clear of one read through the other, 64 texels exact")
    }
  }
}
