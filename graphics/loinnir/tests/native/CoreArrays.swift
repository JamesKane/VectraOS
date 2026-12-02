// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's checks of array images in a graphics pipeline, judged by pixels: a 2D array whose layers are colours (cleared,
// one layer a tile), read by a sample, by a fetch and through a view of each layer alone, and a 1D array whose layers are rows of
// texels uploaded by a copy, read by a sample and by a fetch. Each read prints what every tile read before the case is judged,
// so a failure says which reads were wrong. The 3D and cube images are read by `volume` and `cube`.

import GPUCore
import Sys

extension CoreCases {
  /// Every 8 by 8 tile of `px` (`tiles` of them in a row) judged against `want` on all its 64 pixels: the number of pixels that are
  /// not, and one line of what the tiles' middles read.
  func tilesWrong(_ name: String, _ px: [UInt8], _ tiles: Int, _ want: (Int, Int, Int) -> [UInt8]) -> Int {
    var wrong = 0
    var line = ""
    for t in 0..<tiles {
      line += " " + hex(pixel(px, tiles * 8, t * 8 + 4, 4))
      for y in 0..<8 {
        for x in 0..<8 where !near(pixel(px, tiles * 8, t * 8 + x, y), want(t, x, y), 0) { wrong += 1 }
      }
    }
    print("loinnir-test: arrays: \(name): \(wrong) pixels wrong; the tiles' middles read\(line)")
    return wrong
  }

  /// A 4 by 4 texture of four layers, each layer a colour (cleared), read in a tile each at its layer by a sample, by a fetch and
  /// through a view of that layer alone, and through a view of layers 1 and 2 (whose layer 0 is the texture's layer 1), exactly.
  func array2D() throws(GPUError) {
    guard f.arrayImages, f.sampledImages, rgbaTarget, d.limits.formats(.rgba8).sampled else { return skip("2d array", "no array images") }
    let layers: [[Float]] = [[1, 0, 0, 1], [0, 1, 0, 1], [0, 0, 1, 1], [1, 1, 0, 1]]
    let texture = try image(.rgba8, 4, 4, layers: 4, usage: .sampled | .copyDestination)
    var list = GPUCommandList()
    for i in 0..<4 {
      let c = layers[i]
      list.clear(texture, color: .float(c[0], c[1], c[2], c[3]),
                 ranges: [ImageSubresourceRange(aspects: .color, baseMip: 0, mipCount: 1, baseLayer: UInt32(i), layerCount: 1)])
    }
    try d.writeSampler(1, SamplerDescriptor(filter: .nearest, addressMode: .clampToEdge, mipmapMode: .nearest))
    var wrong = 0

    // A sample, and a fetch, of the whole array.
    let slot = textureBase + 120
    try d.writeTexture(slot, ImageView(texture, dimension: .d2Array))
    let table = try d.allocate(.upload, bytes: 32 * 4)
    for k in 0..<4 { params(table, k, texture: slot, sampler: 1, w: Float(k)) }
    let sampled = try quadPipeline(LoinnirShaders.array2dFrag)
    var px = try drawTiles(sampled, table, count: 4, before: list)
    wrong += tilesWrong("2d array sampled", px, 4) { t, _, _ in bytes(layers[t]) }
    let fetched = try quadPipeline(LoinnirShaders.array2dfetchFrag)
    px = try drawTiles(fetched, table, count: 4, before: GPUCommandList())
    wrong += tilesWrong("2d array fetched", px, 4) { t, _, _ in bytes(layers[t]) }

    // A layer coordinate that is not a whole number is rounded to the nearest layer and one past either end is clamped to the array:
    // -1.7 and 0.4 are layer 0, 1.6 layer 2, 9.2 layer 3 (judged), and the ties 0.5, 1.5 and 2.5 are printed (Vulkan rounds them
    // to even, layers 0, 2 and 2).
    let odd: [(Float, Int)] = [(-1.7, 0), (0.4, 0), (1.6, 2), (9.2, 3)]
    let tableOdd = try d.allocate(.upload, bytes: 32 * 4)
    for (k, v) in odd.enumerated() { params(tableOdd, k, texture: slot, sampler: 1, w: v.0) }
    px = try drawTiles(sampled, tableOdd, count: 4, before: GPUCommandList())
    wrong += tilesWrong("2d array sampled, layers rounded and clamped", px, 4) { t, _, _ in bytes(layers[odd[t].1]) }
    let tableTies = try d.allocate(.upload, bytes: 32 * 3)
    for (k, v) in [Float(0.5), 1.5, 2.5].enumerated() { params(tableTies, k, texture: slot, sampler: 1, w: v) }
    px = try drawTiles(sampled, tableTies, count: 3, before: GPUCommandList())
    _ = tilesWrong("2d array sampled, ties (probe)", px, 3) { t, _, _ in bytes(layers[[0, 2, 2][t]]) }

    // Each layer alone as a 2D view.
    let plain = try quadPipeline(LoinnirShaders.lodFrag)
    let table1 = try d.allocate(.upload, bytes: 32 * 4)
    for k in 0..<4 {
      try d.writeTexture(textureBase + 121 + UInt32(k), ImageView(texture, dimension: .d2, baseLayer: UInt32(k), layerCount: 1))
      params(table1, k, texture: textureBase + 121 + UInt32(k), sampler: 1)
    }
    px = try drawTiles(plain, table1, count: 4, before: GPUCommandList())
    wrong += tilesWrong("2d array's layers as 2d views", px, 4) { t, _, _ in bytes(layers[t]) }

    // A view of layers 1 and 2: its layer 0 is the texture's layer 1.
    try d.writeTexture(textureBase + 126, ImageView(texture, dimension: .d2Array, baseLayer: 1, layerCount: 2))
    let table2 = try d.allocate(.upload, bytes: 32 * 2)
    for k in 0..<2 { params(table2, k, texture: textureBase + 126, sampler: 1, w: Float(k)) }
    px = try drawTiles(sampled, table2, count: 2, before: GPUCommandList())
    wrong += tilesWrong("2d array view of layers 1 and 2", px, 2) { t, _, _ in bytes(layers[t + 1]) }
    if wrong != 0 { fail("2d array: \(wrong) pixels wrong") }
    ok("2d array: four layers read by a sample, a fetch and a view each, and a view of two, exactly")
  }

  /// An 8 texel texture of three layers, uploaded by a copy (layer 0's eight texels, then layer 1's, then layer 2's), read by column
  /// in a tile each at its layer, by a sample and by a fetch, exactly.
  func array1D() throws(GPUError) {
    guard f.images1D, f.arrayImages, f.sampledImages, rgbaTarget, d.limits.formats(.rgba8).sampled else { return skip("1d array", "no 1D array images") }
    var data: [UInt8] = []
    var colors: [[[UInt8]]] = []
    for layer in 0..<3 {
      var row: [[UInt8]] = []
      for i in 0..<8 {
        let c: [UInt8] = [UInt8(i * 30 + layer * 7 + 1), UInt8(255 - i * 20 - layer * 50), UInt8(i * 7 + layer * 60 + 5), 255]
        row.append(c)
        data.append(contentsOf: c)
      }
      colors.append(row)
    }
    let upload = try d.allocate(.upload, bytes: data.count)
    store(upload, bytes: data)
    let texture = try image(.rgba8, 8, 1, layers: 3, dimension: .d1, usage: .sampled | .copyDestination)
    var list = GPUCommandList()
    // (The whole-level copy is of one layer: the three layers are a region of their own.)
    list.copy(upload, to: texture, regions: [
      BufferImageRegion(subresource: ImageSubresourceLayers(aspects: .color, mip: 0, baseLayer: 0, layerCount: 3),
                        imageExtent: Extent3D(width: 8, height: 1, depth: 1))
    ])
    let slot = textureBase + 127
    try d.writeTexture(slot, ImageView(texture, dimension: .d1Array))
    try d.writeSampler(1, SamplerDescriptor(filter: .nearest, addressMode: .clampToEdge, mipmapMode: .nearest))
    let table = try d.allocate(.upload, bytes: 32 * 3)
    for k in 0..<3 { params(table, k, texture: slot, sampler: 1, w: Float(k)) }
    var wrong = 0
    var px = try drawTiles(try quadPipeline(LoinnirShaders.array1dFrag), table, count: 3, before: list)
    wrong += tilesWrong("1d array sampled", px, 3) { t, x, _ in colors[t][x] }
    px = try drawTiles(try quadPipeline(LoinnirShaders.array1dfetchFrag), table, count: 3, before: GPUCommandList())
    wrong += tilesWrong("1d array fetched", px, 3) { t, x, _ in colors[t][x] }
    // Each layer alone as a 1D view.
    let table1 = try d.allocate(.upload, bytes: 32 * 3)
    for k in 0..<3 {
      try d.writeTexture(textureBase + 128 + UInt32(k), ImageView(texture, dimension: .d1, baseLayer: UInt32(k), layerCount: 1))
      params(table1, k, texture: textureBase + 128 + UInt32(k), sampler: 1)
    }
    px = try drawTiles(try quadPipeline(LoinnirShaders.lookup1dFrag), table1, count: 3, before: GPUCommandList())
    wrong += tilesWrong("1d array's layers as 1d views", px, 3) { t, x, _ in colors[t][x] }
    if wrong != 0 { fail("1d array: \(wrong) pixels wrong") }
    ok("1d array: three layers of eight texels read by column and layer by a sample, a fetch and a view each, exactly")
  }
}
