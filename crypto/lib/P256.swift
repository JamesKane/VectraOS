// SPDX-License-Identifier: BSD-3-Clause

// NIST P-256 (SEC 2's secp256r1, FIPS 186-4 D.1.2.3): ECDH and ECDSA
// verification. Ours, tier 0, over `Mont256`.
//
// Points are projective (X:Y:Z) and added with Renes, Costello and
// Batina's complete formulas for a = -3 (eprint 2015/1060, algorithm 4):
// one sequence of field operations for every pair of points, doubling and
// the point at infinity (0:1:0) included, so no case branches on the
// values. A scalar multiple, the only operation on a secret (the
// ephemeral private key), takes 4-bit windows from the top: four
// additions of the accumulator to itself and one of the table's entry,
// which is read by masks over all 16 entries, so no branch or memory
// index depends on the scalar. The final inversion is a fixed chain over
// the public exponent p - 2. ECDSA verification handles only public
// values and takes the same multiplication for each of its two products.

struct P256Point {
  var x: U256
  var y: U256
  var z: U256
}

enum P256Group {
  static let f = Mont256.p
  static let order = Mont256.n

  /// b, in Montgomery form.
  static let b: U256 = f.toMont([0x3BCE_3C3E_27D2_604B, 0x651D_06B0_CC53_B0F6, 0xB3EB_BD55_7698_86BC, 0x5AC6_35D8_AA3A_93E7])

  static var infinity: P256Point { P256Point(x: [0, 0, 0, 0], y: f.one, z: [0, 0, 0, 0]) }

  /// The base point, in Montgomery form.
  static var base: P256Point {
    P256Point(
      x: f.toMont([0xF4A1_3945_D898_C296, 0x7703_7D81_2DEB_33A0, 0xF8BC_E6E5_63A4_40F2, 0x6B17_D1F2_E12C_4247]),
      y: f.toMont([0xCBB6_4068_37BF_51F5, 0x2BCE_3357_6B31_5ECE, 0x8EE7_EB4A_7C0F_9E16, 0x4FE3_42E2_FE1A_7F9B]),
      z: f.one)
  }

  /// P + Q, complete (algorithm 4).
  static func add(_ p: P256Point, _ q: P256Point) -> P256Point {
    let f = P256Group.f
    var t0 = f.mul(p.x, q.x)
    var t1 = f.mul(p.y, q.y)
    var t2 = f.mul(p.z, q.z)
    var t3 = f.add(p.x, p.y)
    var t4 = f.add(q.x, q.y)
    t3 = f.mul(t3, t4)
    t4 = f.add(t0, t1)
    t3 = f.sub(t3, t4)
    t4 = f.add(p.y, p.z)
    var x3 = f.add(q.y, q.z)
    t4 = f.mul(t4, x3)
    x3 = f.add(t1, t2)
    t4 = f.sub(t4, x3)
    x3 = f.add(p.x, p.z)
    var y3 = f.add(q.x, q.z)
    x3 = f.mul(x3, y3)
    y3 = f.add(t0, t2)
    y3 = f.sub(x3, y3)
    var z3 = f.mul(b, t2)
    x3 = f.sub(y3, z3)
    z3 = f.add(x3, x3)
    x3 = f.add(x3, z3)
    z3 = f.sub(t1, x3)
    x3 = f.add(t1, x3)
    y3 = f.mul(b, y3)
    t1 = f.add(t2, t2)
    t2 = f.add(t1, t2)
    y3 = f.sub(y3, t2)
    y3 = f.sub(y3, t0)
    t1 = f.add(y3, y3)
    y3 = f.add(t1, y3)
    t1 = f.add(t0, t0)
    t0 = f.add(t1, t0)
    t0 = f.sub(t0, t2)
    t1 = f.mul(t4, y3)
    t2 = f.mul(t0, y3)
    y3 = f.mul(x3, z3)
    y3 = f.add(y3, t2)
    x3 = f.mul(t3, x3)
    x3 = f.sub(x3, t1)
    z3 = f.mul(t4, z3)
    t1 = f.mul(t3, t0)
    z3 = f.add(z3, t1)
    return P256Point(x: x3, y: y3, z: z3)
  }

  /// k * P for a 32-byte big-endian k. Constant time in k.
  static func multiply(_ point: P256Point, scalar k: [UInt8]) -> P256Point {
    var table: [P256Point] = [infinity, point]
    for i in 2..<16 { table.append(add(table[i - 1], point)) }
    var acc = infinity
    for w in 0..<64 {
      for _ in 0..<4 { acc = add(acc, acc) }
      let nibble = UInt64((k[w >> 1] >> (w & 1 == 0 ? 4 : 0)) & 15)
      var pick = P256Point(x: [0, 0, 0, 0], y: [0, 0, 0, 0], z: [0, 0, 0, 0])
      for i in 0..<16 {
        let mask = equalMask(UInt64(i), nibble)
        for j in 0..<4 {
          pick.x[j] |= table[i].x[j] & mask
          pick.y[j] |= table[i].y[j] & mask
          pick.z[j] |= table[i].z[j] & mask
        }
      }
      acc = add(acc, pick)
    }
    return acc
  }

  /// The affine coordinates (plain, not Montgomery), nil at infinity.
  static func affine(_ p: P256Point) -> (x: U256, y: U256)? {
    if Mont256.isZero(p.z) == 1 { return nil }
    var e = f.m
    e[0] &-= 2
    let zi = f.pow(p.z, e)
    return (f.fromMont(f.mul(p.x, zi)), f.fromMont(f.mul(p.y, zi)))
  }

  /// A 65-byte uncompressed point that is on the curve, nil otherwise.
  static func parse(_ bytes: [UInt8]) -> P256Point? {
    guard bytes.count == 65, bytes[0] == 4 else { return nil }
    let x = Mont256.load(Array(bytes[1..<33])), y = Mont256.load(Array(bytes[33..<65]))
    guard Mont256.less(x, f.m) == 1, Mont256.less(y, f.m) == 1 else { return nil }
    let xm = f.toMont(x), ym = f.toMont(y)
    // y^2 = x^3 - 3x + b
    let x3 = f.mul(f.square(xm), xm)
    let threeX = f.add(f.add(xm, xm), xm)
    let rhs = f.add(f.sub(x3, threeX), b)
    var diff: UInt64 = 0
    let lhs = f.square(ym)
    for i in 0..<4 { diff |= lhs[i] ^ rhs[i] }
    guard diff == 0 else { return nil }
    return P256Point(x: xm, y: ym, z: f.one)
  }
}

public enum P256 {
  /// Whether `k` is a private key: 32 bytes, in [1, n - 1].
  public static func isValidPrivateKey(_ k: [UInt8]) -> Bool {
    guard k.count == 32 else { return false }
    let v = Mont256.load(k)
    return Mont256.isZero(v) == 0 && Mont256.less(v, Mont256.n.m) == 1
  }

  /// The 65-byte uncompressed public key (04 || X || Y) of a private key, nil if it is invalid.
  public static func publicKey(privateKey: [UInt8]) -> [UInt8]? {
    guard isValidPrivateKey(privateKey),
      let a = P256Group.affine(P256Group.multiply(P256Group.base, scalar: privateKey))
    else { return nil }
    return [4] + Mont256.store(a.x) + Mont256.store(a.y)
  }

  /// The shared secret, the X coordinate of the product (SP 800-56A's Z), nil if the key or the point is invalid.
  public static func ecdh(privateKey: [UInt8], peerPublic: [UInt8]) -> [UInt8]? {
    guard isValidPrivateKey(privateKey), let q = P256Group.parse(peerPublic),
      let a = P256Group.affine(P256Group.multiply(q, scalar: privateKey))
    else { return nil }
    return Mont256.store(a.x)
  }
}

public enum ECDSAP256 {
  /// Whether (r, s) signs `digest` under `publicKey` (FIPS 186-4 §6.4.2). Only public values are handled.
  public static func verify(publicKey: [UInt8], digest: [UInt8], r: [UInt8], s: [UInt8]) -> Bool {
    func trimmed(_ b: [UInt8]) -> [UInt8]? {
      var i = 0
      while i < b.count, b[i] == 0 { i += 1 }
      return b.count - i <= 32 ? Array(b[i...]) : nil
    }
    let order = P256Group.order
    guard let q = P256Group.parse(publicKey), let rb = trimmed(r), let sb = trimmed(s) else { return false }
    let rv = Mont256.load(rb), sv = Mont256.load(sb)
    guard Mont256.isZero(rv) == 0, Mont256.less(rv, order.m) == 1, Mont256.isZero(sv) == 0,
      Mont256.less(sv, order.m) == 1
    else { return false }
    // The leftmost 256 bits of the digest, reduced mod n (n > 2^255, so once).
    let e = Mont256.reduce(Mont256.load(Array(digest.prefix(32))), top: 0, order.m)
    var exponent = order.m
    exponent[0] &-= 2
    let w = order.pow(order.toMont(sv), exponent)
    let u1 = order.fromMont(order.mul(order.toMont(e), w))
    let u2 = order.fromMont(order.mul(order.toMont(rv), w))
    let sum = P256Group.add(
      P256Group.multiply(P256Group.base, scalar: Mont256.store(u1)),
      P256Group.multiply(q, scalar: Mont256.store(u2)))
    guard let a = P256Group.affine(sum) else { return false }
    let x = Mont256.reduce(a.x, top: 0, order.m)
    return x[0] == rv[0] && x[1] == rv[1] && x[2] == rv[2] && x[3] == rv[3]
  }
}
