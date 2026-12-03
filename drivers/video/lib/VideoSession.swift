// SPDX-License-Identifier: BSD-3-Clause

// A video session (D207): one codec in one direction, its control lines, its
// events, its two ports and the work between them. Its state is its own: a
// buffer index means something only in its own pool, and nothing a session
// does touches another's.
//
//   configuring   `codec`, `format`, `size` and `option` set it up
//   running       `start` made the engine; buffers are worked as they come
//   stopped       `stop`: submitted buffers wait, new ones are taken
//   awaiting      a decoder found a sequence it needs a frame pool for
//   closed        `close`, or the device went
//
// A decoder's sequence change is the engine's own flow (D207 point 7): the
// `sequence` event, then the client either says `reuse` (its pool already
// fits) or `flush out` and registers a new pool, and the decoder goes on
// with the input it held.

import IPC
import Node
import Ring
import Sys

public final class VideoSession: @unchecked Sendable {
  enum State {
    case configuring, running, stopped, awaiting, closed

    var name: String {
      switch self {
      case .configuring: "configuring"
      case .running: "running"
      case .stopped: "stopped"
      case .awaiting: "awaiting"
      case .closed: "closed"
      }
    }
  }

  public let id: Int
  /// The engine's session slot, or nil while it waits for one.
  public let lsid: Int?
  let spec: VideoDeviceSpec
  let account: ClientAccount
  let lock = Lock()

  // Configuration.
  var state = State.configuring
  var codec: String?
  var direction: VideoDirection?
  var format = FrameFormat.nv12
  var width = 0
  var height = 0
  var options: [EngineOption] = []
  var engine: SessionEngine?
  var refusal = ""

  // The ports.
  let input = VideoPort(.input)
  let output = VideoPort(.output)
  /// The timeline: a counter the client made, which the host adds one to for
  /// each completion with data in it.
  var timeline: TimelineBox?
  var timelineValue: UInt64 = 0

  // A decoder's sequence.
  var sequence: SequenceInfo?
  var pending: SequenceInfo?
  /// The output pool is empty or has been flushed since `pending` was found:
  /// a pool registered now is the answer to it.
  var freshPool = false

  // Events: the lines a read of ctl takes, from `eventBase`.
  var events: [String] = []
  var eventBase = 0
  var eventsPending = false
  static let maxEvents = 64

  // Counts.
  var frames: UInt64 = 0
  var bytesIn: UInt64 = 0
  var bytesOut: UInt64 = 0
  var errors: UInt64 = 0
  var sequences: UInt64 = 0
  /// Bytes the host copied between a client's buffer and the engine. Always 0:
  /// an engine reads and writes the client's buffers where they are.
  var copies: UInt64 = 0
  var parameters: [(id: UInt32, value: UInt64)] = []
  var charged = 0

  /// Told (outside the lock) that an event line is there to read.
  var notify: () -> Void = {}
  /// Told (outside the lock) that the session is over.
  var onClose: (VideoSession) -> Void = { _ in }

  init(id: Int, lsid: Int?, spec: VideoDeviceSpec, account: ClientAccount) {
    self.id = id
    self.lsid = lsid
    self.spec = spec
    self.account = account
  }

  /// Runs `body` under the lock, then tells whoever reads events if there is one.
  func sync<R>(_ body: () -> R) -> R {
    lock.lock()
    let r = body()
    unlock()
    return r
  }

  /// Leaves the lock, and tells whoever reads events if there is one.
  func unlock() {
    let tell = eventsPending
    eventsPending = false
    lock.unlock()
    if tell { notify() }
  }

  func emit(_ line: String) {
    events.append(line)
    if events.count > Self.maxEvents {
      events.removeFirst()
      eventBase += 1
    }
    eventsPending = true
  }

  func fail(_ code: Int32, _ text: String) {
    errors &+= 1
    emit("error \(code) \(text)")
  }

  /// The event at absolute index `cursor`, if there is one: its line and the next index.
  func event(at cursor: Int) -> (String, Int)? {
    sync {
      let from = max(cursor, eventBase)
      guard from - eventBase < events.count else { return nil }
      return (events[from - eventBase], from + 1)
    }
  }

  /// Where a ctl channel opened now begins reading: after the events so far.
  var eventEnd: Int { sync { eventBase + events.count } }

  // MARK: Control

  /// ctl's lines, each run in turn; a line that fails stops the rest.
  public func command(_ text: String) throws(NodeIPC.NodeError) {
    let all = VideoText.lines(text)
    guard !all.isEmpty else { throw .invalid }
    for words in all {
      guard let c = VideoCommand.parse(words) else { throw .invalid }
      var failure: NodeIPC.NodeError?
      sync {
        do throws(NodeIPC.NodeError) { try run(c) } catch { failure = error }
      }
      if let failure { throw failure }
      if case .close = c { onClose(self) }
      // What the command freed, taken from the rings.
      _ = serve(.input)
      _ = serve(.output)
    }
  }

  func run(_ c: VideoCommand) throws(NodeIPC.NodeError) {
    guard state != .closed else { throw .notFound }
    switch c {
    case .codec(let name, let d):
      guard state == .configuring else { throw .denied }
      var known = false
      for e in spec.catalog where VideoText.same(e.name, name) && e.direction == d { known = true }
      guard known, let made = spec.make(name, d) else { throw .unsupported }
      engine?.close()
      engine = made
      codec = name
      direction = d
    case .format(let f):
      guard state == .configuring else { throw .denied }
      format = f
    case .size(let w, let h):
      guard state == .configuring else { throw .denied }
      width = w
      height = h
    case .option(let name, let value):
      guard state == .configuring else { throw .denied }
      guard let engine else { throw .invalid }
      guard engine.accepts(option: name, value: value) else { throw .invalid }
      var found = false
      for i in options.indices where VideoText.same(options[i].name, name) {
        options[i].value = value
        found = true
      }
      if !found { options.append(EngineOption(name: name, value: value)) }
    case .start:
      try start()
    case .stop:
      guard state == .running || state == .awaiting || state == .stopped else { throw .denied }
      if state == .running { state = .stopped }
    case .flushIn:
      guard state != .configuring else { throw .denied }
      // An engine that works by itself gives its buffers back first: they are the client's only once it has.
      if let engine, engine.isAsynchronous {
        guard flushEngine(engine, .input) else { throw .io }
      }
      returnHeld(input, flags: VideoFlags.rejected)
      // What the decoder knew of the stream goes with its input.
      if direction == .decode {
        sequence = nil
        if state == .awaiting {
          pending = nil
          state = .running
          // That engine waits for its sequence's answer: it is flushed, and goes on with the pool it has.
          if let engine, engine.isAsynchronous { _ = flushEngine(engine, .output) }
        }
      }
    case .flushOut:
      guard state != .configuring else { throw .denied }
      if let engine, engine.isAsynchronous {
        guard flushEngine(engine, .output) else { throw .io }
      }
      returnHeld(output, flags: VideoFlags.rejected)
      output.pool.removeAll()
      engine?.discard(.output)
      freshPool = true
    case .reuse:
      guard state == .awaiting, let p = pending, output.poolHolds(count: p.buffers, size: p.frameBytes) else {
        throw .invalid
      }
      resume()
    case .close:
      closeLocked()
    }
  }

  func start() throws(NodeIPC.NodeError) {
    switch state {
    case .stopped:
      state = .running
      pump()
    case .configuring:
      guard let engine, let codec, let direction else { throw .invalid }
      guard input.rings != nil, output.rings != nil else { throw .invalid }
      if direction == .encode {
        guard format.frameBytes(width: width, height: height) != nil else { throw .invalid }
      }
      let config = EngineConfig(codec: codec, direction: direction, format: format, width: width, height: height,
                                options: options, lsid: lsid)
      switch engine.open(config) {
      case .refused(let why):
        refusal = why
        fail(VideoError.unsupported, why)
        throw .unsupported
      case .ok(let bytes):
        guard account.charge(bytes) else {
          engine.close()
          refusal = "the memory budget is spent"
          throw .denied
        }
        charged += bytes
      }
      state = .running
      pump()
    default:
      throw .denied
    }
  }

  func closeLocked() {
    guard state != .closed else { return }
    // The engine stops first: a buffer is the client's again only once nothing of the engine's writes to it.
    engine?.close()
    engine = nil
    returnHeld(input, flags: VideoFlags.rejected)
    returnHeld(output, flags: VideoFlags.rejected)
    for p in [input, output] {
      if let r = p.rings { r.dispatcher.unwatch(r.watch) }
      p.rings = nil
      p.pool.removeAll()
    }
    timeline = nil
    account.release(charged)
    charged = 0
    state = .closed
  }

  /// Ends the session: its buffers given back, its memory released, and the
  /// device told to take its directory away.
  public func close() {
    sync { closeLocked() }
    onClose(self)
  }

  // MARK: Ports

  func port(_ role: PortRole) -> VideoPort { role == .input ? input : output }

  /// A port's `attach`: its rings, one more buffer of its pool, or the timeline.
  func attach(_ role: PortRole, _ bulk: consuming NodeIPC.Bulk, _ dispatcher: IPCDispatcher) throws(NodeIPC.NodeError) {
    let kind = bulk.sqSlots > 0 || bulk.cqSlots > 0
      ? VideoAttach.rings : bulk.dataSize > 0 ? VideoAttach.buffer : VideoAttach.timeline
    let p = port(role)
    switch kind {
    case VideoAttach.rings:
      let sqSlots = Int(bulk.sqSlots), cqSlots = Int(bulk.cqSlots)
      let sqSize = RingLayout.size(slotSize: VideoRing.slotSize, count: sqSlots)
      let cqSize = RingLayout.size(slotSize: VideoRing.slotSize, count: cqSlots)
      guard let sqSize, let cqSize, sqSlots <= VideoPort.maxSlots, cqSlots <= VideoPort.maxSlots,
        UInt64(sqSize) <= bulk.cqOffset, bulk.cqOffset <= bulk.dataOffset,
        UInt64(cqSize) <= bulk.dataOffset - bulk.cqOffset, let size = try? VMO.size(bulk.memory),
        bulk.dataOffset <= UInt64(size), let mapping = try? VMO.map(bulk.memory, length: size)
      else { throw .invalid }
      let base = unsafe mapping.address
      guard let sq = unsafe NativeRing(attaching: base, size: Int(bulk.cqOffset), producer: false,
                                       slotSize: VideoRing.slotSize, format: VideoRing.submitFormat),
        let cq = unsafe NativeRing(attaching: base + Int(bulk.cqOffset), size: Int(bulk.dataOffset - bulk.cqOffset),
                                   producer: true, slotSize: VideoRing.slotSize, format: VideoRing.completionFormat),
        let bell = try? bulk.serverBell.duplicate(), let kept = try? bulk.serverBell.duplicate(),
        let clientKept = try? bulk.clientBell.duplicate()
      else { throw .invalid }
      let rings = PortRings(mapping: mapping, sq: sq, cq: cq, serverBell: kept, clientBell: clientKept,
                            sqSlots: sqSlots, cqSlots: cqSlots, dispatcher: dispatcher)
      let taken = sync { () -> Bool in
        guard state != .closed, p.rings == nil, p.pool.count <= cqSlots else { return false }
        p.rings = rings
        return true
      }
      guard taken else { throw .exists }
      do throws(Status) {
        rings.watch = try dispatcher.watch(bell, signals: Signals.positive) { [self] _ in serve(role) }
      } catch {
        sync { p.rings = nil }
        throw .io
      }
      _ = serve(role)  // what came before the attach
    case VideoAttach.buffer:
      guard let size = try? VMO.size(bulk.memory), size > 0, let mapping = try? VMO.map(bulk.memory, length: size) else {
        throw .invalid
      }
      let usable = min(size, Int(min(bulk.dataSize, UInt64(Int.max))))
      guard let held = try? bulk.memory.duplicate() else { throw .io }
      let buffer = PoolBuffer(vmo: held, mapping: mapping, size: usable)
      var failure: NodeIPC.NodeError?
      sync {
        if state == .closed {
          failure = .notFound
        } else if p.pool.count >= VideoPort.maxPool || p.pool.count >= (p.rings?.cqSlots ?? VideoPort.maxPool) {
          failure = .invalid
        } else {
          p.pool.append(buffer)
          if role == .output { resumeIfAnswered() }
        }
      }
      if let failure { throw failure }
      _ = serve(.input)
      _ = serve(.output)
    default:
      guard let candidate = try? bulk.serverBell.duplicate() else { throw .io }
      let box = TimelineBox(candidate)
      var failure: NodeIPC.NodeError?
      lock.lock()
      if state == .closed {
        failure = .notFound
      } else if timeline != nil {
        failure = .exists
      } else {
        timeline = box
      }
      unlock()
      if let failure { throw failure }
    }
  }

  /// The doorbell of `role`'s port rang (or something that frees its slots
  /// happened): takes the submit slots both ports' completion rings have
  /// room for and works them, until neither can go further, and then
  /// announces `role`'s sleep. False once a ring of `role`'s is broken, the
  /// pair done.
  func serve(_ role: PortRole) -> Bool {
    sync { () -> Bool in
      let p = port(role)
      guard let r = p.rings else { return false }
      if let rung = try? Counter.read(r.serverBell), rung > 0 { try? Counter.add(r.serverBell, -rung) }
      r.sq.endSleep()
      r.cq.endSleep()
      var live = true
      var again = true
      while again {
        again = false
        let before = input.held.count + output.held.count
        for q in [input, output] {
          let (alive, took) = drain(q, announce: q === p)
          if q === p { live = alive }
          if took { again = true }
        }
        // A buffer finished may have made room for the slots of the other port.
        if input.held.count + output.held.count != before { again = true }
      }
      return live
    }
  }

  /// A port's submit slots, as many as its completion ring has room for.
  /// With `announce` it ends with the sleep the doorbell wakes it from.
  /// Whether its rings hold together, and whether it took any slot.
  func drain(_ p: VideoPort, announce: Bool) -> (Bool, Bool) {
    guard let r = p.rings else { return (!announce, false) }
    var took = false
    var entry = [UInt8](repeating: 0, count: VideoRing.slotSize)
    while true {
      if r.sq.broken || r.cq.broken { return (false, took) }
      // A slot taken that holds a buffer will be completed on the completion
      // ring, so it is taken only with room for that.
      let space = r.cq.space()
      let held = UInt64(p.held.count)
      let room = space > held ? space - held : 0
      let ready = r.sq.ready()
      let n = min(ready, room)
      if n > 0 {
        for i in 0..<n {
          entry.withUnsafeMutableBytes { unsafe r.sq.get(i, to: $0.baseAddress!) }
          let slot = SubmitSlot(bytes: entry)
          take(p, slot)
        }
        took = true
        pump()
        if r.sq.release(n) { try? Counter.add(r.clientBell, 1) }
        continue
      }
      guard announce else { return (true, took) }
      if ready == 0 {
        if r.sq.prepareSleep() {
          if VideoPort.rungMeanwhile(r.serverBell) {
            r.sq.endSleep()
            continue
          }
          return (!r.sq.broken, took)
        }
        continue
      }
      // Slots wait: for the client to take completions, or for the engine.
      if space == 0 {
        if r.cq.prepareSleep() {
          if VideoPort.rungMeanwhile(r.serverBell) {
            r.cq.endSleep()
            continue
          }
          return (!r.cq.broken, took)
        }
        continue
      }
      return (true, took)
    }
  }

  /// One submit slot: a buffer the host now holds, or a parameter, or refused.
  func take(_ p: VideoPort, _ s: SubmitSlot) {
    p.submitted &+= 1
    if s.kind == VideoRing.kindParameter {
      guard p.role == .input, direction == .encode, state != .closed else {
        p.refused &+= 1
        fail(VideoError.badSlot, "parameter on the \(p.role.name) port")
        return
      }
      parameters.append((s.parameter, s.value))
      return
    }
    let b = Int(s.buffer)
    guard s.kind == VideoRing.kindBuffer, b < p.pool.count, !p.pool[b].host else {
      p.refused &+= 1
      fail(VideoError.badSlot, "buffer \(s.buffer) on the \(p.role.name) port")
      return
    }
    let size = p.pool[b].size
    let offset = Int(s.offset)
    // A length of 0 on a buffer for the host to fill is all of it from the offset.
    var length = Int(s.length)
    if length == 0, offset <= size, p.role == .output { length = size - offset }
    guard offset <= size, length <= size - offset else {
      p.refused &+= 1
      fail(VideoError.badSlot, "range of buffer \(s.buffer) on the \(p.role.name) port")
      return
    }
    p.pool[b].host = true
    p.held.append(Held(buffer: b, offset: offset, length: length, flags: s.flags, tag: s.tag))
  }

  /// Gives a held buffer back to the client, with what the host did to it.
  func finish(_ p: VideoPort, _ h: Held, flags: UInt32, length: Int, status: Int32 = 0, frame: FrameDescriptor? = nil,
              data: Bool = false) {
    p.pool[h.buffer].host = false
    var fence: UInt64 = 0
    if data {
      timelineValue &+= 1
      fence = timelineValue
      if let t = timeline { try? Counter.add(t.counter, 1) }
    }
    p.publish(Completion(flags: flags, tag: h.tag, buffer: UInt32(h.buffer), status: status, offset: UInt32(h.offset),
                         length: UInt32(length), fence: fence, frame: frame))
  }

  /// Every buffer a port holds, given back unused.
  func returnHeld(_ p: VideoPort, flags: UInt32) {
    for h in p.held { finish(p, h, flags: flags, length: 0) }
    p.held.removeAll()
  }

  // MARK: The work

  func pump() {
    guard let engine, state != .closed, state != .configuring else { return }
    if engine.isAsynchronous {
      pumpAsync(engine)
      return
    }
    guard state == .running else { return }
    if direction == .decode { pumpDecode() } else { pumpEncode() }
  }

  /// The engine's side of the work, for an engine that works by itself (`SessionEngine.isAsynchronous`): what it
  /// finished is taken first, then the buffers the client submitted since are given to it. Called from whoever
  /// polls the engine, and after each slot taken.
  func pumpAsync(_ engine: SessionEngine) {
    handle(engine.poll(), engine)
    guard state == .running else { return }
    var refused: [(PortRole, Int)] = []
    for role in [PortRole.input, .output] {
      let p = port(role)
      for i in p.held.indices where !p.held[i].queued {
        let h = p.held[i]
        if engine.submit(role, index: h.buffer, buffer: p.pool[h.buffer], offset: h.offset, length: h.length,
                         flags: h.flags, tag: h.tag) {
          p.held[i].queued = true
        } else {
          refused.append((role, h.buffer))
        }
      }
    }
    for (role, index) in refused {
      let p = port(role)
      guard let i = p.held.firstIndex(where: { $0.buffer == index }) else { continue }
      let h = p.held.remove(at: i)
      finish(p, h, flags: VideoFlags.rejected, length: 0, status: VideoError.engine)
      fail(VideoError.engine, "the engine couldn't take buffer \(index) of the \(role.name) port")
    }
  }

  /// What an engine that works by itself reported.
  func handle(_ events: [EngineEvent], _ engine: SessionEngine) {
    for event in events {
      switch event {
      case .inputDone(let index, let flags):
        guard let i = input.held.firstIndex(where: { $0.buffer == index && $0.queued }) else { continue }
        let h = input.held.remove(at: i)
        let last = flags & VideoFlags.endOfStream
        finish(input, h, flags: last, length: h.length)
        bytesIn &+= UInt64(h.length)
        if last != 0 { emit("eos") }
      case .frame(let index, let tag, let flags, let descriptor, let length):
        guard let i = output.held.firstIndex(where: { $0.buffer == index && $0.queued }) else { continue }
        var h = output.held.remove(at: i)
        h.tag = tag
        if let descriptor, length > 0 {
          finish(output, h, flags: VideoFlags.endOfFrame | flags, length: length, frame: descriptor, data: true)
          frames &+= 1
          bytesOut &+= UInt64(length)
        } else {
          // A buffer with no picture: the empty one that ends a stream, as the test codec gives it, or one the
          // engine gave back unused.
          let ends = flags & VideoFlags.endOfStream != 0 && flags & VideoFlags.rejected == 0
          finish(output, h, flags: ends ? flags : VideoFlags.rejected | flags, length: 0,
                 status: flags & VideoFlags.corrupt != 0 ? VideoError.corrupt : 0)
        }
      case .bitstream(let index, let tag, let flags, let offset, let length):
        guard let i = output.held.firstIndex(where: { $0.buffer == index && $0.queued }) else { continue }
        var h = output.held.remove(at: i)
        h.tag = tag
        if length > 0 {
          h.offset += offset
          finish(output, h, flags: VideoFlags.endOfFrame | flags, length: length, data: true)
          frames &+= 1
          bytesOut &+= UInt64(length)
        } else {
          // Nothing in the buffer: the one that ends the stream, or one the engine gave back unused.
          let ends = flags & VideoFlags.endOfStream != 0 && flags & VideoFlags.rejected == 0
          finish(output, h, flags: ends ? flags : VideoFlags.rejected | flags, length: 0)
        }
      case .sequence(let s):
        if sequence == s {
          // The same sequence again: nothing for the client to answer.
          if flushEngine(engine, .output) { requeueOutput() } else { stopped("the engine didn't answer a flush") }
        } else {
          pending = s
          state = .awaiting
          freshPool = output.pool.isEmpty
          sequences &+= 1
          emit("sequence \(s.width) \(s.height) \(s.format.name) \(s.buffers)")
        }
      case .failed(let code, let text):
        stopped(text, code: code)
      }
    }
  }

  /// Has the engine hand back a port's buffers and takes what it finished meanwhile (pictures that came before the
  /// flush reached them), so no stale report outlives the flush.
  func flushEngine(_ engine: SessionEngine, _ role: PortRole) -> Bool {
    guard engine.flush(role) else { return false }
    handle(engine.poll(), engine)
    return true
  }

  /// The output buffers the engine handed back are the host's again, to be given to it afresh.
  func requeueOutput() {
    for i in output.held.indices { output.held[i].queued = false }
  }

  /// The engine failed: the session stops, its buffers go back.
  func stopped(_ text: String, code: Int32 = VideoError.engine) {
    fail(code, text)
    refusal = text
    returnHeld(input, flags: VideoFlags.rejected)
    returnHeld(output, flags: VideoFlags.rejected)
    state = .stopped
  }

  /// Works the engine of a session that has one by itself; whether it still has work in flight.
  public func pollEngine() -> Bool {
    lock.lock()
    var busy = false
    if let e = engine, e.isAsynchronous, state != .closed, state != .configuring {
      pump()
      busy = e.wantsPolling
    }
    unlock()
    return busy
  }

  func pumpDecode() {
    guard let engine else { return }
    while let h = input.held.first {
      // An end of stream with no data: the next frame buffer comes back empty, ending it.
      if h.length == 0, h.flags & VideoFlags.endOfStream != 0 {
        guard let o = output.held.first else { return }
        output.held.removeFirst()
        finish(output, o, flags: VideoFlags.endOfStream, length: 0)
        input.held.removeFirst()
        finish(input, h, flags: VideoFlags.endOfStream, length: 0)
        emit("eos")
        continue
      }
      let bits = unsafe UnsafeRawBufferPointer(input.bytes(h))
      var s: SequenceInfo
      switch unsafe engine.probe(bits) {
      case .corrupt:
        input.held.removeFirst()
        finish(input, h, flags: VideoFlags.corrupt | VideoFlags.rejected, length: 0, status: VideoError.corrupt)
        fail(VideoError.corrupt, "not a bitstream of \(codec ?? "the codec")")
        continue
      case .config:
        input.held.removeFirst()
        finish(input, h, flags: VideoFlags.config, length: h.length)
        bytesIn &+= UInt64(h.length)
        continue
      case .sequence(let found):
        s = found
      }
      if sequence != s {
        pending = s
        state = .awaiting
        freshPool = output.pool.isEmpty
        sequences &+= 1
        emit("sequence \(s.width) \(s.height) \(s.format.name) \(s.buffers)")
        return
      }
      guard let o = output.held.first else { return }
      if o.length < s.frameBytes {
        output.held.removeFirst()
        finish(output, o, flags: VideoFlags.rejected, length: 0, status: VideoError.tooSmall)
        fail(VideoError.tooSmall, "a frame needs \(s.frameBytes) bytes")
        continue
      }
      input.held.removeFirst()
      do throws(EngineFault) {
        let frame = try unsafe engine.decode(bits, into: output.bytes(o), sequence: s)
        output.held.removeFirst()
        let last = h.flags & VideoFlags.endOfStream
        var tagged = o
        tagged.tag = h.tag
        finish(output, tagged, flags: VideoFlags.endOfFrame | VideoFlags.sync | last, length: frame.length,
               frame: frame.descriptor, data: true)
        finish(input, h, flags: last, length: h.length)
        frames &+= 1
        bytesIn &+= UInt64(h.length)
        bytesOut &+= UInt64(frame.length)
        if last != 0 { emit("eos") }
      } catch {
        finish(input, h, flags: VideoFlags.corrupt | VideoFlags.rejected, length: 0, status: VideoError.corrupt)
        fail(VideoError.corrupt, "the codec refused a picture")
      }
    }
  }

  func pumpEncode() {
    guard let engine, let codec, let direction else { return }
    let config = EngineConfig(codec: codec, direction: direction, format: format, width: width, height: height,
                              options: options)
    let need = format.frameBytes(width: width, height: height) ?? 0
    while let h = input.held.first {
      if h.length == 0, h.flags & VideoFlags.endOfStream != 0 {
        guard let o = output.held.first else { return }
        output.held.removeFirst()
        finish(output, o, flags: VideoFlags.endOfStream, length: 0)
        input.held.removeFirst()
        finish(input, h, flags: VideoFlags.endOfStream, length: 0)
        emit("eos")
        continue
      }
      guard h.length >= need else {
        input.held.removeFirst()
        finish(input, h, flags: VideoFlags.rejected, length: 0, status: VideoError.badSlot)
        fail(VideoError.badSlot, "a frame is \(need) bytes")
        continue
      }
      guard let o = output.held.first else { return }
      do throws(EngineFault) {
        let unit = try unsafe engine.encode(UnsafeRawBufferPointer(input.bytes(h)), into: output.bytes(o), config: config)
        output.held.removeFirst()
        input.held.removeFirst()
        let last = h.flags & VideoFlags.endOfStream
        var tagged = o
        tagged.tag = h.tag
        finish(output, tagged, flags: VideoFlags.endOfFrame | (unit.keyFrame ? VideoFlags.sync : 0) | last,
               length: unit.length, data: true)
        finish(input, h, flags: last, length: h.length)
        frames &+= 1
        bytesIn &+= UInt64(h.length)
        bytesOut &+= UInt64(unit.length)
        if last != 0 { emit("eos") }
      } catch {
        // The frame stays; the buffer that was too small goes back and the next is tried.
        output.held.removeFirst()
        finish(output, o, flags: VideoFlags.rejected, length: 0, status: VideoError.tooSmall)
        fail(VideoError.tooSmall, "the output buffer is too small")
      }
    }
  }

  // MARK: A sequence change's answer

  /// A frame pool registered after the sequence was found: its answer, if it fits.
  func resumeIfAnswered() {
    guard state == .awaiting, freshPool, let p = pending, output.poolHolds(count: p.buffers, size: p.frameBytes) else {
      return
    }
    resume()
  }

  func resume() {
    sequence = pending
    pending = nil
    freshPool = false
    state = .running
    if let engine, engine.isAsynchronous {
      // The engine stopped at its sequence: it goes on once its output is flushed, and is then given the pool.
      if flushEngine(engine, .output) { requeueOutput() } else { stopped("the engine didn't answer a flush") }
    }
    pump()
  }

  // MARK: Text

  public var statusText: String {
    sync {
      var s = "session \(id)\nstate \(state.name)\n"
      s += "codec \(codec ?? "-") \(direction?.name ?? "-")\nformat \(format.name)\nsize \(width) \(height)\n"
      for o in options { s += "option \(o.name) \(o.value)\n" }
      if let slot = lsid { s += "lsid \(slot)\n" } else { s += "lsid -\n" }
      if let q = sequence { s += "sequence \(q.width) \(q.height) \(q.format.name) \(q.buffers) \(q.frameBytes)\n" }
      if let q = pending { s += "pending \(q.width) \(q.height) \(q.format.name) \(q.buffers) \(q.frameBytes)\n" }
      for p in [input, output] {
        s += "\(p.role.name) rings "
        if let r = p.rings { s += "\(r.sqSlots) \(r.cqSlots)" } else { s += "-" }
        s += " pool \(p.pool.count) held \(p.held.count) submitted \(p.submitted) completed \(p.completed)"
        s += " refused \(p.refused)\n"
      }
      for p in parameters { s += "parameter \(p.id) \(p.value)\n" }
      s += "frames \(frames) bytes-in \(bytesIn) bytes-out \(bytesOut) sequences \(sequences) errors \(errors)\n"
      s += "timeline \(timelineValue)\ncopies \(copies)\n"
      s += "memory \(charged) of \(account.limit)\n"
      if let e = engine { for l in e.statusLines { s += "engine \(l)\n" } }
      if !refusal.isEmpty { s += "refused \(refusal)\n" }
      return s
    }
  }
}
