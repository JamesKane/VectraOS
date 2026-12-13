// SPDX-License-Identifier: BSD-3-Clause

// <math.h>: fmax, fmin, hypot, cbrt and lround, written from ISO/IEC 9899:2024
// (C23) §7.12.7.1, §7.12.7.4, §7.12.12 and §7.12.9.7, and Annex F. fmax and
// fmin and lround are exact; hypot and cbrt are within one unit in the last
// place (as the other functions that have no single right answer): their
// residuals are computed with fma, so the result isn't rounded twice.

/// The correctly rounded square root, in integers. The instruction through
/// Swift's `squareRoot()` isn't usable inside the libc's own `sqrt`: the
/// compiler calls the C `sqrt` for a NaN result (to set errno), and in the
/// function that is `sqrt` that call is itself, which it then folds into
/// returning its argument. This one calls nothing.
func softSquareRoot(_ x: Double) -> Double {
  if x.isNaN || x < 0 { return .nan }
  if x == 0 || x.isInfinite { return x }
  var significand = x.bitPattern & ((1 << 52) - 1)
  var field = Int((x.bitPattern >> 52) & 0x7FF)
  if field == 0 {  // subnormal: shifted up to a whole significand
    let shift = significand.leadingZeroBitCount - 11
    significand <<= UInt64(shift)
    field = 1 - shift
  } else {
    significand |= 1 << 52
  }
  // x = significand × 2^exponent, the exponent made even.
  var exponent = field - 1075
  var wide = UInt128(significand)
  if exponent & 1 != 0 {
    wide <<= 1
    exponent -= 1
  }
  // sqrt(wide × 2^56) has 55 bits: 53 and a rounding pair, and a remainder for the sticky bit.
  var remaining = wide << 56
  var root: UInt128 = 0
  var bit: UInt128 = 1 << 126
  while bit > remaining { bit >>= 2 }
  while bit != 0 {
    if remaining >= root + bit {
      remaining -= root + bit
      root = (root >> 1) + bit
    } else {
      root >>= 1
    }
    bit >>= 2
  }
  var kept = UInt64(truncatingIfNeeded: root >> 2)
  let pair = UInt64(truncatingIfNeeded: root) & 3
  if pair == 3 || (pair == 2 && (remaining != 0 || kept & 1 == 1)) { kept += 1 }
  return ldexp(Double(kept), Int32(exponent / 2 - 28 + 2))
}

/// The larger of x and y; a NaN loses to a number (C23 Annex F.10.9.2).
public func fmax(_ x: Double, _ y: Double) -> Double {
  if x.isNaN { return y }
  if y.isNaN { return x }
  if x == y { return x.sign == .plus ? x : y }  // +0 over -0
  return x > y ? x : y
}

/// The smaller of x and y; a NaN loses to a number.
public func fmin(_ x: Double, _ y: Double) -> Double {
  if x.isNaN { return y }
  if y.isNaN { return x }
  if x == y { return x.sign == .minus ? x : y }  // -0 under +0
  return x < y ? x : y
}

/// sqrt(x² + y²) without overflow or underflow in the squares: an infinity
/// is infinity even beside a NaN.
public func hypot(_ x: Double, _ y: Double) -> Double {
  if x.isInfinite || y.isInfinite { return .infinity }
  if x.isNaN || y.isNaN { return .nan }
  let a = max(fabs(x), fabs(y)), b = min(fabs(x), fabs(y))
  if b == 0 { return a }
  // Scaled so the larger is in [0.5, 1): a power of two, so exact.
  var e: Int32 = 0
  let big = unsafe frexp(a, &e)
  let small = ldexp(b, -e)
  let sumSquares = big * big + small * small
  var h = softSquareRoot(sumSquares)
  // One correction: h² against the exact big² + small² (each square's
  // rounding error by fma), the difference divided by 2h.
  let h2 = h * h
  let residual = ((big * big - h2) + small * small) + (fma(big, big, -(big * big)) + fma(small, small, -(small * small)))
    - fma(h, h, -h2)
  h += residual / (2 * h)
  return ldexp(h, e)
}

/// The real cube root, sign kept.
public func cbrt(_ x: Double) -> Double {
  if x == 0 || x.isNaN || x.isInfinite { return x }
  let negative = x < 0
  var e: Int32 = 0
  var m = unsafe frexp(fabs(x), &e)  // [0.5, 1)
  // The exponent in threes: m·2^r with r in 0...2, and the root's exponent k.
  var r = Int(e) % 3
  var k = Int(e) / 3
  if r < 0 {
    r += 3
    k -= 1
  }
  m = ldexp(m, Int32(r))  // [0.5, 4)
  // A start good to a few bits (a line through the root's curve), then
  // Newton's step y -= (y³ - m) / 3y², its residual in double-double.
  var y = 0.6 + 0.4 * m * 0.5
  for _ in 0..<6 { y -= (y * y * y - m) / (3 * y * y) }
  let ph = y * y
  let pl = fma(y, y, -ph)
  let qh = ph * y
  let ql = fma(ph, y, -qh) + pl * y
  y -= ((qh - m) + ql) / (3 * ph)
  let root = ldexp(y, Int32(k))
  return negative ? -root : root
}

/// x rounded to the nearest integer, ties away from zero, as a `long`; a
/// NaN or a value no `long` holds gives LONG_MIN (as x86's instruction does).
public func lround(_ x: Double) -> Int {
  let r = round(x)
  guard r >= -9223372036854775808.0 && r < 9223372036854775808.0 else { return Int.min }
  return Int(r)
}
