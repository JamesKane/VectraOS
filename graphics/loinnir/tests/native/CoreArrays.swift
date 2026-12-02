// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's checks of array images sampled in a graphics pipeline, judged by pixels: a 2D array whose layers are colours (one
// layer a tile), and a 1D array whose layers are rows of different texels, uploaded by a copy and read by column and layer.
// The 3D and cube images are read by `volume` and `cube`.

import GPUCore
import Sys

extension CoreCases {
  /// A 4 by 4 texture of four layers, each layer a colour (cleared), read in a tile each at its layer, exactly; and then a view of
  /// layers 1 and 2 alone, whose layer 0 is the texture's layer 1.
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
    let slot = textureBase + 120
    try d.writeTexture(slot, ImageView(texture, dimension: .d2Array))
    try d.writeSampler(1, SamplerDescriptor(filter: .nearest, addressMode: .clampToEdge, mipmapMode: .nearest))
    let table = try d.allocate(.upload, bytes: 32 * 4)
    for k in 0..<4 { params(table, k, texture: slot, sampler: 1, w: Float(k)) }
    let pso = try quadPipeline(LoinnirShaders.array2dFrag)
    let px = try drawTiles(pso, table, count: 4, before: list)
    var n = tile("2d array", px, 4) { i in bytes(layers[i]) }

    // A view of layers 1 and 2: its layer 0 is the texture's layer 1.
    let slot2 = textureBase + 121
    try d.writeTexture(slot2, ImageView(texture, dimension: .d2Array, baseLayer: 1, layerCount: 2))
    let table2 = try d.allocate(.upload, bytes: 32 * 2)
    for k in 0..<2 { params(table2, k, texture: slot2, sampler: 1, w: Float(k)) }
    let px2 = try drawTiles(pso, table2, count: 2, before: GPUCommandList())
    n += tile("2d array (a view of two layers)", px2, 2) { i in bytes(layers[i + 1]) }
    ok("2d array: four layers read by layer, and a view of two, \(n) pixels exact")
  }

  /// An 8 texel texture of three layers, uploaded by a copy (layer 0's eight texels, then layer 1's, then layer 2's), read by column in
  /// a tile each at its layer, exactly.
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
    list.copy(upload, to: texture)
    let slot = textureBase + 122
    try d.writeTexture(slot, ImageView(texture, dimension: .d1Array))
    try d.writeSampler(1, SamplerDescriptor(filter: .nearest, addressMode: .clampToEdge, mipmapMode: .nearest))
    let table = try d.allocate(.upload, bytes: 32 * 3)
    for k in 0..<3 { params(table, k, texture: slot, sampler: 1, w: Float(k)) }
    let pso = try quadPipeline(LoinnirShaders.array1dFrag)
    let px = try drawTiles(pso, table, count: 3, before: list)
    let n = judge("1d array", px, 24, 8) { x, _ in colors[x / 8][x % 8] }
    ok("1d array: three layers of eight texels read by column and layer, \(n) pixels exact")
  }
}
