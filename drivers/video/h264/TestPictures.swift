// SPDX-License-Identifier: BSD-3-Clause

// Raw pictures to give an encoder, whose content is known: flat colours, a gradient, and a block that moves across
// the gradient. The decoder's pictures are compared against these by PSNR (H264Analysis), since an encoder's
// output isn't exactly the source.

public enum H264TestPictures {
  /// What kind of picture frame `frame` is: 0 and 1 flat colours, 2 the gradient, 3 and up the gradient with a block
  /// that moves right by its own width each picture.
  public enum Kind: Equatable, Sendable {
    case flat(y: UInt8, cb: UInt8, cr: UInt8)
    case gradient
    case block(x: Int)
  }

  public static let blockSize = 32
  public static let blockTop = 48
  public static let blockColour: (y: UInt8, cb: UInt8, cr: UInt8) = (235, 90, 240)

  public static func kind(_ frame: Int) -> Kind {
    switch frame {
    case 0: return .flat(y: 90, cb: 140, cr: 100)
    case 1: return .flat(y: 200, cb: 80, cr: 170)
    case 2: return .gradient
    default: return .block(x: 16 + (frame - 3) * blockSize)
    }
  }

  public static func isFlat(_ frame: Int) -> Bool {
    if case .flat = kind(frame) { return true }
    return false
  }

  /// The picture as NV12 with no padding: the luma rows, then the Cb and Cr samples interleaved.
  public static func nv12(width: Int, height: Int, frame: Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: width * height * 3 / 2)
    let cw = width / 2, ch = height / 2
    func gradientLuma(_ x: Int) -> UInt8 { UInt8(16 + x * 219 / max(width - 1, 1)) }
    func gradientCb(_ x: Int) -> UInt8 { UInt8(64 + x * 128 / max(cw - 1, 1)) }
    func gradientCr(_ y: Int) -> UInt8 { UInt8(192 - y * 128 / max(ch - 1, 1)) }
    let k = kind(frame)
    for y in 0..<height {
      for x in 0..<width {
        switch k {
        case .flat(let l, _, _): out[y * width + x] = l
        case .gradient: out[y * width + x] = gradientLuma(x)
        case .block(let bx):
          let inside = x >= bx && x < bx + blockSize && y >= blockTop && y < blockTop + blockSize
          out[y * width + x] = inside ? blockColour.y : gradientLuma(x)
        }
      }
    }
    for y in 0..<ch {
      for x in 0..<cw {
        let cb: UInt8, cr: UInt8
        switch k {
        case .flat(_, let b, let r):
          cb = b
          cr = r
        case .gradient:
          cb = gradientCb(x)
          cr = gradientCr(y)
        case .block(let bx):
          let inside = x * 2 >= bx && x * 2 < bx + blockSize && y * 2 >= blockTop && y * 2 < blockTop + blockSize
          cb = inside ? blockColour.cb : gradientCb(x)
          cr = inside ? blockColour.cr : gradientCr(y)
        }
        out[width * height + y * width + 2 * x] = cb
        out[width * height + y * width + 2 * x + 1] = cr
      }
    }
    return out
  }
}
