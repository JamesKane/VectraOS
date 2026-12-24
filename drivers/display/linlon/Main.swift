// SPDX-License-Identifier: BSD-3-Clause

// bin/linlon (linlon(3)): a Linlon-D6 display engine's driver host (the
// CIX Sky1's CIXH5010, five of them), serving the display class
// (`DisplayDeviceIPC.Display`): the engine firmware left scanning out,
// its layer flipped between a client's images, and its mode set to
// another the monitor and the link carry (lib/Linlon.swift).
//
// - Before any engine register is read, its power resource must be on
//   (/dev/acpi/power, its _STA as devmgr reads it): an engine firmware
//   didn't light is left alone, with no outputs.
// - The probe: CORE_ID a part with the D71's registers, the GCU in an
//   active mode, the live pipeline's enabled layer, its buffer and
//   format, its data path (compositor, image processor) and the timing
//   controller's mode, and the refresh, measured over the output unit's
//   once-a-frame interrupt.
// - makeImage: memory the engine can scan out, one run of addresses, since
//   nothing translates its reads, and cached by no mapping, since it doesn't
//   snoop; present (and show, and flush of the shown image) points the layer
//   at the image, sets the GCU's configuration-valid bit and waits for the latch
//   at the next frame, so it returns once its frame is the one being
//   scanned out. show of 0 puts firmware's buffer back.
// - An image and the output are their connections' (Session.swift), and a
//   detached image stays the device's until the engine can't be reading it.
// - Told to stop, it puts firmware's buffer back (HostShutdown).
// - The modes are the monitor's (its EDID, through the transmitter's
//   link) that the link and one pixel a clock carry. A mode set (D146,
//   linlon-dpu 08 §8.5): the transmitter's stream stopped; the pipeline
//   disabled in two latches; the GCU inactive; the pixel clock gated, set
//   and ungated through /dev/scmi; ip_reset pulsed (through the reset
//   controller's driver, sky1-reset(3), D167); the GCU active again and the path
//   built anew, one layer into the compositor over black, the image
//   processor, the timing; then the stream started for the new timing,
//   the link trained at another rate where it must be. Where the mode's
//   timing is the one that runs, only the path in front of it changes, in
//   one latch, and the picture never stops (08 §8.5). Each step is said
//   before it is done: an access the engine refuses ends the program.
// - Started again and finding the path down (it ended in a mode set), it
//   sets the monitor's preferred mode over a black image of its own.
//
// Its tree: `status`, `ctl` (`mode WxH[@HZ]`), and `display`.

import CroiMMIO
import DisplayDevice
import DriverHost
import IPC
import Node
import Sys

struct ProbeStop: Error {
  let text: String
  var found = Found.unknown
}

func hexText(_ v: UInt64, digits: Int = 8) -> String {
  let d = Array("0123456789abcdef".utf8)
  var out: [UInt8] = Array("0x".utf8)
  for i in stride(from: digits - 1, through: 0, by: -1) { out.append(d[Int(v >> UInt64(4 * i) & 0xF)]) }
  return String(decoding: out, as: UTF8.self)
}

func textLines(_ text: String) -> [[UInt8]] { text.utf8.split(separator: 0x0A).map { Array($0) } }

func words(_ line: [UInt8]) -> [[UInt8]] { line.split(separator: 0x20).map { Array($0) } }

func number(_ w: [UInt8]) -> UInt32? { UInt32(String(decoding: w, as: UTF8.self)) }

/// Writes `line` to `path`, which must take it.
func command(_ ns: Namespace, _ path: String, _ line: String) -> Bool {
  guard var f = try? ns.open(path) else { return false }
  let bytes = Array((line + "\n").utf8)
  return (try? f.write(offset: 0, bytes)) == UInt32(bytes.count)
}

/// The syncs' polarity as the timing controller drives them: inverted,
/// as firmware drives them (the transmitter tells
/// the sink the mode's own).
let invertSyncs = true

/// An image: its row stride, and its memory, the engine's to read while this lives.
final class Image {
  let id: UInt32
  let width: UInt32
  let height: UInt32
  let rowBytes: UInt32
  let pages: AttachedMemory
  /// The first page's device address; the others follow it.
  let bus: UInt64
  init(id: UInt32, width: UInt32, height: UInt32, rowBytes: UInt32, pages: AttachedMemory, bus: UInt64) {
    self.id = id
    self.width = width
    self.height = height
    self.rowBytes = rowBytes
    self.pages = pages
    self.bus = bus
  }
}

/// What firmware left in the layer, put back by show of 0.
struct Saved {
  var low: UInt32, high: UInt32, stride: UInt32, format: UInt32
  var width: UInt32, height: UInt32
}

/// The live pipeline's blocks, by offset in the engine's window.
struct Blocks {
  var pipeline: Int
  /// The layer firmware showed, and all the pipeline's.
  var layer: Int
  var layers: [Int]
  var compositor: Int?, processor: Int?, timing: Int, outputUnit: Int
  /// Scalers, splitter and merger: off once a mode is set.
  var others: [Bypassed]
  /// The timing controller's programmed and prefetch lines, firmware's.
  var lines: (prog: UInt32, prefetch: UInt32) = (4, 5)
}

/// The engine's own channel to its transmitter's link, for calls (the
/// follower's thread has its own, for events). The engine's driver owns the
/// link from its connection: a `start` of no timing, which is refused,
/// takes it.
final class LinkControl: @unchecked Sendable {
  let ns: Namespace
  /// The dispatcher's calls, and the follower's reconnect.
  let lock = Lock()
  var client: DisplayLinkIPC.LinkClient?

  init(_ ns: Namespace) {
    self.ns = ns
    lock.withLock { connect() }
  }

  /// A channel opened anew, and the link taken on it. The lock is held.
  func connect() {
    client = nil
    guard let ch = try? ns.connect("/dev/link/link") else { return }
    client = DisplayLinkIPC.LinkClient(channel: ch)
    _ = try? client?.start(timing: DisplayLinkIPC.Timing(clock: 0, hActive: 0, hSyncStart: 0, hSyncEnd: 0, hTotal: 0,
                                                         vActive: 0, vSyncStart: 0, vSyncEnd: 0, vTotal: 0, flags: 0))
  }

  /// The transmitter's driver started again.
  func reconnect() { lock.withLock { connect() } }

  func edid() -> [UInt8] { lock.withLock { (try? client?.edid()) ?? [] } }
  func capacity() -> UInt32 { lock.withLock { (try? client?.capacity()) ?? 0 } }
  func stop() { lock.withLock { _ = try? client?.stop() } }
  /// Nil if it started, else why not.
  func start(_ t: DisplayLinkIPC.Timing) -> String? {
    lock.withLock {
      do throws(IPCError<DisplayLinkIPC.LinkError>) {
        guard client != nil else { return "the link didn't answer" }
        try client?.start(timing: t)
        return nil
      } catch {
        switch error {
        case .remote(.noSink): return "no monitor"
        case .remote(.tooFast): return "no link carries it"
        case .remote(.invalid): return "the transmitter refused the timing"
        case .remote(.trainingFailed): return "no link trained"
        case .transport, .wire: return "the link didn't answer"
        }
      }
    }
  }
}

extension ModeTiming {
  /// It as the transmitter takes it, at `clock` kHz.
  func link(clock: UInt32) -> DisplayLinkIPC.Timing {
    DisplayLinkIPC.Timing(clock: clock, hActive: hActive, hSyncStart: hSyncStart, hSyncEnd: hSyncEnd, hTotal: hTotal,
                          vActive: vActive, vSyncStart: vSyncStart, vSyncEnd: vSyncEnd, vTotal: vTotal,
                          flags: (hPositive ? 1 : 0) | (vPositive ? 2 : 0))
  }
}

/// What a mode set did, and the first step it couldn't.
struct Steps {
  var said: [String] = []
  var failed: String?
  mutating func add(_ ok: Bool, _ done: String, _ not: String) {
    said.append(ok ? done : not)
    if !ok && failed == nil { failed = not }
  }
}

/// How a mode set reaches what isn't the engine's: the pixel clock
/// (SCMI), the reset controller's driver (D167), and the link.
struct ModeSetting {
  var ns: Namespace
  var pixelClock: UInt32
  /// The service of the reset controller's driver, and the engine's
  /// `ip_reset` on it.
  var resetProvider: String
  var resetIndex: UInt32
}

/// The live engine, as the dispatcher's thread drives it.
@safe final class Engine: DisplayEngine, @unchecked Sendable {
  /// Who holds output 0 (Session.swift).
  var holders = Holders(1)
  /// What the engine may be reading, and the images detached while it may
  /// still be reading them: kept until a later configuration latches.
  var reading = Reading(0)
  var retired: [Image] = []
  let regs: Registers
  let irq: InterruptPort
  let blocks: Blocks
  var width: UInt32, height: UInt32
  var refresh: UInt32
  /// What show of 0 puts back: firmware's buffer, or `resting`.
  var saved: Saved
  /// A linlon started again's own black image.
  var resting: AttachedMemory?
  let stream: Handle
  /// Held while the path is changed, by the dispatcher's thread or by the
  /// one that stops the engine.
  let turn = Locked(false)
  let link = LinkState()
  var control: LinkControl?
  var setting: ModeSetting?
  /// The mode set, once one is: the path is then the engine's own, and an
  /// image of any size is shown from the top left.
  var mode: ModeTiming?
  /// The timing firmware left, and its syncs as driven: the mode to go back to before one is set.
  var firmware: (timing: Timing, hPositive: Bool, vPositive: Bool)?
  /// The linlon before ended with the path taken down.
  var down = false
  /// Whether the last mode set's new path latched: from then on the engine reads what the layer was given, and nothing before it.
  var pathLatched = false
  /// Whether the transmitter sends the engine's pixels, as far as this driver has had it: firmware leaves it so.
  var streaming = true
  var modeSets = 0, lastModeSet = ""
  var images: [Image] = []
  var nextID: UInt32 = 1
  var shown: UInt32 = 0
  var flips = 0, latched = 0, missedInterrupts = 0, timeouts = 0, refused = 0
  /// When the last commit's latch interrupt came (0: it never did).
  var latchedAt: Int64 = 0

  init(regs: consuming Registers, irq: consuming InterruptPort, blocks: Blocks, width: UInt32, height: UInt32,
       refresh: UInt32, saved: Saved, stream: consuming Handle)
  {
    self.regs = regs
    self.irq = irq
    self.blocks = blocks
    self.width = width
    self.height = height
    self.refresh = refresh
    self.saved = saved
    self.stream = stream
  }

  var pipeline: Int { blocks.pipeline }
  var layer: Int { blocks.layer }
  var configValid: Int { pipeline == 0 ? D71.configValid0 : D71.configValid1 }
  var cval: UInt32 { pipeline == 0 ? D71.cval0 : D71.cval1 }

  /// Sets the configuration valid and waits for the latch: the GCU's
  /// interrupt, or its raw status at the deadline (100 ms, six frames at
  /// 60 Hz). Whether it latched.
  @discardableResult func commit() -> Bool {
    // A latch that came late for an earlier commit isn't this one's.
    let stale = regs.load32(D71.irqRawStatus) & cval
    if stale != 0 { regs.store32(D71.irqClear, stale) }
    regs.store32(configValid, 1)
    latchedAt = 0
    let deadline = Clock.monotonic() + 100_000_000
    let r = confirmLatch(cval, wait: {
      guard let at = try? irq.wait(deadline: deadline) else { return false }
      latchedAt = at
      return true
    }, raw: { regs.load32(D71.irqRawStatus) }, clear: { raw, fired in
      if raw != 0 { regs.store32(D71.irqClear, raw) }
      if fired { try? irq.ack() }
    }, expired: { Clock.monotonic() >= deadline })
    if r.latched && !r.interrupt { missedInterrupts += 1 }
    if !r.interrupt { latchedAt = 0 }
    return r.latched
  }

  /// The engine's turn to change its path, taken or given back. Once `stop` has it, it is never given back.
  func take() -> Bool { turn.withLock { let free = !$0; $0 = true; return free } }
  func give() { turn.withLock { $0 = false } }

  /// Before this host ends: firmware's buffer back on the layer, so that nothing reads an image's memory after it. A
  /// mode set under way is waited for, half a second at most.
  func stop() {
    let deadline = Clock.monotonic() + 500_000_000
    while !take() {
      guard Clock.monotonic() < deadline else { return print("linlon: stopped while its path was being changed: the last image is still scanned out") }
      sleep(until: Clock.monotonic() + 1_000_000)
    }
    guard reading.ids != [0] else { return }
    if !pointLayer(id: 0, saved) { print("linlon: firmware's buffer didn't latch: the last image may still be scanned out") }
  }

  /// Lets go of what was detached and the engine no longer reads.
  func reap() { retired.removeAll { !reading.mayRead($0.id) } }

  /// Points the layer at `low`/`high`, image `id`'s (0: firmware's buffer),
  /// and latches it, the layer (and, once the path is the engine's, the
  /// compositor's input) the image's size up to the mode's. Whether it
  /// latched.
  func latch(id: UInt32, _ s: Saved) -> Bool {
    guard take() else { return false }  // the driver is stopping
    defer { give() }
    return pointLayer(id: id, s)
  }

  func pointLayer(id: UInt32, _ s: Saved) -> Bool {
    regs.store32(layer + D71.p0Low, s.low)
    regs.store32(layer + D71.p0High, s.high)
    regs.store32(layer + D71.p0Stride, s.stride)
    regs.store32(layer + D71.layerFormat, s.format)
    if mode != nil, let cu = blocks.compositor {
      let size = hvSize(min(s.width, width), min(s.height, height))
      regs.store32(layer + D71.layerInSize, size)
      regs.store32(cu + D71.cuInputSize(0), size)
    }
    flips += 1
    let done = commit()
    if done { latched += 1 } else { timeouts += 1 }
    reading.latched(id, done: done)
    reap()
    return done
  }

  /// The image on the layer, from the next frame.
  func latch(_ img: Image) -> Bool {
    latch(id: img.id, layerOf(img))
  }

  /// What the layer holds to show an image.
  func layerOf(_ img: Image) -> Saved {
    Saved(low: UInt32(truncatingIfNeeded: img.bus), high: UInt32(truncatingIfNeeded: img.bus >> 32), stride: img.rowBytes,
          format: D71.xrgb8888, width: img.width, height: img.height)
  }

  /// Firmware's buffer on the layer.
  func latchSaved() -> Bool {
    latch(id: 0, saved)
  }

  /// The monitor's modes the engine and the link carry: one pixel a clock
  /// (up to 600 MHz), the timing controller's fields, and the link's
  /// capacity at 24 bits a pixel. The mode set is always one of them, last where the monitor doesn't name it (firmware's, set
  /// again): a client that keeps to the monitor's modes then leaves it.
  func modeTimings() -> [ModeTiming] {
    var out = monitorTimings()
    if let mode, !out.contains(mode) { out.append(mode) }
    return out
  }

  func monitorTimings() -> [ModeTiming] {
    let edid = link.lock.withLock { link.edid }
    let capacity = control?.capacity() ?? 0
    return EDID.modes(edid).filter { m in
      m.clock <= 600_000 && (control == nil || m.clock <= capacity)
        && Timing.registers(hActive: m.hActive, hSyncStart: m.hSyncStart, hSyncEnd: m.hSyncEnd, hTotal: m.hTotal,
                            vActive: m.vActive, vSyncStart: m.vSyncStart, vSyncEnd: m.vSyncEnd, vTotal: m.vTotal,
                            hPositive: true, vPositive: true) != nil
    }
  }

  /// What the pixel clock runs at now, in Hz; nil where that can't be read.
  func pixelRate() -> UInt32? {
    guard let setting, command(setting.ns, "/dev/scmi/ctl", "clock \(setting.pixelClock) rate") else { return nil }
    return rateSet(setting.ns, setting.pixelClock)
  }

  /// Firmware's mode, at the rate its pixel clock has now; nil where that can't be read.
  func firmwareMode() -> ModeTiming? {
    guard let f = firmware, let hz = pixelRate(), hz >= 1000 else { return nil }
    return ModeTiming(hz / 1000, f.timing.h, f.timing.v, f.hPositive != invertSyncs, f.vPositive != invertSyncs)
  }

  /// The mode `m` set; where a step of it fails after the path was torn down,
  /// the one before it set again, firmware's before a first. No mode is set
  /// where there is none to go back to. Nil if `m` runs, else why not.
  func change(_ m: ModeTiming) -> String? {
    guard take() else { return "the driver is stopping" }
    defer { give() }
    guard let before = mode ?? firmwareMode() else { return "firmware's pixel clock can't be read, so its mode couldn't be set again" }
    let sets = modeSets
    guard let why = apply(m) else { return nil }
    if before != m, modeSets != sets {
      let said = lastModeSet
      let back = apply(before)
      lastModeSet = said + "; back to " + before.text + (back.map { ": " + $0 } ?? "")
    }
    return why
  }

  /// The sequence in the header. Nil if every step was done, else the first
  /// that wasn't.
  /// With `again`, the path is one that another linlon took down, in part or whole: its latches may never come, and that is no failure.
  func apply(_ m: ModeTiming, again: Bool = false) -> String? {
    guard let setting, let control else { return "no pixel clock, reset or link to set a mode with" }
    guard let cu = blocks.compositor, let ips = blocks.processor else { return "no compositor or image processor" }
    guard let bs = Timing.registers(hActive: m.hActive, hSyncStart: m.hSyncStart, hSyncEnd: m.hSyncEnd,
                                    hTotal: m.hTotal, vActive: m.vActive, vSyncStart: m.vSyncStart,
                                    vSyncEnd: m.vSyncEnd, vTotal: m.vTotal, hPositive: m.hPositive != invertSyncs,
                                    vPositive: m.vPositive != invertSyncs)
    else { return "the timing controller can't hold it" }
    if !again {
      if endsAt != nil && Process.epoch == 1 {
        print("linlon: mode \(m.text): the path is taken down, as this image asks")
      } else if let why = whyNotKept(m, bs) {
        print("linlon: mode \(m.text): the path is taken down: \(why)")
      } else if keep(m, cu, ips) {
        return nil
      }
    }
    modeSets += 1
    var steps = Steps()
    pathLatched = false
    // Said before it is done. A write is refused after the store has gone by, so each step ends in a read of the engine
    // (`settled`), which has it refused in the step it belongs to.
    func next(_ step: ModeStep) {
      if let endsAt, endsAt == step, Process.epoch == 1 {
        print("linlon: mode " + m.text + ": this image's linlon ends itself here: before " + step.text)
        Process.exit(code: 70)
      }
      print("linlon: mode " + m.text + ": " + step.text)
    }
    next(.stream)
    streaming = false
    control.stop()
    let running = regs.load32(D71.control) & D71.modeMask != 0

    // Two latches (03 §3.6): the layers, the compositor's inputs and the
    // rest of the path off, then the image processor and the timing.
    next(.path)
    pathOff(cu)
    settled()
    let off = running && commit()
    if off {
      reading.stopped()
      reap()
    }
    steps.add(off || again, off ? "path off" : "path off (no latch)", "path off (no latch)")
    next(.timing)
    for i in BlockInfo.inputRegisters(BlockInfo.processor) { regs.store32(ips + i, 0) }
    regs.store32(ips + D71.control, 0)
    regs.store32(blocks.timing + D71.control, regs.load32(blocks.timing + D71.control) & ~D71.bsEnable)
    settled()
    let still = running && commit()
    steps.add(still || again, still ? "timing off" : "timing off (no latch)", "timing off (no latch)")
    setGCUMode(0)

    // The pixel clock, gated while it changes, read back once it has.
    next(.clock)
    let id = setting.pixelClock
    let ns = setting.ns
    var clock = m.clock
    if command(ns, "/dev/scmi/ctl", "clock \(id) off"), command(ns, "/dev/scmi/ctl", "clock \(id) rate \(m.clock * 1000)"),
      command(ns, "/dev/scmi/ctl", "clock \(id) on")
    {
      if let hz = rateSet(ns, id), hz > 0 { clock = hz / 1000 }
      steps.said.append("pixel clock \(clock) kHz")
    } else {
      _ = command(ns, "/dev/scmi/ctl", "clock \(id) on")
      steps.add(false, "", "pixel clock not set")
    }

    // ip_reset pulsed, through its controller's driver: assert, 1 ms,
    // release, 1 ms (08 §8.4).
    next(.reset)
    if !command(ns, "/dev/provider/\(setting.resetProvider)/ctl", "reset \(setting.resetIndex) pulse 1000") {
      steps.add(false, "", "ip_reset not pulsed")
    }

    // The path anew (03 §3.8): the GCU active, the latch's interrupt,
    // each layer's alpha map, then layer, compositor, image processor,
    // timing.
    next(.build)
    let active = setGCUMode(pipeline == 0 ? 3 : 4)
    regs.store32(D71.irqMask, regs.load32(D71.irqMask) | cval)
    for l in blocks.layers { regs.store32(l + D71.layerAlphaMap, D71.alphaMapValue) }
    let reads = layPath(m, cu, ips)
    let t = blocks.timing
    regs.store32(t + D71.activeSize, bs.activeSize)
    regs.store32(t + D71.hIntervals, bs.hIntervals)
    regs.store32(t + D71.vIntervals, bs.vIntervals)
    regs.store32(t + D71.sync, bs.sync)
    regs.store32(t + D71.progLine, blocks.lines.prog)
    regs.store32(t + D71.prefetchLine, blocks.lines.prefetch)
    regs.store32(t + D71.control, D71.bsEnable | D71.bsVideoMode)
    if !active { steps.add(false, "", "gcu mode not taken") }
    settled()
    let on = commit()
    pathLatched = on
    reading.latched(reads, done: on)
    reap()
    steps.add(on, "path on", "path on (no latch)")

    // The stream, for the clock the platform gave.
    next(.start)
    let why = control.start(m.link(clock: clock))
    streaming = why == nil
    steps.add(why == nil, "stream started", "stream not started: " + (why ?? ""))
    changed(m, clock: clock, steps.said.joined(separator: ", "))
    return steps.failed
  }

  /// The output is `m`'s now, at `clock` kHz, and every client is told.
  func changed(_ m: ModeTiming, clock: UInt32, _ how: String) {
    mode = m
    width = m.hActive
    height = m.vActive
    let total = UInt64(m.hTotal) * UInt64(m.vTotal)
    refresh = UInt32(truncatingIfNeeded: (UInt64(clock) * 1_000_000 + total / 2) / total)
    lastModeSet = m.text + ": " + how
    print("linlon: mode " + lastModeSet)
    let servers = link.lock.withLock { () -> [UInt64] in
      link.changes += 1
      return link.clients.map { $0.server }
    }
    if let d = link.dispatcher { for s in servers { d.wake(s) } }
  }

  /// Why the timing that runs can't be kept for `m`, whose registers are `bs`; nil where it can.
  func whyNotKept(_ m: ModeTiming, _ bs: (activeSize: UInt32, hIntervals: UInt32, vIntervals: UInt32, sync: UInt32)) -> String? {
    if !streaming { return "the stream is stopped" }
    if D71.livePipeline(gcuStatus: regs.load32(D71.status)) != pipeline { return "the global control unit isn't active" }
    let t = blocks.timing
    let held = HeldTiming(activeSize: regs.load32(t + D71.activeSize), hIntervals: regs.load32(t + D71.hIntervals),
                          vIntervals: regs.load32(t + D71.vIntervals), sync: regs.load32(t + D71.sync), control: regs.load32(t + D71.control))
    let why = held.differs(from: bs, clock: m.clock, rate: pixelRate())
    if why == nil, !held.samePolarity(bs.sync) { print("linlon: mode " + m.text + ": the syncs run in another polarity, which is kept") }
    return why
  }

  /// `m` set with its timing kept, which runs already: the path in front of it is the engine's own from one frame to the next, and
  /// the stream, the clock and the reset are left alone. False where it doesn't latch, and then the path is to be taken down.
  func keep(_ m: ModeTiming, _ cu: Int, _ ips: Int) -> Bool {
    print("linlon: mode " + m.text + ": it runs already, so its timing is kept and the path in front of it changes")
    pathOff(cu)
    let reads = layPath(m, cu, ips)
    settled()
    pathLatched = commit()
    reading.latched(reads, done: pathLatched)
    reap()
    guard pathLatched else {
      print("linlon: mode " + m.text + ": the path didn't latch, so it is taken down")
      return false
    }
    modeSets += 1
    changed(m, clock: m.clock, "timing kept, path on")
    return true
  }

  /// The layers, the compositor's inputs and the blocks the path leaves out off, from the next latch.
  func pathOff(_ cu: Int) {
    for l in blocks.layers { regs.store32(l + D71.control, regs.load32(l + D71.control) & ~D71.layerEnable) }
    for n in 0..<BlockInfo.inputs(BlockInfo.compositor) {
      regs.store32(cu + D71.inputID(n), 0)
      regs.store32(cu + D71.cuInputControl(n), D71.cuInputOff)
    }
    for b in blocks.others { for at in b.off { regs.store32(at, 0) } }
  }

  /// One layer into the compositor over black, and the image processor, for `m`, from the next latch: the image shown, or firmware's
  /// buffer, at its size up to the mode's. The id of what the layer then reads.
  func layPath(_ m: ModeTiming, _ cu: Int, _ ips: Int) -> UInt32 {
    let img = images.first { $0.id == shown }
    let w = min(img?.width ?? saved.width, m.hActive), h = min(img?.height ?? saved.height, m.vActive)
    if let img {
      regs.store32(layer + D71.p0Low, UInt32(truncatingIfNeeded: img.bus))
      regs.store32(layer + D71.p0High, UInt32(truncatingIfNeeded: img.bus >> 32))
      regs.store32(layer + D71.p0Stride, img.rowBytes)
      regs.store32(layer + D71.layerFormat, D71.xrgb8888)
    } else {
      regs.store32(layer + D71.p0Low, saved.low)
      regs.store32(layer + D71.p0High, saved.high)
      regs.store32(layer + D71.p0Stride, saved.stride)
      regs.store32(layer + D71.layerFormat, saved.format)
    }
    regs.store32(layer + D71.layerInSize, hvSize(w, h))
    regs.store32(layer + D71.control, regs.load32(layer + D71.control) | D71.layerEnable)
    regs.store32(cu + D71.inputID(0), D71.asInput(regs.load32(layer + D71.blockInfo)))
    regs.store32(cu + D71.cuInputSize(0), hvSize(w, h))
    regs.store32(cu + D71.cuInputOffset(0), 0)
    regs.store32(cu + D71.cuInputControl(0), D71.cuInputOpaque)
    regs.store32(cu + D71.cuSize, hvSize(m.hActive, m.vActive))
    regs.store32(cu + D71.cuBackground, 0)
    regs.store32(ips + D71.inputID(0), D71.asInput(regs.load32(cu + D71.blockInfo)))
    regs.store32(ips + D71.inputID(1), 0)
    regs.store32(ips + D71.ipsSize, hvSize(m.hActive, m.vActive))
    regs.store32(ips + D71.ipsDepth, 8)
    regs.store32(ips + D71.control, 0)
    return img?.id ?? 0
  }

  /// Every write before this has reached the engine, and one it refused is on its way to this thread.
  func settled() { _ = regs.load32(D71.status) }

  /// Started again with a path that looks whole: black on it, and the stream started for its timing, since the linlon before may
  /// have ended with it stopped; where the black doesn't latch, the path was half built, and is set again whole. Whether the
  /// engine reads this one's memory.
  func resume() -> Bool {
    guard rest() else {
      print("linlon: black didn't latch: the path is set again")
      if let why = bringBack() { print("linlon: FAILED: the path wasn't set again: " + why) }
      return pathLatched
    }
    if let control, let m = firmwareMode(), let why = control.start(m.link(clock: m.clock)) {
      streaming = false
      print("linlon: the stream wasn't started again: " + why)
    }
    return true
  }

  /// The path another linlon took down and didn't build again (it ended in a mode set) set again, black, in the mode the
  /// monitor asks for first; where its EDID gives none, in the one the timing controller still holds. Nil if it runs, else why not.
  func bringBack() -> String? {
    guard take() else { return "the driver is stopping" }
    defer { give() }
    guard let control else { return "no link to its transmitter" }
    let edid = control.edid()
    link.lock.withLock { link.edid = edid }
    guard let m = monitorTimings().first ?? firmwareMode() else { return "the monitor gives no mode, and the engine holds none" }
    let row = imageRowBytes(width: m.hActive)
    guard let black = try? scannable(rowBytes: row, height: m.vActive) else { return "no memory for a black image" }
    saved = Saved(low: UInt32(truncatingIfNeeded: black.addresses[0]), high: UInt32(truncatingIfNeeded: black.addresses[0] >> 32),
                  stride: row, format: D71.xrgb8888, width: m.hActive, height: m.vActive)
    // (One that `rest` pointed at and that didn't latch may still: kept until this path has.)
    let before = resting
    resting = black
    let why = apply(m, again: true)
    _ = before
    return why
  }

  /// The GCU's operating mode asked for and read back (03 §3.3: up to
  /// 100 polls, 1 ms apart).
  @discardableResult func setGCUMode(_ m: UInt32) -> Bool {
    regs.store32(D71.control, regs.load32(D71.control) & ~D71.modeMask | m)
    for _ in 0..<100 {
      if regs.load32(D71.control) & D71.modeMask == m { return true }
      sleep(until: Clock.monotonic() + 1_000_000)
    }
    return false
  }

  // DisplayDeviceIPC.Display

  /// The one output, enabled while the transmitter's link says a monitor
  /// is there (always, without a link).
  func outputs() -> [DisplayDeviceIPC.Output] {
    let connected = link.lock.withLock { link.connected }
    return [DisplayDeviceIPC.Output(id: 0, width: width, height: height, enabled: connected, refresh: refresh)]
  }

  /// The engine has no AUX of its own: the EDID is the transmitter's, as
  /// its link last said.
  func edid(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> [UInt8] {
    guard output == 0 else { throw .notFound }
    return link.lock.withLock { link.edid }
  }

  func modes(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> [DisplayDeviceIPC.Mode] {
    guard output == 0 else { throw .notFound }
    return modeTimings().map { DisplayDeviceIPC.Mode(width: $0.hActive, height: $0.vActive, refresh: $0.refresh, clock: $0.clock) }
  }

  func setMode(output: UInt32, mode: DisplayDeviceIPC.Mode) throws(DisplayDeviceIPC.DisplayError) {
    guard output == 0 else { throw .notFound }
    guard let m = modeTimings().first(where: {
      $0.hActive == mode.width && $0.vActive == mode.height && $0.refresh == mode.refresh && $0.clock == mode.clock
    }) else { throw .invalid }
    if change(m) != nil { throw .unavailable }
  }

  /// Memory from the pool the kernel keeps for devices, zeroed: one run of
  /// addresses no mapping caches, `rowBytes` by `height`.
  func scannable(rowBytes: UInt32, height: UInt32) throws(Status) -> AttachedMemory {
    let count = (UInt64(rowBytes) * UInt64(height) + 4095) / 4096
    let pages = try AttachedMemory(try Memory.contiguous(pages: count, uncached: true, stream: stream), pages: count, stream: stream)
    for (i, a) in pages.addresses.enumerated() where a != pages.addresses[0] + UInt64(i) * 4096 { throw .noMemory }
    return pages
  }

  /// In a linlon started again: what the layer scans out may be an image of
  /// the one before, whose memory is let go once this one is ready, so a
  /// black image of its own takes its place. Whether it did.
  func rest() -> Bool {
    let row = imageRowBytes(width: saved.width)
    guard let black = try? scannable(rowBytes: row, height: saved.height) else { return false }
    let bus = black.addresses[0]
    saved = Saved(low: UInt32(truncatingIfNeeded: bus), high: UInt32(truncatingIfNeeded: bus >> 32), stride: row,
                  format: D71.xrgb8888, width: saved.width, height: saved.height)
    resting = black  // pointed at, latched or not
    return latchSaved()
  }

  func makeImage(width: UInt32, height: UInt32) throws(DisplayDeviceIPC.DisplayError) -> DisplayDeviceIPC.Image {
    guard width > 0, height > 0, width <= 8192, height <= 8192 else { throw .invalid }
    let row = imageRowBytes(width: width)
    let pages: AttachedMemory, given: Handle
    do throws(Status) {
      pages = try scannable(rowBytes: row, height: height)
      given = try pages.memory.duplicate(.grant | .inspect | .mapRead | .mapWrite)
    } catch {
      refused += 1
      throw .unavailable
    }
    let id = nextID
    nextID += 1
    images.append(Image(id: id, width: width, height: height, rowBytes: row, pages: pages, bus: pages.addresses[0]))
    return DisplayDeviceIPC.Image(id: id, memory: given, rowBytes: row)
  }

  /// Where the engine may be reading the image, it is given something else
  /// first; the image is kept until a configuration without it latches.
  func detach(image: UInt32) {
    guard let i = images.firstIndex(where: { $0.id == image }) else { return }
    if shown == image {
      try? show(output: 0, image: 0)
    } else if reading.mayRead(image) {
      // A latch was missed: the image meant to be shown, latched again.
      if let img = images.first(where: { $0.id == shown }) { _ = latch(img) } else { _ = latchSaved() }
    }
    retired.append(images.remove(at: i))
    reap()
  }

  func show(output: UInt32, image: UInt32) throws(DisplayDeviceIPC.DisplayError) {
    guard output == 0 else { throw .notFound }
    if image == 0 {
      if shown == 0 && reading.ids == [0] { return }
      shown = 0
      if !latchSaved() { throw .unavailable }
      return
    }
    try present(output: output, image: image, damage: [])
  }

  /// The shown image's pixels are in memory as they are written: latched, so that this returns once the engine reads them. It tears where the client draws into the image shown;
  /// `present` of the other image doesn't.
  func flush(image: UInt32, damage: [DisplayDeviceIPC.Area]) throws(DisplayDeviceIPC.DisplayError) {
    guard let img = images.first(where: { $0.id == image }) else { throw .notFound }
    guard image == shown else { return }  // on no screen
    croi_dma_barrier()  // the pixels before the pointer that shows them
    if !latch(img) { throw .unavailable }
  }

  /// `unavailable` where the frame didn't latch: the layer points at the
  /// image, and the engine may read it or what it showed before.
  func present(output: UInt32, image: UInt32, damage: [DisplayDeviceIPC.Area]) throws(DisplayDeviceIPC.DisplayError) {
    guard output == 0 else { throw .notFound }
    guard let img = images.first(where: { $0.id == image }) else { throw .notFound }
    // In firmware's path, whose scaler and compositor stay as they are,
    // the image is the output's size.
    guard mode != nil || (img.width == width && img.height == height) else { throw .invalid }
    croi_dma_barrier()  // the pixels before the pointer that shows them
    shown = image
    if !latch(img) { throw .unavailable }
  }

  func latched(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> Int64 {
    guard output == 0 else { throw .notFound }
    return latchedAt
  }
}

/// The rate SCMI's status says clock `id` was set to, in Hz.
func rateSet(_ ns: Namespace, _ id: UInt32) -> UInt32? {
  for l in textLines(ns.readText("/dev/scmi/status") ?? "") {
    let w = words(l)
    if w.count == 4, w[0] == Array("clock".utf8), number(w[1]) == id, w[2] == Array("rate".utf8) { return number(w[3]) }
  }
  return nil
}

/// The data path firmware left, as status lines.
func pathText(_ regs: borrowing Registers, _ b: Blocks) -> [String] {
  func h(_ v: UInt32) -> String { hexText(UInt64(v)) }
  var out: [String] = []
  let layers = b.layers.map { h(regs.load32($0 + D71.control)) }.joined(separator: " ")
  out.append("layers' control \(layers)")
  if let cu = b.compositor {
    let inputs = (0..<5).map { h(regs.load32(cu + D71.inputID($0))) }.joined(separator: " ")
    out.append("compositor: inputs \(inputs), size \(h(regs.load32(cu + D71.cuSize))), input 0 size "
      + "\(h(regs.load32(cu + D71.cuInputSize(0)))) offset \(h(regs.load32(cu + D71.cuInputOffset(0)))) control "
      + "\(h(regs.load32(cu + D71.cuInputControl(0)))), background \(h(regs.load32(cu + D71.cuBackground)))")
  }
  if let ips = b.processor {
    out.append("image processor: input \(h(regs.load32(ips + D71.inputID(0)))) \(h(regs.load32(ips + D71.inputID(1)))), "
      + "control \(h(regs.load32(ips + D71.control))), size \(h(regs.load32(ips + D71.ipsSize))), depth "
      + "\(regs.load32(ips + D71.ipsDepth))")
  }
  let others = b.others.map { h(regs.load32($0.offset + D71.control)) }.joined(separator: " ")
  out.append("scalers, splitter and merger control \(others)")
  let t = b.timing
  out.append("timing control \(h(regs.load32(t + D71.control))), sync \(h(regs.load32(t + D71.sync))), "
    + "lines \(regs.load32(t + D71.progLine)) \(regs.load32(t + D71.prefetchLine)); gcu control "
    + "\(h(regs.load32(D71.control))), irq mask \(h(regs.load32(D71.irqMask)))")
  return out
}

/// The probe: the lines it says, and the engine if it is the live one.
/// `again`: another linlon had it before, and may have ended with the path down.
func probe(_ ns: Namespace, _ resources: inout DeviceResources, again: Bool) -> (lines: [String], engine: Engine?, found: Found) {
  var lines: [String] = []
  do throws(ProbeStop) {
    // Firmware's power: an engine unpowered faults on its first read.
    let power = ns.readText("/dev/acpi/power") ?? ""
    if let why = leftAlone(power: power) { throw ProbeStop(text: why, found: why.utf8.starts(with: "off".utf8) ? .dark : .unknown) }
    lines.append("powered by firmware")
    guard let regs = try? resources.map(bar: 0), regs.size >= D71.windowSize else {
      throw ProbeStop(text: "FAILED: no registers")
    }
    let core = regs.load32(D71.coreID), arch = regs.load32(D71.archID), info = regs.load32(D71.coreInfo)
    guard let product = D71.productName(coreID: core) else {
      throw ProbeStop(text: "FAILED: CORE_ID \(hexText(UInt64(core))): no part with the D71's registers")
    }
    let blocks = Int(info & 0xFF), pipelines = Int(info >> 8 & 7)
    lines.append("\(product) r\(core >> 12 & 0xF)p\(core >> 4 & 0xFF), ARCH_ID \(hexText(UInt64(arch))), "
      + "\(pipelines) pipelines, \(blocks) blocks")
    let gcu = regs.load32(D71.status)
    lines.append("GCU: \(D71.modeName(gcu)) (status \(hexText(UInt64(gcu))))")
    let live = D71.livePipeline(gcuStatus: gcu)
    // (Firmware and a mode set use pipeline 0 where the unit no longer says which.)
    guard let pipe = live ?? (again ? 0 : nil), pipe < pipelines else {
      throw ProbeStop(text: "idle: firmware left it not scanning out", found: .idle)
    }
    let layout = Layout.scan(blocks: blocks) { regs.load32($0) }
    let lit = layout.layers.first(where: { $0.pipeline == pipe && regs.load32($0.offset + D71.control) & D71.layerEnable != 0 })
    let down = live == nil || lit == nil
    guard let layer = lit ?? (again ? layout.layers.first(where: { $0.pipeline == pipe }) : nil) else {
      throw ProbeStop(text: "FAILED: pipeline \(pipe) has no enabled layer")
    }
    guard let bs = layout.timing[pipe], let dou = layout.outputUnits[pipe] else {
      throw ProbeStop(text: "FAILED: pipeline \(pipe) has no output unit or timing controller")
    }
    var path = Blocks(pipeline: pipe, layer: layer.offset, layers: layout.layers.filter { $0.pipeline == pipe }.map { $0.offset },
                      compositor: layout.compositors[pipe], processor: layout.processors[pipe], timing: bs,
                      outputUnit: dou, others: layout.scalers[pipe] + layout.others[pipe])
    path.lines = (regs.load32(bs + D71.progLine), regs.load32(bs + D71.prefetchLine))
    let l = layer.offset
    let inSize = regs.load32(l + D71.layerInSize)
    let w = inSize & 0x1FFF, h = inSize >> 16 & 0x1FFF
    let saved = Saved(low: regs.load32(l + D71.p0Low), high: regs.load32(l + D71.p0High),
                      stride: regs.load32(l + D71.p0Stride), format: regs.load32(l + D71.layerFormat), width: w, height: h)
    lines.append("pipeline \(pipe), layer \(layer.index): \(w)x\(h) \(D71.formatName(saved.format)), stride "
      + "\(saved.stride), at \(hexText(UInt64(saved.high) << 32 | UInt64(saved.low), digits: 10))")
    let t = Timing(activeSize: regs.load32(bs + D71.activeSize), hIntervals: regs.load32(bs + D71.hIntervals),
                   vIntervals: regs.load32(bs + D71.vIntervals), sync: regs.load32(bs + D71.sync))
    lines.append("timing \(t.text)")
    if down {
      lines.append("the path is down: the linlon before ended in a mode set")
      guard let handle = try? resources.interrupt(), let irq = try? InterruptPort(handle), let stream = resources.takeBTI() else {
        throw ProbeStop(text: "FAILED: no interrupt or Stream")
      }
      let sync = regs.load32(bs + D71.sync)
      let engine = Engine(regs: regs, irq: irq, blocks: path, width: t.width, height: t.height, refresh: 60_000, saved: saved,
                          stream: stream)
      if t.isMode { engine.firmware = (t, sync & D71.hSyncPositive != 0, sync & D71.vSyncPositive != 0) }
      engine.down = true
      return (lines, engine, live == nil ? .idle : .live)
    }
    lines += pathText(regs, path)
    guard w > 0, h > 0 else { throw ProbeStop(text: "FAILED: the layer is \(w)x\(h)") }
    // Where firmware scales the layer to the mode, the scaler stays as it is.
    if w != t.width || h != t.height { lines.append("the layer is scaled to the mode") }

    // The interrupt, and the refresh measured over the output unit's
    // once-a-frame interrupt (then masked again: an idle desk takes none).
    guard let handle = try? resources.interrupt(), let irq = try? InterruptPort(handle) else {
      throw ProbeStop(text: "FAILED: no interrupt")
    }
    let douMask = regs.load32(dou + D71.irqMask)
    regs.store32(dou + D71.irqClear, regs.load32(dou + D71.irqRawStatus))
    regs.store32(dou + D71.irqMask, douMask | D71.douPL0)
    var frames: [Int64] = []
    let until = Clock.monotonic() + 500_000_000
    while frames.count < 31, Clock.monotonic() < until, let at = try? irq.wait(deadline: until) {
      let raw = regs.load32(dou + D71.irqRawStatus)
      regs.store32(dou + D71.irqClear, raw)
      // The GCU's own, if any is pending from firmware, cleared too.
      let gcuRaw = regs.load32(D71.irqRawStatus)
      if gcuRaw != 0 { regs.store32(D71.irqClear, gcuRaw) }
      try? irq.ack()
      if raw & D71.douPL0 != 0 { frames.append(at) }
    }
    regs.store32(dou + D71.irqMask, douMask)
    let hz = frames.count >= 2 ? refresh(frames: frames.count - 1, nanoseconds: frames[frames.count - 1] - frames[0]) : 0
    lines.append(frames.count >= 2
      ? "refresh \(hz / 1000).\(hz % 1000 / 100) Hz over \(frames.count - 1) frames"
      : "no frame interrupt in 500 ms (\(frames.count) seen): refresh unknown")
    // The latch's interrupt, for flips.
    let pipeCval = pipe == 0 ? D71.cval0 : D71.cval1
    regs.store32(D71.irqMask, regs.load32(D71.irqMask) | pipeCval)
    guard let stream = resources.takeBTI() else { throw ProbeStop(text: "FAILED: no Stream") }
    let sync = regs.load32(bs + D71.sync)
    let engine = Engine(regs: regs, irq: irq, blocks: path, width: w, height: h, refresh: hz == 0 ? 60_000 : hz,
                        saved: saved, stream: stream)
    engine.firmware = (t, sync & D71.hSyncPositive != 0, sync & D71.vSyncPositive != 0)
    lines.append("ready: output 0 \(w)x\(h)")
    return (lines, engine, .live)
  } catch {
    lines.append(error.text)
    return (lines, nil, error.found)
  }
}

/// What a mode set needs besides the engine: the pipeline's pixel clock
/// (CLKT's `pipeline@<n>`), and its ip_reset (RSTL's, on the reset
/// controller whose driver devmgr mounts, sky1-reset(3)). Nil, and why,
/// where one is missing.
func modeSetting(_ ns: Namespace, pipeline: Int) -> (ModeSetting?, String) {
  let name = Array("pipeline@\(pipeline)".utf8)
  var clock: UInt32?
  for l in textLines(ns.readText("/dev/acpi/clocks") ?? "") {
    let w = words(l)
    if w.count == 2, w[1] == name { clock = number(w[0]) }
  }
  guard let clock else { return (nil, "no pixel clock for pipeline \(pipeline) in its CLKT: no mode set") }
  let links = ProvidedLink.parse(ns.readText("/dev/acpi/links") ?? "")
  guard let reset = links.first(where: { $0.isKind("reset") && $0.name.utf8.elementsEqual("ip_reset".utf8) }),
    let index = reset.cells.first, isIpReset(index: index), !reset.provider.isEmpty
  else { return (nil, "no ip_reset on a running reset controller in its RSTL: no mode set") }
  // Both must be there before a mode set takes the path down, which it could not put back without them.
  for path in ["/dev/scmi/ctl", "/dev/provider/" + reset.provider + "/ctl"] where (try? ns.open(path)) == nil {
    return (nil, "no " + path + ": no mode set")
  }
  return (ModeSetting(ns: ns, pixelClock: clock, resetProvider: reset.provider, resetIndex: index),
          "modes set through pixel clock \(clock) and ip_reset \(index) on \(reset.provider)")
}

@main struct LinlonDriver {
  static func main() {
    let start = Startup.current
    var resources = DeviceResources(take: { start.take($0)?.release() })
    var probed: (lines: [String], engine: Engine?, found: Found) = (["FAILED: no namespace"], nil, .unknown)
    let ns = try? Namespace(start)
    let again = Process.epoch > 1
    if let ns { probed = probe(ns, &resources, again: again) }
    var lines = probed.lines
    var engine = probed.engine
    // The transmitter's link, where devmgr gave one (/dev/link, D146): a
    // channel to follow it, and one to call it.
    var linkChannel: UInt64 = 0
    if let engine, let ns, let ch = try? ns.connect("/dev/link/link") {
      linkChannel = ch.release()
      engine.control = LinkControl(ns)
      lines.append("following the transmitter's link")
    }
    if let engine, let ns {
      let (setting, line) = modeSetting(ns, pipeline: engine.pipeline)
      engine.setting = setting
      lines.append(line)
    }
    if let e = engine, e.down {
      // What it does is said as it goes, after what was found.
      print("linlon: " + lines.joined(separator: "; "))
      let why = e.bringBack()
      lines.append(why.map { "FAILED: the path wasn't set again: " + $0 } ?? "set again: black, \(e.width)x\(e.height)")
    }
    // Once it has built a path, the engine may read this one's memory, whatever it did before.
    let found = engine.map { $0.down && $0.modeSets > 0 } ?? false ? Found.live : probed.found
    guard mayAnswer(startedAgain: again, found, replace: { engine.map { $0.down ? $0.pathLatched : $0.resume() } ?? false }) else {
      print("linlon: " + lines.joined(separator: "; "))
      print("linlon: FAILED: started again, and the engine may still read the last image: its memory is kept")
      Process.exit(code: 1)
    }
    if again, let engine, !engine.down { lines.append("started again: black in the place of the last image") }
    // A path that never latched shows nothing: no output.
    if let e = engine, e.down, !e.pathLatched { engine = nil }
    let live = engine
    print("linlon: " + lines.joined(separator: "; "))
    if let engine = live { HostShutdown.shared.add("put firmware's buffer back") { engine.stop() } }

    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      if let engine = live, let ns, let control = engine.control, linkChannel != 0 {
        let raw = linkChannel
        _ = try? Thread.spawn { follow(raw, ns, engine.link, control, dispatcher) }.release()
      }
      live?.link.dispatcher = dispatcher
      let tree = NodeTree(dispatcher: dispatcher)
      let status = lines.map { $0 + "\n" }.joined()
      tree.text("status", read: {
        guard let e = live else { return status }
        let link = e.link.lock.withLock { () -> String in
          guard e.link.followed else { return "" }
          let monitor = e.link.edid.isEmpty ? "no edid" : (EDID(e.link.edid).map { $0.text } ?? "edid not valid")
          return "link: " + (e.link.connected ? "connected, " + monitor : "no monitor") + ", changes \(e.link.changes)\n"
        }
        let modes = e.modeTimings()
        return status + "images \(e.images.count), refused \(e.refused), showing \(e.shown == 0 ? "firmware's buffer" : "image \(e.shown)")\n"
          + "flips \(e.flips), latched \(e.latched), missed interrupts \(e.missedInterrupts), timeouts \(e.timeouts)\n"
          + link + "modes \(modes.count): " + modes.map { $0.text }.joined(separator: ", ") + "\n"
          + (e.modeSets > 0 ? "mode sets \(e.modeSets): \(e.lastModeSet)\n" : "")
      })
      // `mode WxH[@HZ]`: the first of the modes with that size (and refresh).
      tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in
        guard let e = live else { throw .io }
        for l in textLines(text) {
          let w = words(l)
          guard w.count == 2, w[0] == Array("mode".utf8) else { throw .invalid }
          let spec = w[1].split(separator: 0x40, omittingEmptySubsequences: false).map { Array($0) }
          let size = spec[0].split(separator: 0x78).map { Array($0) }
          guard size.count == 2, let width = number(size[0]), let height = number(size[1]) else { throw .invalid }
          let hz = spec.count == 2 ? number(spec[1]) : nil
          // The output's owner alone changes it.
          if e.holders.held(0) { throw .denied }
          guard let m = e.modeTimings().first(where: {
            $0.hActive == width && $0.vActive == height && (hz == nil || ($0.refresh + 500) / 1000 == hz)
          }) else { throw .invalid }
          if e.change(m) != nil { throw .io }
        }
      })
      // The display class: no outputs where the engine isn't live. Each
      // client is told of the link's changes by its server's thread.
      tree.service("display") { (channel: consuming Handle) throws(Status) in
        if let engine = live {
          let link = engine.link
          let session = DisplaySession(engine) { client in
            link.lock.withLock { link.clients.removeAll { $0.client == client } }
          }
          let client = session.client
          let told = link.lock.withLock { link.changes }
          let server = try dispatcher.add(DisplayDeviceIPC.DisplayServer(channel: channel, impl: session)) {
            (s: inout DisplayDeviceIPC.DisplayServer<DisplaySession<Engine>>) throws(IPCError<Never>) in
            let tell = link.lock.withLock { () -> Bool in
              guard let i = link.clients.firstIndex(where: { $0.client == client }), link.clients[i].told != link.changes
              else { return false }
              link.clients[i].told = link.changes
              return true
            }
            if tell { try DisplayDeviceIPC.DisplayEventSender.sendOutputsChanged(on: s.connection) }
          }
          link.lock.withLock { link.clients.append((client, server, told)) }
        } else {
          _ = try dispatcher.add(DisplayDeviceIPC.DisplayServer(channel: channel, impl: Unlit()))
        }
      }
      guard let export = start.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
    _ = consume resources
  }
}

/// An engine firmware didn't light: no outputs.
final class Unlit: DisplayDeviceIPC.DisplayHandler, @unchecked Sendable {
  func outputs() -> [DisplayDeviceIPC.Output] { [] }
  func edid(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> [UInt8] { throw .notFound }
  func modes(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> [DisplayDeviceIPC.Mode] { throw .notFound }
  func setMode(output: UInt32, mode: DisplayDeviceIPC.Mode) throws(DisplayDeviceIPC.DisplayError) { throw .notFound }
  func attach(vmo: consuming Handle, width: UInt32, height: UInt32) throws(DisplayDeviceIPC.DisplayError) -> UInt32 {
    throw .unavailable
  }
  func makeImage(width: UInt32, height: UInt32) throws(DisplayDeviceIPC.DisplayError) -> DisplayDeviceIPC.Image {
    throw .unavailable
  }
  func detach(image: UInt32) {}
  func show(output: UInt32, image: UInt32) throws(DisplayDeviceIPC.DisplayError) { throw .notFound }
  func flush(image: UInt32, damage: [DisplayDeviceIPC.Area]) throws(DisplayDeviceIPC.DisplayError) { throw .notFound }
  func present(output: UInt32, image: UInt32, damage: [DisplayDeviceIPC.Area]) throws(DisplayDeviceIPC.DisplayError) {
    throw .notFound
  }
  func latched(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> Int64 { throw .notFound }
}

/// What the engine's transmitter says of its monitor (D146), as the
/// thread following its link hears it.
final class LinkState: @unchecked Sendable {
  let lock = Lock()
  /// Whether a link is followed; without one, the output is taken to be
  /// connected, with no EDID.
  var followed = false
  var connected = true
  var edid: [UInt8] = []
  /// The changes clients are told of: the link's, and modes set.
  var changes = 0
  /// The display class's clients: each one's number and server, and the
  /// changes it was told of.
  var clients: [(client: UInt32, server: UInt64, told: Int)] = []
  var dispatcher: IPCDispatcher?
}

/// Follows the transmitter's link on channel `raw`: the sink and its EDID
/// at once and at each change, and the display's clients told of it. Where
/// the channel ends (its driver started again), it is opened again, after
/// waits that grow, and the engine's own with it.
func follow(_ raw: UInt64, _ ns: Namespace, _ link: LinkState, _ control: LinkControl, _ dispatcher: IPCDispatcher) {
  var channel = raw
  var first = true
  var pause: Int64 = 100_000_000
  while true {
    var client = DisplayLinkIPC.LinkClient(channel: Handle(raw: channel))
    var read = true
    while true {
      if !read {
        guard let e = try? client.nextEvent() else { break }
        guard case .sinkChanged = e else { continue }
      }
      read = false
      guard let sink = try? client.sink(), let edid = try? client.edid() else { break }
      pause = 100_000_000
      let servers = link.lock.withLock { () -> [UInt64] in
        link.followed = true
        link.connected = sink.connected
        link.edid = edid
        if !first { link.changes += 1 }
        return link.clients.map { $0.server }
      }
      if !first {
        print("linlon: the link changed: " + (sink.connected ? "a monitor" : "no monitor"))
        for s in servers { dispatcher.wake(s) }
      }
      first = false
    }
    print("linlon: the link ended")
    while true {
      sleep(until: Clock.monotonic() + pause)
      pause = min(pause * 2, 5_000_000_000)
      if let again = try? ns.connect("/dev/link/link") {
        channel = again.release()
        break
      }
    }
    control.reconnect()
  }
}
