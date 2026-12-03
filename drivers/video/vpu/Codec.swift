// SPDX-License-Identifier: BSD-3-Clause

// The H.264 decoder on the engine, behind the video class (D207, video(3)): a session of the firmware's own
// address space with the client's buffers mapped into it, its three queues, and the conversation of
// linlon-vpu 03 section 3.8 (the boot messages, bitstream and empty frames queued, `FRAME_ALLOC_PARAM` and
// `SEQUENCE_PARAMETERS` and the flush that answers them, the frames returned, the end of stream).
//
// The class's flow maps onto it so: a `start` makes the firmware session and queues the boot messages; a
// bitstream buffer the client submits is queued as a `BITSTREAM` and a frame buffer as an empty `FRAME`
// (planar, the sequence's stride), each mapped into the session's tables once, where the VMO's own pages are
// (nothing is copied); the firmware's sequence is the class's `sequence` event, and the client's answer is the
// `OUTPUT_FLUSH` after which the frame buffers are queued again; a frame returned is a completion with its
// descriptor. The engine's own polling is the video class's (`VideoDevice.pollEngines`, from the thread
// below); everything here runs under the session's lock.

import CroiMMIO
import DriverHost
import Node
import Sys

/// What the engine's sessions share: the registers, the memory the engine reads, the images, and the one lock
/// on the registers that every session's slot changes (the job queue is one register).
final class VPUHost: @unchecked Sendable {
  let memory: PinnedMemory
  let engine: Window
  let probe: VPUProbe
  let controller: VPULSIDController<Window, DeviceClock>
  let files: Namespace?
  let lock = Lock()
  /// The pinned memory's list of what it holds is changed by every session's firmware asking for memory (the polling thread)
  /// and by a session being made or ended (a client's call): one at a time.
  let allocLock = Lock()
  let wake: EngineWake

  init(memory: PinnedMemory, engine: Window, probe: VPUProbe, files: Namespace?) throws(Status) {
    wake = try EngineWake()
    self.memory = memory
    self.engine = engine
    self.probe = probe
    self.files = files
    controller = VPULSIDController(engine: engine, clock: DeviceClock())
  }
}

/// The poller's doorbell: a counter a session's work rings, so the thread that polls the engines sleeps while
/// there is nothing in flight.
final class EngineWake: @unchecked Sendable {
  let counter: Handle

  init() throws(Status) { counter = try Counter.create() }

  func ring() { try? Counter.add(counter, 1) }

  /// Waits for a ring, and clears it.
  func wait() {
    try? Counter.wait(counter, until: 1)
    if let n = try? Counter.read(counter), n > 0 { try? Counter.add(counter, -n) }
  }
}

/// A client's buffer in a session's tables.
struct MappedBuffer {
  var role: PortRole
  var index: Int
  var address: UInt32
  var pages: Int
  var pmt: UInt32
  var region: Int
  /// The client's buffer, whose lines the CPU may hold (the host cleans them out when the engine has written it).
  var buffer: PoolBuffer
  var size: Int
}

final class HardwareEngine: FirmwareEngine, @unchecked Sendable {
  let host: VPUHost
  var firmware: Session?
  var link: VPUDecoderLink<WordPage>?
  var lsid = -1
  var cores = 0
  var resident = false
  var scheduled = false
  var running = false
  var dead = false
  var ponged = false
  var outputFlushed = false
  var inputFlushed = false
  /// The sequence the decoder is at, for the frames' geometry.
  var sequence: VPUSequence?
  var mapped: [MappedBuffer] = []
  /// Events for the session's next `poll`.
  var events: [EngineEvent] = []
  /// Messages the host could not queue yet: the rings have room for only so many descriptors.
  var inputBacklog: [VPUMessage] = []
  var outputBacklog: [VPUMessage] = []
  var inFlightInputs = 0
  /// The buffers queued with the end of stream.
  var endsOfStream: [Int] = []
  var printed: [String] = []
  var lastError = ""
  var frames = 0
  var framesRejected = 0
  var rpcSeen = 0

  init(host: VPUHost, image: String) {
    self.host = host
    super.init(image: image, ready: true)
  }

  override var isAsynchronous: Bool { true }

  override var wantsPolling: Bool { firmware != nil && !dead && (resident || scheduled) }

  override var statusLines: [String] {
    var out: [String] = []
    guard let link else { return out }
    out.append(
      "firmware lsid \(lsid) cores \(cores) resident \(resident) running \(running) frames \(frames) "
        + "rejected \(framesRejected) rpc \(firmware?.rpcCalls ?? 0)\(dead ? " DEAD: " + lastError : "")")
    out.append("firmware said: " + joined(link.seen))
    if !printed.isEmpty { out.append("firmware text: " + joined(printed)) }
    return out
  }

  // MARK: Open and close

  override func open(_ config: EngineConfig) -> EngineOpen {
    guard config.direction == .decode, VideoText.same(config.codec, "h264") else {
      return .refused("the host runs the H.264 decoder on the engine, nothing else yet")
    }
    guard config.format == .nv12 else { return .refused("the decoder's output the host takes is nv12") }
    guard let slot = config.lsid else { return .refused("the engine has no session slot free") }
    var options = VPUDecoderOptions()
    for o in config.options {
      guard let n = VideoText.number(o.value) else { return .refused("option \(o.name) takes a number") }
      if VideoText.same(o.name, "nal-format") {
        guard VPUDecoderOptions.nalFormats.contains(UInt32(truncatingIfNeeded: n)) else {
          return .refused("nal-format is 1, 2, 4, 8 or 16")
        }
        options.nalFormat = UInt32(n)
      } else if VideoText.same(o.name, "frame-reorder") {
        options.frameReorder = n != 0
      } else {
        return .refused("option \(o.name) is not a decoder's")
      }
    }
    let file = readFirmware(host.files, firmwarePath(image))
    let parsed: VPUFirmwareImage
    do throws(VPUFirmwareError) { parsed = try VPUFirmwareImage.parse(file) } catch {
      return .refused("\(image).fwb: \(error)")
    }
    let made: Session
    do throws(StepFailed) {
      made = try host.allocLock.withLock { () throws(StepFailed) -> Session in
        try Session(memory: host.memory, file: file, image: parsed, coreMask: host.probe.coreMask, firstPage: false)
      }
    } catch {
      return .refused(error.text)
    }
    firmware = made
    lsid = slot
    cores = host.probe.usableCores
    var l = VPUDecoderLink(
      messages: made.channel, inputs: made.inputChannel, outputs: made.outputChannel, protocolMajor: parsed.protocolMajor,
      protocolMinor: parsed.protocolMinor)
    for m in options.startMessages(cores: cores, frames: 0) {
      if !l.send(m) {
        release()
        return .refused("the firmware's message queue took no boot message")
      }
    }
    link = l
    host.lock.lock()
    do throws(VPULSIDError) {
      try host.controller.attach(lsid: slot, coreMask: host.probe.coreMask, cores: cores, mmuControl: made.rootDescriptor, doorbell: 1)
      try host.controller.enqueue(lsid: slot, cores: cores)
      scheduled = true
      host.lock.unlock()
    } catch {
      host.lock.unlock()
      release()
      return .refused("LSID \(slot): \(error)")
    }
    // The firmware starts on a core, runs and answers the ping, as at boot.
    let clock = DeviceClock()
    let deadline = clock.now() + bootDeadline
    while clock.now() < deadline && !(running && ponged) && !dead {
      service()
      clock.pause(nanoseconds: 100_000)
    }
    guard running && ponged && !dead else {
      let why = dead ? lastError : "the firmware didn't start (said: " + joined(link?.seen ?? []) + ")"
      close()
      return .refused(why)
    }
    host.wake.ring()
    var bytes = 0
    for b in made.blocks { bytes += b.size }
    return .ok(bytes: bytes)
  }

  /// Ends the firmware's session: its slot terminated first, then everything the engine could read given back.
  override func close() {
    guard firmware != nil else { return }
    host.lock.lock()
    if lsid >= 0 { _ = try? host.controller.terminate(lsid: lsid) }
    host.lock.unlock()
    release()
  }

  func release() {
    guard let fw = firmware else { return }
    for m in mapped { try? DMA.unpin(pmt: m.pmt) }
    mapped = []
    host.allocLock.withLock { fw.free() }
    firmware = nil
    link = nil
    resident = false
    scheduled = false
  }

  // MARK: Buffers

  /// The address `buffer` has in the firmware's tables, mapping and pinning it the first time.
  func address(_ role: PortRole, _ index: Int, _ buffer: PoolBuffer) -> UInt32? {
    for m in mapped where m.role == role && m.index == index { return m.address }
    guard let fw = firmware, let size = try? VMO.size(buffer.vmo), size > 0 else { return nil }
    let region = role == .input ? 0 : 1
    guard let pinned = try? host.memory.pin(buffer.vmo, size: size), pinned.addresses.count == size / 4096,
      let va = fw.regions[region].allocate(length: UInt32(size))
    else { return nil }
    var done = 0
    do throws(VPUMapError) {
      for page in 0..<pinned.addresses.count {
        try fw.table.map(virtual: va + UInt32(page) * 4096, physical: pinned.addresses[page], attribute: .sharedReadWrite, access: .readWrite)
        done += 1
      }
    } catch {
      for p in 0..<done { _ = fw.table.unmap(virtual: va + UInt32(p) * 4096) }
      _ = fw.regions[region].free(va)
      try? DMA.unpin(pmt: pinned.pmt)
      return nil
    }
    // The tables are in memory the engine reads; its own TLB is told.
    croi_dma_barrier()
    host.engine.store32(LSIDRegister.base(lsid) + LSIDRegister.flushAll, 0)
    mapped.append(
      MappedBuffer(role: role, index: index, address: va, pages: pinned.addresses.count, pmt: pinned.pmt, region: region, buffer: buffer, size: size))
    return va
  }

  override func discard(_ role: PortRole) {
    guard let fw = firmware else { return }
    var keep: [MappedBuffer] = []
    for m in mapped {
      if m.role == role {
        for p in 0..<m.pages { _ = fw.table.unmap(virtual: m.address + UInt32(p) * 4096) }
        _ = fw.regions[m.region].free(m.address)
        try? DMA.unpin(pmt: m.pmt)
      } else {
        keep.append(m)
      }
    }
    mapped = keep
    croi_dma_barrier()
    host.engine.store32(LSIDRegister.base(lsid) + LSIDRegister.flushAll, 0)
  }

  override func submit(_ role: PortRole, index: Int, buffer: PoolBuffer, offset: Int, length: Int, flags: UInt32, tag: UInt64) -> Bool {
    guard firmware != nil, !dead, let va = address(role, index, buffer) else { return false }
    if role == .input {
      // The buffer's bytes were written by the client through its own mapping: out of the CPU's caches, and ordered
      // before the engine looks (linlon-vpu 02 section 2.6).
      try? VMO.cacheClean(buffer.vmo, offset: 0, length: buffer.size)
      croi_dma_barrier()
      var f: UInt32 = 0
      if flags & VideoFlags.endOfStream != 0 { f |= VPUBuffers.bitstreamEndOfStream }
      if flags & VideoFlags.config != 0 {
        f |= VPUBuffers.bitstreamConfig | VPUBuffers.bitstreamEndOfSubFrame
      } else if flags & VideoFlags.endOfStream == 0 || length > 0 {
        f |= VPUBuffers.bitstreamEndOfFrame | VPUBuffers.bitstreamFrameEnd
      }
      inputBacklog.append(
        VPUBuffers.bitstream(
          VPUBitstreamDescriptor(
            handle: UInt64(index), tag: tag, flags: f, allocated: UInt32(max(buffer.size - offset, 0)), offset: 0,
            length: UInt32(length), address: va + UInt32(offset))))
      inFlightInputs += 1
      if flags & VideoFlags.endOfStream != 0 { endsOfStream.append(index) }
    } else if let s = sequence {
      // A frame buffer before the first sequence waits in the session; it is queued when the sequence is answered.
      guard buffer.size >= s.frameBytes else { return false }
      // Whatever the CPU holds of the buffer (zeroing, a client's writes) goes to memory and out of the caches now, before the engine
      // writes it, so nothing is written back over the engine's pixels later (linlon-vpu 02 section 2.6).
      try? VMO.cacheCleanInvalidate(buffer.vmo, offset: 0, length: buffer.size)
      outputBacklog.append(
        VPUBuffers.emptyFrame(
          handle: UInt64(index), format: VPUBuffers.formatNV12, planes: [va, va + UInt32(s.chromaOffset), 0],
          strides: [UInt32(s.stride), UInt32(s.stride), 0], maxWidth: UInt16(truncatingIfNeeded: s.stride),
          maxHeight: UInt16(truncatingIfNeeded: s.allocation.planarHeight)))
    }
    queueBacklog()
    kick()
    return true
  }

  /// Puts what the rings have room for on them.
  func queueBacklog() {
    guard var l = link else { return }
    while let m = inputBacklog.first, l.queue(bitstream: m) { inputBacklog.removeFirst() }
    while let m = outputBacklog.first, l.queue(frame: m) { outputBacklog.removeFirst() }
    link = l
  }

  /// The doorbell, and the scheduler's switch-in if the session is off the cores (03 section 3.7.2).
  func kick() {
    host.lock.lock()
    if !resident {
      if (try? host.controller.enqueue(lsid: lsid, cores: cores)) != nil { scheduled = true }
    }
    host.controller.ring(lsid: lsid)
    host.lock.unlock()
    host.wake.ring()
  }

  // MARK: What the firmware says

  /// Serves the firmware's RPC, reads what it said and turns it into events (kept for `poll`, or kept out when `drop`
  /// says a flush is in progress). Rings the doorbell if it answered anything.
  @discardableResult
  func service() -> Bool {
    guard let fw = firmware, var l = link else { return false }
    if host.controller.raised() & (1 << UInt32(lsid)) != 0 { host.controller.acknowledge(lsid: lsid) }
    var spoke = false
    while host.allocLock.withLock({ fw.serveRPC() }) {
      spoke = true
      host.engine.store32(LSIDRegister.base(lsid) + LSIDRegister.flushAll, 0)
    }
    let got = l.receive()
    link = l
    if got.spoke { spoke = true }
    for e in got.events { translate(e) }
    queueBacklog()
    let (lines, read) = VPUPrintBuffer.drain(fw.printBuffer, limit: 16)
    if !lines.isEmpty {
      fw.printBuffer.store32(0, read)
      for t in lines {
        if printed.count >= 8 { printed.removeFirst() }
        printed.append(t)
      }
    }
    if spoke || !inputBacklog.isEmpty || !outputBacklog.isEmpty {
      host.lock.lock()
      host.controller.ring(lsid: lsid)
      host.lock.unlock()
    }
    return spoke
  }

  func fail(_ text: String) {
    dead = true
    lastError = text
    events.append(.failed(code: VideoError.engine, text: text))
  }

  func translate(_ e: VPUDecoderEvent) {
    switch e {
    case .switchedIn:
      resident = true
      scheduled = false
    case .switchedOut:
      resident = false
      scheduled = false
      // Work is left (a buffer in the firmware, or one waiting for room): it is switched in again at once.
      if inFlightInputs > 0 || !inputBacklog.isEmpty { kick() }
    case .running(let r):
      running = r
    case .ponged:
      ponged = true
    case .jobDequeued:
      // The firmware runs again only after a new job (03 section 3.7.3).
      if var l = link {
        _ = l.send(VPUMessages.job(cores: cores, frames: 0))
        link = l
      }
    case .sequence(let s):
      sequence = s
      if !s.isEightBit420 {
        fail("the stream isn't 8-bit 4:2:0 (chroma \(s.chroma), depth \(s.lumaDepth)): only that is taken as nv12")
      } else {
        events.append(
          .sequence(SequenceInfo(width: s.allocation.planarWidth, height: s.allocation.planarHeight, format: .nv12, buffers: s.buffers,
                                 frameBytes: s.frameBytes)))
      }
    case .input(let d):
      guard !flushingInput else { return }
      if inFlightInputs > 0 { inFlightInputs -= 1 }
      // The end of stream's descriptor is told by its flag, or by the buffer it was queued with.
      let index = Int(truncatingIfNeeded: d.handle)
      var ended = d.flags & VPUBuffers.bitstreamEndOfStream != 0
      if let k = endsOfStream.firstIndex(of: index) {
        endsOfStream.remove(at: k)
        ended = true
      }
      events.append(.inputDone(index: index, flags: ended ? VideoFlags.endOfStream : 0))
    case .frame(let f):
      let index = Int(truncatingIfNeeded: f.handle)
      var flags: UInt32 = 0
      if f.endOfStream { flags |= VideoFlags.endOfStream }
      if f.corrupt { flags |= VideoFlags.corrupt }
      if f.flags & VPUBuffers.frameReference != 0 { flags |= VideoFlags.reference }
      if f.flags & VPUBuffers.frameDecodeOnly != 0 { flags |= VideoFlags.decodeOnly }
      if f.hasPicture, !f.rejected, let s = sequence {
        let offset1 = f.planes[1] &- f.planes[0]
        let descriptor = FrameDescriptor(
          format: .nv12, width: UInt16(truncatingIfNeeded: f.visibleWidth), height: UInt16(truncatingIfNeeded: f.visibleHeight),
          stride0: UInt32(truncatingIfNeeded: f.strides[0]), offset1: offset1, stride1: UInt32(truncatingIfNeeded: f.strides[1]),
          allocatedHeight: UInt16(truncatingIfNeeded: s.allocation.planarHeight))
        frames += 1
        // Nothing wrote the buffer while the engine owned it (its lines were cleaned out when it was queued), so this only drops lines the CPU may have read in.
        for m in mapped where m.role == .output && m.index == index { try? VMO.cacheCleanInvalidate(m.buffer.vmo, offset: 0, length: m.size) }
        events.append(.frame(index: index, tag: f.tag, flags: flags, frame: descriptor, length: s.frameBytes))
      } else {
        // A frame buffer given back with no picture: by a flush (the session has it back already), or too small.
        if f.rejected { framesRejected += 1 }
        if !flushingOutput {
          events.append(.frame(index: index, tag: f.tag, flags: flags | (f.rejected ? VideoFlags.rejected : 0), frame: nil, length: 0))
        }
      }
    case .inputFlushed:
      inputFlushed = true
    case .outputFlushed:
      outputFlushed = true
    case .error(_, let text):
      fail("the firmware reported an error: \(text)")
    case .streamEvent(let code, let text):
      if code == 2 { fail("the firmware can't decode the stream: \(text)") }
    case .optionFailed(let text):
      lastError = "an option failed: " + text
    case .other:
      break
    }
  }

  var flushingInput = false
  var flushingOutput = false

  override func poll() -> [EngineEvent] {
    guard firmware != nil else { return [] }
    service()
    let out = events
    events = []
    return out
  }

  /// Sends the flush and waits for the firmware's answer, bounded; what the firmware returns meanwhile is not
  /// reported (the host has those buffers back), except pictures.
  override func flush(_ role: PortRole) -> Bool {
    guard firmware != nil, !dead, var l = link else { return !dead }
    let input = role == .input
    if input {
      inputFlushed = false
      flushingInput = true
      inputBacklog.removeAll()
      endsOfStream = []
    } else {
      outputFlushed = false
      flushingOutput = true
      outputBacklog.removeAll()
    }
    defer {
      flushingInput = false
      flushingOutput = false
    }
    guard l.send(input ? VPUDecodeMessage.inputFlushRequest : VPUDecodeMessage.outputFlushRequest) else { return false }
    link = l
    if input { inFlightInputs = 0 }
    kick()
    let clock = DeviceClock()
    let deadline = clock.now() + flushDeadline
    while clock.now() < deadline && !(input ? inputFlushed : outputFlushed) && !dead {
      service()
      clock.pause(nanoseconds: 100_000)
    }
    return (input ? inputFlushed : outputFlushed) && !dead
  }
}

/// How long the firmware has to answer a flush.
let flushDeadline: Int64 = 2_000_000_000
