// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's cases of the vertices past a draw's last. The tiler hands out vertex shading in fours, so a draw of six from memory that
// ends with its sixth vertex, at a page's end, reads past it: the Mali backend maps zeros there (gpucore(2)), and without them the device
// is lost.

import GPUCore
import Sys

extension CoreCases {
  func vertexEndCases() {
    attempt("vertex end") { () throws(GPUError) in try self.vertexEnd() }
    if d.backend.utf8.elementsEqual("mali".utf8) {
      attempt("vertices shaded") { () throws(GPUError) in try self.verticesShaded() }
    }
  }

  /// A rectangle of six vertices that end where their 2 MiB do, with the addresses after them let go of just before; drawn from the
  /// vertices in order, and by indices.
  func vertexEnd() throws(GPUError) {
    guard rgbaTarget else { return skip("vertex end", "no colour target to read back") }
    let w = 32, h = 32, bytes = 2 << 20
    let pso = try meshPipeline()
    let target = try colorTarget(Int32(w), Int32(h)), again = try colorTarget(Int32(w), Int32(h))
    let indices = try allocate(.upload, bytes: 12)
    for i in 0..<6 { unsafe indices.pointer!.storeBytes(of: UInt16(i), toByteOffset: 2 * i, as: UInt16.self) }
    let readback = try allocate(.readback, bytes: 2 * w * h * 4)
    let vertices = try allocate(.upload, bytes: bytes), after = try allocate(.upload, bytes: bytes)
    // What follows it, but for the zeros the backend may map there.
    let hole = after.address > vertices.address && after.address - vertices.address <= UInt64(bytes + 65536)
    free(after)
    let rect = Rect(x0: 4, y0: 4, x1: 28, y1: 28, color: [0, 1, 0, 1])
    let v = self.vertices([rect], width: Float(w), height: Float(h))
    let at = bytes - v.count * 4
    for i in 0..<v.count { unsafe vertices.pointer!.storeBytes(of: v[i], toByteOffset: at + 4 * i, as: Float.self) }
    let root = vertices.address + UInt64(at)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 1, 1))])) { r in r.draw(pso, root: root, vertices: 6) }
    list.render(RenderingInfo(colors: [Attachment(image: again, load: .clear(0, 0, 1, 1))])) { r in
      r.drawIndexed(pso, root: root, indices: indices, indexType: .uint16, count: 6)
    }
    list.copy(target, to: readback)
    list.copy(again, to: readback, offset: w * h * 4)
    try run(list)
    let px = read(readback, 2 * w * h * 4)
    var judged = 0
    for (n, name) in ["vertex end", "vertex end, indexed"].enumerated() {
      judged += judge(name, Array(px[(n * w * h * 4)..<((n + 1) * w * h * 4)]), w, h) { x, y in
        rect.contains(x, y) ? [0, 255, 0, 255] : [0, 0, 255, 255]
      }
    }
    ok("vertex end: six vertices that end with their memory, in order and by indices, \(judged) pixels exact (\(hole ? "nothing of the program's" : "another allocation") after them)")
  }

  /// Which vertices of six the hardware shades, and how often: said, not judged. The shader writes, which no program's vertex shader may
  /// count on (`vertexPipelineStoresAndAtomics` is false).
  func verticesShaded() throws(GPUError) {
    let pso = try meshPipeline(vertex: LoinnirShaders.shadedVert)
    let target = try colorTarget(32, 32)
    let indices = try allocate(.upload, bytes: 12)
    for i in 0..<6 { unsafe indices.pointer!.storeBytes(of: UInt16(i + 9), toByteOffset: 2 * i, as: UInt16.self) }
    for indexed in [false, true] {
      let shaded = try allocate(.readback, bytes: 256)
      unsafe shaded.pointer!.initializeMemory(as: UInt8.self, repeating: 0, count: 256)
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
        if indexed { r.drawIndexed(pso, root: shaded.address, indices: indices, indexType: .uint16, count: 6) }
        else { r.draw(pso, root: shaded.address, vertices: 6) }
      }
      try run(list)
      var said = ""
      for i in 0..<64 {
        let n = unsafe shaded.pointer!.load(fromByteOffset: 4 * i, as: UInt32.self)
        if n > 0 { said += " \(i):\(n)" }
      }
      note("loinnir-test: vertices shaded of \(indexed ? "indices 9 to 14" : "vertices 0 to 5") (vertex:times):\(said)")
    }
  }
}
