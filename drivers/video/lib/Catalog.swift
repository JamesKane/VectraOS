// SPDX-License-Identifier: BSD-3-Clause

// The two devices of the class today (D207): the software host's, whose one
// codec is the test codec, and the engine's, whose codecs are the firmware
// images the board ships.

public enum VideoCatalog {
  /// What a client of the software host may hold of its memory.
  public static let softBudget = 512 * 1024
  /// What an open session holds before it starts (its queues and tables).
  public static let softSession = 64 * 1024

  /// The software host's device: `vxrle` both ways, over nv12.
  public static func software(budget: Int = softBudget) -> VideoDeviceSpec {
    VideoDeviceSpec(
      name: "soft",
      catalog: [
        CodecEntry(name: TestCodecEngine.name, direction: .decode, formats: [.nv12],
                   maxWidth: TestCodecEngine.maxSide, maxHeight: TestCodecEngine.maxSide),
        CodecEntry(name: TestCodecEngine.name, direction: .encode, formats: [.nv12],
                   maxWidth: TestCodecEngine.maxSide, maxHeight: TestCodecEngine.maxSide),
      ],
      make: { name, _ in VideoText.same(name, TestCodecEngine.name) ? TestCodecEngine() : nil },
      budget: budget, sessionBytes: softSession)
  }

  /// A firmware image's codec and direction: `h264dec` is `h264` decoding.
  public static func parseImage(_ image: String) -> (codec: String, direction: VideoDirection)? {
    let b = Array(image.utf8)
    guard b.count > 3 else { return nil }
    let suffix = String(decoding: b[(b.count - 3)...], as: UTF8.self)
    guard let d = VideoDirection.named(suffix) else { return nil }
    return (String(decoding: b[..<(b.count - 3)], as: UTF8.self), d)
  }

  /// What a client of the engine's host may hold of its memory: a decoder's
  /// frame pool and the firmware's own pages are large, so the budget is.
  public static let engineBudget = 512 * 1024 * 1024
  /// What an engine session holds from `clone`: its page tables, queues and print buffer.
  public static let engineSession = 1024 * 1024

  /// The engine's device over the firmware images it has (`h264dec` ...): each
  /// is a codec the class lists, which a session can be made of and set up,
  /// and which `start` refuses until the host runs it. `ready` says whether
  /// the engine came up; `lsids` and `cores` are what it reported. `makeEngine` makes the engine of a firmware image where
  /// the host runs it (and says whether the engine is up); without it the codecs refuse to start.
  public static func engine(images: [String], lsids: Int, cores: Int, ready: @escaping @Sendable () -> Bool,
                            budget: Int = engineBudget,
                            makeEngine: (@Sendable (String, Bool) -> SessionEngine)? = nil) -> VideoDeviceSpec {
    var catalog: [CodecEntry] = []
    for image in images {
      guard let (codec, d) = parseImage(image) else { continue }
      catalog.append(CodecEntry(name: codec, direction: d,
                                formats: d == .decode ? [.nv12, .p010, .afbcNV12] : [.nv12, .p010]))
    }
    return VideoDeviceSpec(
      name: "vpu", catalog: catalog,
      make: { codec, d in
        for image in images {
          if let (c, dir) = parseImage(image), VideoText.same(c, codec), dir == d {
            if let makeEngine { return makeEngine(image, ready()) }
            return FirmwareEngine(image: image, ready: ready())
          }
        }
        return nil
      },
      lsids: lsids, cores: cores, budget: budget, sessionBytes: engineSession, ready: ready)
  }
}
