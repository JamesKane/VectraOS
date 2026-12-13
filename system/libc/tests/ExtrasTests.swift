// SPDX-License-Identifier: BSD-3-Clause

// fmax, fmin, hypot, cbrt and lround against the host's libm: fmax, fmin
// and lround to the bit, hypot and cbrt within one unit in the last place.

#if canImport(Glibc) || canImport(Darwin)
import HostSystem
@testable import LibC
import Testing

/// How many units in the last place apart (a NaN pair or equal values: 0).
func ulps(_ a: Double, _ b: Double) -> UInt64 {
  if a.isNaN && b.isNaN { return 0 }
  if a == b { return 0 }
  if a.isNaN || b.isNaN || a.isInfinite || b.isInfinite { return UInt64.max }
  let x = Int64(bitPattern: a.bitPattern), y = Int64(bitPattern: b.bitPattern)
  let ax = x < 0 ? Int64.min &- x : x, ay = y < 0 ? Int64.min &- y : y
  return ax > ay ? UInt64(ax - ay) : UInt64(ay - ax)
}

func sameNumber(_ a: Double, _ b: Double) -> Bool { (a.isNaN && b.isNaN) || a.bitPattern == b.bitPattern }

func extraValues() -> [Double] {
  var values: [Double] = [0, 1, -1, 0.5, 2, 3, 8, 27, -27, 1e300, 1e-300, 4.9e-324, 2.2250738585072014e-308,
                          1.7976931348623157e308, 123456.789, 0.1, 0.3, 1e154, 1e-154, 3e200, 3e-200]
  var r = Random(state: 7)
  for _ in 0..<20_000 {
    let mantissa = Double(r.below(1 << 30)) / Double(1 << 30) + 0.5
    let exponent = r.below(2000) - 1000
    let magnitude: Double = LibC.ldexp(mantissa, Int32(exponent))
    values.append(r.below(2) == 0 ? -magnitude : magnitude)
  }
  return values
}

@Test func softSquareRootMatchesTheHostToTheBit() {
  var values = extraValues().map { abs($0) } + [.infinity, .nan, -1, 0, 4, 2, 1e-320, 5e-324, 1.7976931348623157e308]
  var r = Random(state: 19)
  for _ in 0..<20_000 { values.append(Double(bitPattern: UInt64(r.below(Int(Int32.max))) << 33 ^ UInt64(r.below(Int(Int32.max))))) }
  for x in values {
    let expected = HostSystem.sqrt(x), got = softSquareRoot(x)
    #expect(sameNumber(expected, got), "sqrt(\(x)): host \(expected), ours \(got)")
  }
  #expect(softSquareRoot(-0.0).sign == .minus)
}

@Test func fmaxAndFminMatchTheHost() {
  let values = extraValues() + [.infinity, -.infinity, .nan]
  var r = Random(state: 11)
  for _ in 0..<50_000 {
    let a = values[r.below(values.count)], b = values[r.below(values.count)]
    if a == 0 && b == 0 { continue }  // the sign of a zero pair is the host's choice
    #expect(sameNumber(HostSystem.fmax(a, b), LibC.fmax(a, b)), "fmax(\(a), \(b))")
    #expect(sameNumber(HostSystem.fmin(a, b), LibC.fmin(a, b)), "fmin(\(a), \(b))")
  }
  #expect(LibC.fmax(0.0, -0.0).sign == .plus && LibC.fmax(-0.0, 0.0).sign == .plus)
  #expect(LibC.fmin(0.0, -0.0).sign == .minus && LibC.fmin(-0.0, 0.0).sign == .minus)
}

@Test func hypotIsWithinOneUlpOfTheHost() {
  let values = extraValues()
  var r = Random(state: 13)
  for _ in 0..<50_000 {
    let a = values[r.below(values.count)], b = values[r.below(values.count)]
    let expected = HostSystem.hypot(a, b), got = LibC.hypot(a, b)
    #expect(ulps(expected, got) <= 1, "hypot(\(a), \(b)): host \(expected), ours \(got)")
  }
  #expect(LibC.hypot(.infinity, .nan) == .infinity && LibC.hypot(.nan, -.infinity) == .infinity)
  #expect(LibC.hypot(.nan, 1).isNaN)
  #expect(LibC.hypot(3, 4) == 5 && LibC.hypot(-0.0, 0) == 0)
}

@Test func cbrtIsWithinOneUlpOfTheTrueRoot() {
  // Judged by the cube's residual in double-double, not by the host's cbrt
  // (glibc's is off by up to 3 ulps).
  for x in extraValues() {
    let got = LibC.cbrt(x)
    guard x.isFinite, x != 0, abs(x) > 1e-290, abs(x) < 1e290 else { continue }
    let s = got * got
    let sLow = (-s).addingProduct(got, got)
    let t = s * got
    let tLow = (-t).addingProduct(s, got) + sLow * got
    let residual = (t - x) + tLow
    let error = abs(residual / (3 * got * got)) / got.ulp
    #expect(error <= 1, "cbrt(\(x)) = \(got): off by \(error) ulps")
  }
  for x in [Double.infinity, -.infinity] { #expect(LibC.cbrt(x) == x) }
  #expect(LibC.cbrt(.nan).isNaN)
  #expect(LibC.cbrt(27) == 3 && LibC.cbrt(-8) == -2 && LibC.cbrt(-0.0).sign == .minus)
}

@Test func lroundMatchesTheHost() {
  var r = Random(state: 17)
  var values: [Double] = [0, 0.5, -0.5, 1.5, -1.5, 2.5, -2.5, 0.49999999999999994, 4503599627370495.5, 1e18, -1e18]
  for _ in 0..<50_000 { values.append(Double(r.below(2_000_001) - 1_000_000) / Double([1, 2, 4, 10, 1024][r.below(5)])) }
  for x in values { #expect(HostSystem.lround(x) == LibC.lround(x), "lround(\(x))") }
  #expect(LibC.lround(.nan) == Int.min && LibC.lround(1e30) == Int.min && LibC.lround(-1e30) == Int.min)
}
#endif
