// SPDX-License-Identifier: BSD-3-Clause

// Arm China's Linlon-D6 display engine, which is Arm's Mali-D71 design
// (chinese-wall's linlon-dpu): a global control unit (GCU) at offset 0, then blocks of
// 0x200 bytes that each say what they are. bin/linlon only flips, so it
// needs few of them: which pipeline firmware left scanning out, that
// pipeline's enabled layer and its buffer, the timing controller's mode,
// and the GCU's configuration-valid latch and its interrupt. A mode set
// (D146) builds the pipeline's data path again (chinese-wall's
// linlon-dpu 03 §3.6-3.8, 06 §6.4): one layer into the compositor, the
// image processor, the timing controller.

/// Registers, as offsets in the engine's window or in a block.
public enum D71 {
  public static let blockSize = 0x200
  /// Where the GCU's own blocks end and the engine's window does.
  public static let windowSize = 0x20000

  // The GCU.
  public static let archID = 0x000
  public static let coreID = 0x004
  /// Bits 0-7 the blocks (the GCU and reserved ones among them), 8-10 the pipelines.
  public static let coreInfo = 0x008
  /// Written 1: the pipeline's shadowed registers latch at its next frame.
  public static let configValid0 = 0x0D4
  public static let configValid1 = 0x0D8

  // Every block.
  public static let blockInfo = 0x000
  public static let irqRawStatus = 0x0A0
  public static let irqClear = 0x0A4
  public static let irqMask = 0x0A8
  public static let status = 0x0B0
  public static let control = 0x0D0

  // A layer.
  public static let layerFormat = 0x0D8
  public static let layerInSize = 0x0E0
  public static let p0Low = 0x100
  public static let p0High = 0x104
  public static let p0Stride = 0x108
  public static let layerEnable: UInt32 = 1

  // The timing controller (BS).
  public static let activeSize = 0x0E0
  public static let hIntervals = 0x0E4
  public static let vIntervals = 0x0E8
  public static let sync = 0x0EC
  public static let progLine = 0x0D4
  public static let prefetchLine = 0x0D8
  /// BS_CONTROL: enabled, video mode (continuous timing).
  public static let bsEnable: UInt32 = 1 << 0
  public static let bsVideoMode: UInt32 = 1 << 1
  /// BS_SYNC: each sync active high.
  public static let hSyncPositive: UInt32 = 1 << 12
  public static let vSyncPositive: UInt32 = 1 << 28

  // A block's inputs (INPUT_ID<i>): 0 disconnects.
  public static func inputID(_ i: Int) -> Int { 0x080 + 4 * i }
  /// A block's id as another's input: its BLOCK_INFO's type and instance.
  public static func asInput(_ blockInfo: UInt32) -> UInt32 { blockInfo & 0xFFF0 }

  // The compositor (CU), five inputs blended bottom up.
  public static let cuSize = 0x0D4
  public static let cuBackground = 0x0DC
  public static func cuInputSize(_ n: Int) -> Int { 0x0E0 + 0x10 * n }
  public static func cuInputOffset(_ n: Int) -> Int { 0x0E4 + 0x10 * n }
  public static func cuInputControl(_ n: Int) -> Int { 0x0E8 + 0x10 * n }
  /// CU_INPUT<n>_CONTROL: enabled, pixel alpha ignored, plane alpha 0xFF.
  public static let cuInputOpaque: UInt32 = 0xFF03
  /// Disabled, with plane alpha 0xFF (03 §3.6).
  public static let cuInputOff: UInt32 = 0xFF00

  // The image processor (IPS).
  public static let ipsSize = 0x0D4
  public static let ipsDepth = 0x0D8

  /// A layer's alpha expansion map, as written at discovery (03 §3.2).
  public static let layerAlphaMap = 0x0E4
  public static let alphaMapValue: UInt32 = 0xFFAA_5500
  /// GCU_CONTROL's operating mode, bits 2:0: 0 inactive, 3 display 0, 4 display 1.
  public static let modeMask: UInt32 = 7

  /// The GCU's interrupts: pipeline 0's and 1's configuration latched.
  public static let cval0: UInt32 = 1 << 0
  public static let cval1: UInt32 = 1 << 1
  /// An output unit's: its programmed line reached, once a frame.
  public static let douPL0: UInt32 = 1 << 13

  /// LAYER_FORMAT's id for XRGB8888 (group 2, format 0): 32-bit
  /// pixels 0x00RRGGBB little endian, the display class's.
  public static let xrgb8888: UInt32 = 2 << 3
  public static let argb8888: UInt32 = 1 << 3

  /// CORE_ID's product (bits 16-31), of the parts with the D71's
  /// registers: the name it goes by, if one.
  public static func productName(coreID: UInt32) -> String? {
    switch coreID >> 16 {
    case 0x0071: "Mali-D71"
    case 0x0032: "Mali-D32"
    case 0x0060: "Linlon-D6"
    default: nil
    }
  }

  /// What the GCU's status says the engine is doing (bits 0-2).
  public static func modeName(_ status: UInt32) -> String {
    switch status & 7 {
    case 0: "inactive"
    case 1: "TBU connected"
    case 2: "TBU disconnected"
    case 3: "output 0 active"
    case 4: "output 1 active"
    case 5: "outputs 0 and 1 active"
    default: "mode \(status & 7)"
    }
  }

  /// The pipeline the GCU's status says scans out, if any (output 0's
  /// where both do).
  public static func livePipeline(gcuStatus: UInt32) -> Int? {
    switch gcuStatus & 7 {
    case 3, 5: 0
    case 4: 1
    default: nil
    }
  }

  public static func formatName(_ f: UInt32) -> String {
    switch f {
    case xrgb8888: "XRGB8888"
    case argb8888: "ARGB8888"
    case 2 << 3 | 1: "XBGR8888"
    case 1 << 3 | 1: "ABGR8888"
    default: "format \(f)"
    }
  }
}

/// A block's BLOCK_INFO: its type (bits 8-15) and id (bits 4-7).
public struct BlockInfo: Equatable, Sendable {
  public let raw: UInt32
  public init(_ raw: UInt32) { self.raw = raw }
  public var type: UInt32 { raw >> 8 & 0xFF }
  public var id: Int { Int(raw >> 4 & 0xF) }

  public static let layer: UInt32 = 0x10
  public static let writeback: UInt32 = 0x11
  public static let compositor: UInt32 = 0x02
  public static let outputUnit: UInt32 = 0x03
  public static let splitter: UInt32 = 0x20
  public static let scaler: UInt32 = 0x21
  public static let merger: UInt32 = 0x22
  public static let processor: UInt32 = 0x30
  public static let timing: UInt32 = 0x31
  public static let reserved: UInt32 = 0xFF

  /// How many INPUT_ID registers a block has, which its type fixes (02 §2.2): not the count in its PIPELINE_INFO, which is of the
  /// sources one may select. The engine refuses an access to one a block doesn't have, which ends the driver that made it.
  public static func inputs(_ type: UInt32) -> Int {
    switch type {
    case compositor: 5
    case merger, processor: 2
    case writeback, scaler, splitter: 1
    default: 0
    }
  }
  /// Their registers' offsets in the block.
  public static func inputRegisters(_ type: UInt32) -> [Int] { (0..<inputs(type)).map { D71.inputID($0) } }
}

/// A block that a mode set's path leaves out: a scaler, the splitter or the merger.
public struct Bypassed: Equatable, Sendable {
  public var offset: Int
  public var type: UInt32
  public init(offset: Int, type: UInt32) {
    self.offset = offset
    self.type = type
  }

  /// What turns it off: its control and each of its inputs 0.
  public var off: [Int] { [offset + D71.control] + BlockInfo.inputRegisters(type).map { offset + $0 } }
}

/// Where the blocks a flip needs are, by pipeline.
public struct Layout: Equatable, Sendable {
  /// Each layer (not writeback): its pipeline, its index there, and its offset.
  public var layers: [Layer] = []
  /// Each pipeline's output unit and timing controller, by pipeline.
  public var outputUnits: [Int?] = [nil, nil]
  public var timing: [Int?] = [nil, nil]
  /// Each pipeline's compositor and image processor.
  public var compositors: [Int?] = [nil, nil]
  public var processors: [Int?] = [nil, nil]
  /// Each pipeline's scalers, splitter and merger: off in a mode set's path.
  public var scalers: [[Bypassed]] = [[], []]
  public var others: [[Bypassed]] = [[], []]

  public struct Layer: Equatable, Sendable {
    public var pipeline: Int
    public var index: Int
    public var offset: Int
    public init(pipeline: Int, index: Int, offset: Int) {
      self.pipeline = pipeline
      self.index = index
      self.offset = offset
    }
  }

  public init() {}

  /// The blocks after the GCU, `blocks` of them in all (CORE_INFO's count,
  /// the GCU's own included), each read through `read` at its offset;
  /// reserved blocks skipped.
  public static func scan(blocks: Int, read: (Int) -> UInt32) -> Layout {
    var out = Layout()
    var i = 1
    while i < blocks, (i + 1) * D71.blockSize <= D71.windowSize {
      let offset = i * D71.blockSize
      let info = BlockInfo(read(offset))
      switch info.type {
      case BlockInfo.layer:
        // Four layers a pipeline: ids 0-3 pipeline 0's, 4-7 pipeline 1's.
        out.layers.append(Layer(pipeline: info.id / 4, index: info.id % 4, offset: offset))
      case BlockInfo.outputUnit where info.id < 2:
        out.outputUnits[info.id] = offset
      case BlockInfo.timing where info.id < 2:
        out.timing[info.id] = offset
      case BlockInfo.compositor where info.id < 2:
        out.compositors[info.id] = offset
      case BlockInfo.processor where info.id < 2:
        out.processors[info.id] = offset
      case BlockInfo.scaler where info.id < 4:
        // Two a pipeline: ids 0-1 pipeline 0's.
        out.scalers[info.id / 2].append(Bypassed(offset: offset, type: info.type))
      case BlockInfo.splitter where info.id < 2, BlockInfo.merger where info.id < 2:
        out.others[info.id].append(Bypassed(offset: offset, type: info.type))
      default:
        break
      }
      i += 1
    }
    return out
  }
}

/// The mode a timing controller runs: its active size and its intervals.
public struct Timing: Equatable, Sendable {
  public var width: UInt32
  public var height: UInt32
  public var hFrontPorch: UInt32, hBackPorch: UInt32, hSync: UInt32
  public var vFrontPorch: UInt32, vBackPorch: UInt32, vSync: UInt32

  /// From BS_ACTIVESIZE, BS_HINTERVALS, BS_VINTERVALS and BS_SYNC.
  public init(activeSize: UInt32, hIntervals: UInt32, vIntervals: UInt32, sync: UInt32) {
    width = activeSize & 0x1FFF
    height = activeSize >> 16 & 0x1FFF
    hFrontPorch = hIntervals & 0xFFF
    hBackPorch = hIntervals >> 16 & 0x3FF
    vFrontPorch = vIntervals & 0x3FFF
    vBackPorch = vIntervals >> 16 & 0xFF
    hSync = sync & 0x3FF
    vSync = sync >> 16 & 0xFF
  }

  /// Whether these can be a mode's: every part of it is there, as in registers that were set and not reset since.
  public var isMode: Bool { width > 0 && height > 0 && hFrontPorch > 0 && hSync > 0 && vFrontPorch > 0 && vSync > 0 }

  public var hTotal: UInt32 { width + hFrontPorch + hSync + hBackPorch }
  public var vTotal: UInt32 { height + vFrontPorch + vSync + vBackPorch }

  /// The mode's edges, as an EDID's timing gives them: active, sync start, sync end, total.
  public var h: (UInt32, UInt32, UInt32, UInt32) { (width, width + hFrontPorch, width + hFrontPorch + hSync, hTotal) }
  public var v: (UInt32, UInt32, UInt32, UInt32) { (height, height + vFrontPorch, height + vFrontPorch + vSync, vTotal) }

  public var text: String {
    "\(width)x\(height), total \(hTotal)x\(vTotal) (h \(hFrontPorch)/\(hSync)/\(hBackPorch), "
      + "v \(vFrontPorch)/\(vSync)/\(vBackPorch))"
  }

  /// The timing controller's registers for a mode (06 §6.4.2): its active
  /// size, its intervals and its syncs, `hPositive` and `vPositive` the
  /// syncs as driven. Nil where a field can't hold the mode (the hardware
  /// would truncate it).
  public static func registers(hActive: UInt32, hSyncStart: UInt32, hSyncEnd: UInt32, hTotal: UInt32,
                               vActive: UInt32, vSyncStart: UInt32, vSyncEnd: UInt32, vTotal: UInt32,
                               hPositive: Bool, vPositive: Bool)
    -> (activeSize: UInt32, hIntervals: UInt32, vIntervals: UInt32, sync: UInt32)?
  {
    guard hActive > 0, hActive < hSyncStart, hSyncStart < hSyncEnd, hSyncEnd <= hTotal, vActive > 0,
      vActive < vSyncStart, vSyncStart < vSyncEnd, vSyncEnd <= vTotal
    else { return nil }
    let hFront = hSyncStart - hActive, hSync = hSyncEnd - hSyncStart, hBack = hTotal - hSyncEnd
    let vFront = vSyncStart - vActive, vSync = vSyncEnd - vSyncStart, vBack = vTotal - vSyncEnd
    guard hActive <= 4096, vActive <= 4096, hFront <= 4095, hBack <= 1023, hSync <= 1023, vFront <= 16383,
      vBack <= 255, vSync <= 255
    else { return nil }
    return (hActive | vActive << 16, hFront | hBack << 16, vFront | vBack << 16,
            hSync | vSync << 16 | (hPositive ? D71.hSyncPositive : 0) | (vPositive ? D71.vSyncPositive : 0))
  }
}

/// What the timing controller holds: its mode's registers, and its control.
public struct HeldTiming: Equatable, Sendable {
  public var activeSize: UInt32, hIntervals: UInt32, vIntervals: UInt32, sync: UInt32, control: UInt32
  public init(activeSize: UInt32, hIntervals: UInt32, vIntervals: UInt32, sync: UInt32, control: UInt32) {
    self.activeSize = activeSize
    self.hIntervals = hIntervals
    self.vIntervals = vIntervals
    self.sync = sync
    self.control = control
  }

  static var polarity: UInt32 { D71.hSyncPositive | D71.vSyncPositive }

  /// Whether the syncs run in the polarity of `other`, a sync register.
  public func samePolarity(_ other: UInt32) -> Bool { (sync ^ other) & Self.polarity == 0 }

  /// Why the timing that runs isn't the one a mode asks for, or nil where it is and may be kept (08 §8.5): `mode` is the mode's
  /// registers (`Timing.registers`), `clock` its pixel clock in kHz, and `rate` what the pixel clock runs at in Hz, nil where that
  /// can't be read. The size, the porches and the syncs' widths decide, and the controller must run plain: enabled, video mode, one
  /// pixel a clock. The syncs' polarity doesn't (`samePolarity`): the engine and the transmitter agree on the one that runs, and
  /// keeping it changes neither. The clock may be half a percent off either way: VESA's usual
  /// tolerance, not a figure of the spec, which only has the vendor compare the size and the porches.
  public func differs(from mode: (activeSize: UInt32, hIntervals: UInt32, vIntervals: UInt32, sync: UInt32), clock: UInt32, rate: UInt32?)
    -> String?
  {
    if control != D71.bsEnable | D71.bsVideoMode { return "the timing controller doesn't run, or not plainly" }
    if activeSize != mode.activeSize { return "another size runs" }
    if hIntervals != mode.hIntervals || vIntervals != mode.vIntervals { return "other porches run" }
    if (sync ^ mode.sync) & ~Self.polarity != 0 { return "other syncs run" }
    guard let rate else { return "the pixel clock can't be read" }
    let wanted = UInt64(clock) * 1000, has = UInt64(rate)
    let off = has > wanted ? has - wanted : wanted - has
    return off * 200 > wanted ? "the pixel clock runs at \(rate / 1000) kHz, for \(clock)" : nil
  }
}

/// A mode set's steps, in their order.
public enum ModeStep: Sendable {
  case stream, path, timing, clock, reset, build, start

  /// What is said before it is done.
  public var text: String {
    switch self {
    case .stream: "the stream is stopped"
    case .path: "the layers, compositor, scalers, splitter and merger go off"
    case .timing: "the image processor and the timing go off"
    case .clock: "the pixel clock is set"
    case .reset: "ip_reset is pulsed"
    case .build: "the path is built"
    case .start: "the stream is started"
    }
  }
}

/// An `HV_SIZE`: width in 12:0, height in 28:16.
public func hvSize(_ width: UInt32, _ height: UInt32) -> UInt32 { width & 0x1FFF | (height & 0x1FFF) << 16 }

/// Whether RSTL's `index` on the S5 reset controller is an engine's
/// `ip_reset`: 19 + n (CIX's SKY1_DPU_RESETn_N), which sky1-reset(3)
/// pulses (linlon-dpu 08 §8.4).
public func isIpReset(index: UInt32) -> Bool { (19...23).contains(index) }

/// A refresh in millihertz from `frames` frames over `nanoseconds`.
public func refresh(frames: Int, nanoseconds: Int64) -> UInt32 {
  guard frames > 0, nanoseconds > 0 else { return 0 }
  return UInt32(clamping: (Int64(frames) * 1_000_000_000_000 + nanoseconds / 2) / nanoseconds)
}

/// Why no register of the engine may be read, by what `/dev/acpi/power` says (devmgr(8)), or nil where it is on: a read
/// of an engine without power stops the machine, so anything but a plain `on` leaves it alone.
public func leftAlone(power text: String) -> String? {
  var word: [UInt8] = []
  for b in text.utf8 where b != 0x0A { word.append(b) }
  if word == Array("on".utf8) { return nil }
  return word == Array("off".utf8)
    ? "off: its power resource is off, so firmware didn't light it; no register is read"
    : "power unknown: nothing says that its power resources are on; no register is read"
}

/// What a probe found of an engine: one without power; one with no mode set, which reads no memory; one of which it
/// can't be told whether it is scanning out; or the one that is.
public enum Found: Sendable { case dark, idle, unknown, live }

/// Whether linlon may answer its clients, after which devmgr lets the memory of the linlon before it go (devmgr(8)).
/// Where there was one, its last image may be what the engine reads: `replace` puts another in its place, and says
/// whether the engine has latched it. Without that, or where nobody can say what the engine reads, that memory is kept.
public func mayAnswer(startedAgain: Bool, _ found: Found, replace: () -> Bool) -> Bool {
  guard startedAgain else { return true }
  switch found {
  case .dark, .idle: return true
  case .unknown: return false
  case .live: return replace()
  }
}

/// Whether the configuration just made valid has latched, by the engine's own word: `cval` in its raw status, looked at after each
/// interrupt and once more at the deadline. `wait` is until an interrupt, and says whether one came; `clear` is given what was
/// read, and whether an interrupt is to be acknowledged. `interrupt` is whether the latch's came.
public func confirmLatch(_ cval: UInt32, wait: () -> Bool, raw: () -> UInt32, clear: (UInt32, Bool) -> Void, expired: () -> Bool)
  -> (latched: Bool, interrupt: Bool)
{
  while true {
    let fired = wait()
    let status = raw()
    clear(status, fired)
    if status & cval != 0 { return (true, fired) }
    // At the deadline, however often other units' interrupts fire.
    if !fired || expired() { return (false, false) }
  }
}
