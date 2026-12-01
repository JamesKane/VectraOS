// SPDX-License-Identifier: BSD-3-Clause

// Interpolation at another position than the pixel's centre (valhall 12c.2.4, 12c.5.6 and 12c.5.7): the GLSL.std.450
// functions InterpolateAtCentroid, InterpolateAtSample and InterpolateAtOffset, Sample inputs, and inputs that are arrays
// of vectors. GLSL shaders are lowered, compiled and run on the interpreter's quads, whose varying is a smooth function
// of the window position; each lane's colour is the same function at the position the instruction names.

import Foundation
import MaliCore
import ShaderCompiler
import ShaderTestKit
import Testing
import ValhallBackend
import ValhallBridge
import ValhallISA
import ValhallInterp

/// A varying that differs by location, component and position, and is not linear in either coordinate.
private func smooth(_ loc: Int, _ x: Float, _ y: Float) -> [Float] {
  let l = Float(loc)
  return [0.013 * x * x + 0.07 * y + l, 0.5 * y - 0.02 * x * x, 1 / (x + 3 * y) + l, 0.3 * x * y - 2 * x]
}

private func quads() -> FragmentInput {
  var inp = FragmentInput()
  inp.origin = (8, 8)
  inp.varying = { loc, x, y in smooth(loc, x, y) }
  inp.centroid = (0.375, 0.625)
  return inp
}

private func listing(_ c: CompiledGraphicsShader) -> [String] {
  var out: [String] = []
  for line in c.listing.split(whereSeparator: { $0.isNewline }) { out.append(String(line).replacingOccurrences(of: "^", with: "")) }
  return out
}

private func load(_ line: String, _ position: String) -> Bool {
  line.hasPrefix("LD_VAR_BUF_IMM.f32.src_f32") && line.contains(".\(position).store")
}

@Suite struct InterpolationTests {
  @Test func theFunctionsLowerToOneInterpolationForEachComponent() throws {
    let words = try shaderWords("interp")
    let ir = try IRModule.lower(try SPIRVModule.parse(words: words))
    try ir.verify()
    var count = 0
    for b in ir.functions[ir.entry].blocks { for id in b.insts where ir.functions[ir.entry].insts[id].op == .interp { count += 1 } }
    // c0, c1 and c2: four components each; c3: an offset's two, a centroid's one and a sample's computed component's two.
    #expect(count == 4 + 4 + 4 + 2 + 1 + 2)
    #expect(ir.inputs.map { $0.location } == [0, 1, 2])
    #expect(ir.inputs.allSatisfy { !$0.sample && !$0.centroid })
  }

  @Test func eachFunctionIsALoadAtItsOwnPosition() throws {
    let c = try compileShader("interp")
    let fs = try #require(c.fragment)
    let list = listing(c)
    #expect(list.contains { load($0, "centroid") && $0.contains(".v4") }, "\(list)")
    #expect(list.contains { load($0, "sample") && $0.contains(".v4") })
    #expect(list.contains { load($0, "explicit") && $0.contains(".v4") })
    #expect(list.contains { load($0, "explicit") && $0.contains(".v2") })
    // The centroid and the lane's own sample ask for r61; no other position does, and no shader here needs the sample shading flag.
    #expect(fs.preloadMask & (1 << 13) != 0)
    #expect(!fs.perSampleShading)
    // None of the interpolating loads retrieves what another stored: each names its position.
    #expect(!list.contains { $0.hasPrefix("LD_VAR_BUF_IMM") && $0.contains(".retrieve") })
  }

  @Test func theValuesAreTheFunctionAtTheCentroidTheSampleAndTheOffset() throws {
    let c = try compileShader("interp")
    let fs = try #require(c.fragment)
    let inp = quads()
    let o: (x: Float, y: Float) = (0.25, -0.375)
    let sample = 3, k = 1
    let r = try HostRun.fragment(c, input: inp, push: [o.x.bitPattern, o.y.bitPattern, UInt32(sample), UInt32(k)])
    #expect(fs.layout.pushWords >= 4)
    // The hardware's fixed point: eight fractional bits, the centre at 128, rounded toward zero.
    let ox = Float(Int16((o.x * 256 + 128).rounded(.towardZero))) / 256
    let oy = Float(Int16((o.y * 256 + 128).rounded(.towardZero))) / 256
    let sp = inp.samplePositions[sample]
    for lane in 0..<16 {
      let p = inp.pixel(lane)
      let px = Float(p.x), py = Float(p.y)
      let atCentroid = smooth(0, px + inp.centroid.x, py + inp.centroid.y)
      let atSample = smooth(0, px + Float(sp.x) / 256, py + Float(sp.y) / 256)
      let atOffset = smooth(0, px + ox, py + oy)
      expectTexel(r.colours[lane][0], atCentroid.map { $0.bitPattern }, "centroid, lane \(lane)")
      expectTexel(r.colours[lane][1], atSample.map { $0.bitPattern }, "sample \(sample), lane \(lane)")
      expectTexel(r.colours[lane][2], atOffset.map { $0.bitPattern }, "offset, lane \(lane)")
      let w1 = smooth(2, px + ox, py + oy)
      let w0 = smooth(1, px + inp.centroid.x, py + inp.centroid.y)
      let w1s = smooth(2, px + Float(sp.x) / 256, py + Float(sp.y) / 256)
      expectTexel(r.colours[lane][3], [w1[0], w1[1], w0[1], w1s[k]].map { $0.bitPattern }, "array elements and components, lane \(lane)")
    }
  }

  @Test func theSampleNumberIsAnyValueTheShaderComputes() throws {
    let c = try compileShader("interp")
    let inp = quads()
    for sample in 0..<inp.samplePositions.count {
      let r = try HostRun.fragment(c, input: inp, push: [Float(0).bitPattern, Float(0).bitPattern, UInt32(sample), UInt32(0)])
      let sp = inp.samplePositions[sample]
      let p = inp.pixel(5)
      let want = smooth(0, Float(p.x) + Float(sp.x) / 256, Float(p.y) + Float(sp.y) / 256)
      expectTexel(r.colours[5][1], want.map { $0.bitPattern }, "sample \(sample)")
    }
  }

  @Test func aSampleInputIsLoadedAtTheSampleAndMakesTheShaderRunForEachSample() throws {
    let c = try compileShader("samplein")
    let fs = try #require(c.fragment)
    #expect(fs.perSampleShading)
    let list = listing(c)
    #expect(list.contains { load($0, "sample") && $0.contains(".v2") })
    #expect(list.contains { load($0, "centroid") && $0.contains(".v2") })
    // The loads after them name their position again, and the last, at the same one, retrieves it.
    #expect(list.contains { $0.hasPrefix("LD_VAR_BUF_IMM") && $0.contains(".center.retrieve") })
    var inp = quads()
    inp.sampleId = 2
    let r = try HostRun.fragment(c, input: inp)
    let sp = inp.samplePositions[2]
    for lane in 0..<16 {
      let p = inp.pixel(lane)
      let px = Float(p.x), py = Float(p.y)
      let a = smooth(0, px + Float(sp.x) / 256, py + Float(sp.y) / 256)
      let b = smooth(1, px + inp.centroid.x, py + inp.centroid.y)
      let cc = smooth(2, px + 0.5, py + 0.5)
      let d = smooth(3, px + 0.5, py + 0.5)
      expectTexel(r.colours[lane][0], [a[0], a[1], b[0], b[1]].map { $0.bitPattern }, "sample and centroid inputs, lane \(lane)")
      expectTexel(r.colours[lane][1], [cc[0], cc[1], d[0], d[1]].map { $0.bitPattern }, "inputs at the centre, lane \(lane)")
    }
  }

  @Test func aNoPerspectiveInputInterpolatedAtAnOffsetIsRefusedByName() throws {
    do {
      _ = try compileShader("interpnoperspective")
      Issue.record("it was accepted")
    } catch let e as BackendError {
      #expect("\(e)".contains("NoPerspective"), "\(e)")
    }
  }

  @Test func anInputArrayIndexedByAComputedValueIsReadAndInterpolatedAtThatElement() throws {
    let c = try compileShader("interpdynamic")
    #expect(try #require(c.fragment).perSampleShading)
    var inp = quads()
    inp.sampleId = 1
    let sp = inp.samplePositions[1]
    for (k, comp) in [(0, 0), (1, 1), (2, 0), (2, 1)] {
      let r = try HostRun.fragment(c, input: inp, push: [UInt32(k), UInt32(comp)])
      for lane in 0..<16 {
        let p = inp.pixel(lane)
        let px = Float(p.x), py = Float(p.y)
        let atCentroid = smooth(k, px + inp.centroid.x, py + inp.centroid.y)
        let atSample = smooth(k, px + Float(sp.x) / 256, py + Float(sp.y) / 256)
        let atCentre = smooth(k, px + 0.5, py + 0.5)
        expectTexel(
          r.colours[lane][0], [atCentroid[0], atCentroid[1], atSample[comp], atSample[1]].map { $0.bitPattern }, "element \(k), component \(comp), lane \(lane)")
        expectTexel(r.colours[lane][1], [atCentroid[comp], atCentre[1], 0, 1].map { $0.bitPattern }, "interpolated, element \(k), component \(comp), lane \(lane)")
      }
    }
  }

  @Test func outputArraysTakeOneLocationAnElementAndAreWrittenInLoopsToo() throws {
    let c = try compileShader("outarray")
    let v = try #require(c.vertex)
    #expect(v.outputLocations == [0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
    #expect(v.varyingBytes == UInt32(10 * VaryingLayout.slotBytes))
  }
}
