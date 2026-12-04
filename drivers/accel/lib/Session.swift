// SPDX-License-Identifier: BSD-3-Clause

// An accelerator session (D208): one model, its control lines, its events, its two ports and the jobs between them.
// Its state is its own: a buffer index means something only in its own pool, and nothing a session does touches
// another's.
//
//   empty    no model: a container may be attached at `model`, and `load` makes the model of it
//   loaded   a model: tensor buffers may be attached at `io`, and jobs submitted
//   closed   `close`, or the device went
//
// A job is a submit slot naming a buffer for each tensor of the model. It is queued, run when the device's worker
// takes it (one job at a time on the device, in the order the sessions' queues are served), and answered with a
// completion slot. A buffer a job names is the host's from the submit until the completion. `abort` ends the job
// that runs (its pool is aborted and destroyed, the backend's recovery) and answers the queued ones aborted.

import IPC
import Node
import Ring
import Sys

/// The `.vxm` a client attached at `model`: its VMO and where it is mapped.
final class ModelSource {
  let vmo: Handle
  let mapping: Mapping
  let count: Int
  init(vmo: consuming Handle, mapping: consuming Mapping, count: Int) {
    self.vmo = vmo
    self.mapping = mapping
    self.count = count
  }
}

/// What the client attached as the rings.
final class AccelRings {
  let mapping: Mapping
  var sq: NativeRing
  var cq: NativeRing
  let serverBell: Handle
  let clientBell: Handle
  let sqSlots: Int
  let cqSlots: Int
  var watch: UInt64 = 0
  let dispatcher: IPCDispatcher

  init(mapping: consuming Mapping, sq: consuming NativeRing, cq: consuming NativeRing, serverBell: consuming Handle,
       clientBell: consuming Handle, sqSlots: Int, cqSlots: Int, dispatcher: IPCDispatcher) {
    self.mapping = mapping
    self.sq = sq
    self.cq = cq
    self.serverBell = serverBell
    self.clientBell = clientBell
    self.sqSlots = sqSlots
    self.cqSlots = cqSlots
    self.dispatcher = dispatcher
  }
}

/// The timeline's counter, the client's, which the host adds to.
final class AccelTimeline {
  let counter: Handle
  init(_ counter: consuming Handle) { self.counter = counter }
}

/// A client's tensor buffer, pinned. The host never maps it: the device reads and writes it where it is.
final class AccelBuffer {
  let vmo: Handle
  let size: Int
  let pinned: PinnedBuffer
  /// With the host, between a submit and its completion.
  var host = false

  init(vmo: consuming Handle, size: Int, pinned: PinnedBuffer) {
    self.vmo = vmo
    self.size = size
    self.pinned = pinned
  }
}

struct AccelJob {
  var number: UInt64
  var tag: UInt64
  var inputs: [Int]
  var outputs: [Int]
}

/// A job taken to run: what the device's worker needs, and where to say how it ended.
public struct AccelWork {
  let session: AccelSession
  let job: AccelJob
  let model: AccelModel
  let inputs: [UInt64]
  let outputs: [UInt64]
  let stop: StopFlag

  /// Runs it (waiting for the device) and tells its session how it ended.
  public func run() {
    let outcome = model.run(inputs: inputs, outputs: outputs, stop: stop)
    session.finish(job, outcome)
  }
}

public final class AccelSession: @unchecked Sendable {
  enum State {
    case empty, loaded, closed

    var name: String {
      switch self {
      case .empty: "empty"
      case .loaded: "loaded"
      case .closed: "closed"
      }
    }
  }

  public enum Port: Sendable {
    case model, io
    public var name: String { self == .model ? "model" : "io" }
  }

  public let id: Int
  let backend: AccelBackend
  let account: AccelBudget
  let lock = Lock()

  var state = State.empty
  var model: AccelModel?
  var source: ModelSource?
  var loading = false
  /// A job runs, or the session was closed while one did: the model's memory stays until it ends.
  var closing = false

  // The io port.
  var rings: AccelRings?
  var pool: [AccelBuffer] = []
  var timeline: AccelTimeline?
  var timelineValue: UInt64 = 0
  var queue: [AccelJob] = []
  var running: AccelJob?
  var stop = StopFlag()
  var nextJob: UInt64 = 1
  static let maxPool = 64
  static let maxSlots = 256

  // Events: the lines a read of ctl takes, from `eventBase`.
  var events: [String] = []
  var eventBase = 0
  var eventsPending = false
  static let maxEvents = 64

  // Counts.
  var submitted: UInt64 = 0
  var completed: UInt64 = 0
  var failed: UInt64 = 0
  var aborted: UInt64 = 0
  var refused: UInt64 = 0
  var lastRunMicroseconds: Int64 = -1
  var loadMilliseconds: Int64 = -1
  /// Bytes the host copied between a client's buffer and the device. Always 0: the device reads and writes the
  /// client's buffers where they are.
  var copies: UInt64 = 0
  var charged = 0
  var modelCharged = 0

  /// Told (outside the lock) that an event line is there to read.
  var notify: () -> Void = {}
  /// Told that a job is queued: the device's worker should look.
  var work: () -> Void = {}
  /// Told that the session is over.
  var onClose: (AccelSession) -> Void = { _ in }

  init(id: Int, backend: AccelBackend, account: AccelBudget) {
    self.id = id
    self.backend = backend
    self.account = account
  }

  func sync<R>(_ body: () -> R) -> R {
    lock.lock()
    let r = body()
    unlock()
    return r
  }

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

  func fail(_ code: Int32, _ text: String) { emit("error \(code) \(text)") }

  /// The event at absolute index `cursor`, if there is one: its line and the next index.
  func event(at cursor: Int) -> (String, Int)? {
    sync {
      let from = max(cursor, eventBase)
      guard from - eventBase < events.count else { return nil }
      return (events[from - eventBase], from + 1)
    }
  }

  var eventEnd: Int { sync { eventBase + events.count } }
  var isClosed: Bool { sync { state == .closed } }

  // MARK: Control

  /// ctl's lines, each run in turn; a line that fails stops the rest.
  public func command(_ text: String) throws(NodeIPC.NodeError) {
    let all = AccelText.lines(text)
    guard !all.isEmpty else { throw .invalid }
    for words in all {
      guard let c = AccelCommand.parse(words) else { throw .invalid }
      switch c {
      case .load: try load()
      case .unload: try unload()
      case .abort: try abort()
      case .close:
        close()
        return
      }
    }
  }

  /// Makes the model of the container attached at `model`.
  func load() throws(NodeIPC.NodeError) {
    var failure: NodeIPC.NodeError?
    var picked: ModelSource?
    sync {
      if state == .closed {
        failure = .notFound
      } else if state != .empty || loading {
        failure = .exists
      } else if let s = source {
        picked = s
        loading = true
      } else {
        failure = .invalid
      }
    }
    if let failure { throw failure }
    guard let picked else { throw .invalid }
    let image = unsafe ModelImage(base: UnsafeRawPointer(picked.mapping.address), count: picked.count)
    let made: AccelModel
    do throws(AccelError) { made = try backend.load(image) } catch {
      sync {
        loading = false
        // A container the backend refuses is let go: another may be attached.
        source = nil
        fail(error.code, error.text)
      }
      throw .unsupported
    }
    var outcome: NodeIPC.NodeError?
    sync {
      loading = false
      if state == .closed {
        outcome = .notFound
      } else if !account.charge(made.bytes) {
        outcome = .denied
        fail(AccelCode.budget, "the memory budget is spent")
      } else {
        model = made
        modelCharged = made.bytes
        loadMilliseconds = made.loadMilliseconds
        source = nil
        state = .loaded
        emit("loaded \(made.inputs.count) \(made.outputs.count)")
      }
    }
    if let outcome {
      made.release()
      throw outcome
    }
  }

  func unload() throws(NodeIPC.NodeError) {
    var failure: NodeIPC.NodeError?
    var old: AccelModel?
    sync {
      guard state == .loaded else {
        failure = state == .closed ? .notFound : .invalid
        return
      }
      guard running == nil, queue.isEmpty else {
        failure = .denied
        return
      }
      old = model
      model = nil
      account.release(modelCharged)
      modelCharged = 0
      state = .empty
      emit("unloaded")
    }
    if let failure { throw failure }
    old?.release()
  }

  /// Ends the job that runs and answers the queued ones aborted.
  func abort() throws(NodeIPC.NodeError) {
    var failure: NodeIPC.NodeError?
    sync {
      guard state != .closed else {
        failure = .notFound
        return
      }
      if running != nil { stop.raise() }
      let dropped = queue
      queue.removeAll()
      for j in dropped {
        release(j)
        aborted &+= 1
        publishLocked(JobCompletion(tag: j.tag, status: AccelCode.aborted, fence: 0, job: j.number))
      }
      emit("aborted \(dropped.count + (running == nil ? 0 : 1))")
    }
    if let failure { throw failure }
  }

  /// Ends the session: the running job aborted, its buffers unpinned and its memory released once nothing of the
  /// device's runs on them, and the device told to take its directory away.
  public func close() {
    sync { closeLocked() }
    onClose(self)
  }

  func closeLocked() {
    guard state != .closed else { return }
    state = .closed
    if let r = rings { r.dispatcher.unwatch(r.watch) }
    rings = nil
    timeline = nil
    source = nil
    for j in queue { release(j) }
    queue.removeAll()
    if running != nil {
      // The device is using them: the job ends, then they go.
      closing = true
      stop.raise()
    } else {
      releaseResourcesLocked()
    }
  }

  func releaseResourcesLocked() {
    for b in pool {
      backend.unpin(b.pinned.token)
      account.release(b.size)
    }
    pool.removeAll()
    model?.release()
    model = nil
    account.release(modelCharged + charged)
    modelCharged = 0
    charged = 0
  }

  // MARK: Ports

  /// A port's `attach`: the model container at `model`; at `io` the rings, one more buffer of the pool, or the
  /// timeline.
  func attach(_ port: Port, _ bulk: consuming NodeIPC.Bulk, _ dispatcher: IPCDispatcher) throws(NodeIPC.NodeError) {
    let kind = AccelAttach(sqSlots: bulk.sqSlots, cqSlots: bulk.cqSlots, dataSize: bulk.dataSize)
    switch (port, kind) {
    case (.model, .buffer):
      guard let size = try? VMO.size(bulk.memory), size > 0, bulk.dataSize <= UInt64(size),
        let mapping = try? VMO.map(bulk.memory, length: size, writable: false), let held = try? bulk.memory.duplicate()
      else { throw .invalid }
      let made = ModelSource(vmo: held, mapping: mapping, count: Int(bulk.dataSize))
      var failure: NodeIPC.NodeError?
      sync {
        if state == .closed {
          failure = .notFound
        } else if state != .empty || source != nil || loading {
          failure = .exists
        } else {
          source = made
        }
      }
      if let failure { throw failure }
    case (.io, .rings):
      try attachRings(bulk, dispatcher)
    case (.io, .buffer):
      try attachBuffer(bulk)
    case (.io, .timeline):
      guard let candidate = try? bulk.serverBell.duplicate() else { throw .io }
      let box = AccelTimeline(candidate)
      var failure: NodeIPC.NodeError?
      sync {
        if state == .closed {
          failure = .notFound
        } else if timeline != nil {
          failure = .exists
        } else {
          timeline = box
        }
      }
      if let failure { throw failure }
    default:
      throw .invalid
    }
  }

  func attachRings(_ bulk: consuming NodeIPC.Bulk, _ dispatcher: IPCDispatcher) throws(NodeIPC.NodeError) {
    let sqSlots = Int(bulk.sqSlots), cqSlots = Int(bulk.cqSlots)
    let sqSize = RingLayout.size(slotSize: AccelRing.slotSize, count: sqSlots)
    let cqSize = RingLayout.size(slotSize: AccelRing.slotSize, count: cqSlots)
    guard let sqSize, let cqSize, sqSlots <= Self.maxSlots, cqSlots <= Self.maxSlots,
      UInt64(sqSize) <= bulk.cqOffset, bulk.cqOffset <= bulk.dataOffset, UInt64(cqSize) <= bulk.dataOffset - bulk.cqOffset,
      let size = try? VMO.size(bulk.memory), bulk.dataOffset <= UInt64(size), let mapping = try? VMO.map(bulk.memory, length: size)
    else { throw .invalid }
    let base = unsafe mapping.address
    guard let sq = unsafe NativeRing(attaching: base, size: Int(bulk.cqOffset), producer: false, slotSize: AccelRing.slotSize,
                                     format: AccelRing.submitFormat),
      let cq = unsafe NativeRing(attaching: base + Int(bulk.cqOffset), size: Int(bulk.dataOffset - bulk.cqOffset), producer: true,
                                 slotSize: AccelRing.slotSize, format: AccelRing.completionFormat),
      let bell = try? bulk.serverBell.duplicate(), let kept = try? bulk.serverBell.duplicate(),
      let clientKept = try? bulk.clientBell.duplicate()
    else { throw .invalid }
    let made = AccelRings(mapping: mapping, sq: sq, cq: cq, serverBell: kept, clientBell: clientKept, sqSlots: sqSlots, cqSlots: cqSlots,
                          dispatcher: dispatcher)
    let taken = sync { () -> Bool in
      guard state != .closed, rings == nil else { return false }
      rings = made
      return true
    }
    guard taken else { throw .exists }
    do throws(Status) {
      made.watch = try dispatcher.watch(bell, signals: Signals.positive) { [self] _ in serve() }
    } catch {
      sync { rings = nil }
      throw .io
    }
    _ = serve()  // what came before the attach
  }

  func attachBuffer(_ bulk: consuming NodeIPC.Bulk) throws(NodeIPC.NodeError) {
    guard let size = try? VMO.size(bulk.memory), size > 0, bulk.dataSize <= UInt64(size), let held = try? bulk.memory.duplicate()
    else { throw .invalid }
    let usable = size
    var failure: NodeIPC.NodeError?
    sync {
      if state == .closed {
        failure = .notFound
      } else if pool.count >= Self.maxPool {
        failure = .invalid
      } else if !account.charge(usable) {
        failure = .denied
      }
    }
    if let failure { throw failure }
    // Pinned outside the lock: a kernel call.
    guard let pinned = backend.pin(held, size: usable) else {
      account.release(usable)
      throw .unsupported
    }
    let buffer = AccelBuffer(vmo: held, size: usable, pinned: pinned)
    var late = false
    sync {
      if state == .closed || pool.count >= Self.maxPool { late = true } else { pool.append(buffer) }
    }
    if late {
      backend.unpin(pinned.token)
      account.release(usable)
      throw .notFound
    }
  }

  // MARK: The rings

  /// The doorbell rang (or something that frees slots happened): takes the submit slots the completion ring has room
  /// for. False once a ring is broken, the pair done.
  func serve() -> Bool { sync { drainLocked() } }

  func drainLocked() -> Bool {
    guard let r = rings else { return false }
    if let rung = try? Counter.read(r.serverBell), rung > 0 { try? Counter.add(r.serverBell, -rung) }
    r.sq.endSleep()
    r.cq.endSleep()
    var entry = [UInt8](repeating: 0, count: AccelRing.slotSize)
    while true {
      if r.sq.broken || r.cq.broken { return false }
      // A slot taken is answered on the completion ring, so it is taken only with room for that.
      let space = r.cq.space()
      let outstanding = UInt64(queue.count + (running == nil ? 0 : 1))
      let room = space > outstanding ? space - outstanding : 0
      let ready = r.sq.ready()
      let n = min(ready, room)
      if n > 0 {
        for i in 0..<n {
          entry.withUnsafeMutableBytes { unsafe r.sq.get(i, to: $0.baseAddress!) }
          take(SubmitJob(bytes: entry))
        }
        if r.sq.release(n) { try? Counter.add(r.clientBell, 1) }
        work()
        continue
      }
      if ready == 0 {
        if r.sq.prepareSleep() {
          if Self.rungMeanwhile(r.serverBell) {
            r.sq.endSleep()
            continue
          }
          return !r.sq.broken
        }
        continue
      }
      // Slots wait for the client to take completions.
      if r.cq.prepareSleep() {
        if Self.rungMeanwhile(r.serverBell) {
          r.cq.endSleep()
          continue
        }
        return !r.cq.broken
      }
    }
  }

  /// Whether `bell` rang since it was last cleared, clearing it (as the video class's: a side about to sleep asks
  /// this after saying so).
  static func rungMeanwhile(_ bell: borrowing Handle) -> Bool {
    guard let rung = try? Counter.read(bell), rung > 0 else { return false }
    try? Counter.add(bell, -rung)
    return true
  }

  /// One submit slot: a job queued, with its buffers the host's, or refused with a completion that says why.
  func take(_ s: SubmitJob) {
    submitted &+= 1
    let number = nextJob
    nextJob &+= 1
    func refuse(_ why: String) {
      refused &+= 1
      fail(AccelCode.badSlot, "job \(number): \(why)")
      publishLocked(JobCompletion(tag: s.tag, status: AccelCode.badSlot, fence: 0, job: number))
    }
    guard state == .loaded, let m = model else { return refuse("no model is loaded") }
    guard s.kind == AccelRing.kindJob, s.flags == 0 else { return refuse("not a job slot") }
    var ins: [Int] = []
    var outs: [Int] = []
    var used: [Int] = []
    for side in 0..<2 {
      let tensors = side == 0 ? m.inputs : m.outputs
      let named = side == 0 ? s.inputs : s.outputs
      for i in 0..<AccelRing.maxTensors {
        if i >= tensors.count {
          guard named[i] == AccelRing.none else { return refuse("a buffer is named for a tensor the model hasn't") }
          continue
        }
        let b = Int(named[i])
        guard named[i] != AccelRing.none, b < pool.count else { return refuse("buffer \(named[i]) is not in the pool") }
        guard !pool[b].host, !used.contains(b) else { return refuse("buffer \(b) is held or named twice") }
        guard pool[b].size >= tensors[i].size else { return refuse("buffer \(b) is smaller than its tensor") }
        used.append(b)
        if side == 0 { ins.append(b) } else { outs.append(b) }
      }
    }
    for b in used { pool[b].host = true }
    queue.append(AccelJob(number: number, tag: s.tag, inputs: ins, outputs: outs))
  }

  /// A completion on the completion ring, and the client's doorbell rung if it sleeps. The room was reserved when the
  /// slot was taken.
  func publishLocked(_ c: JobCompletion) {
    completed &+= 1
    guard let r = rings, r.cq.space() > 0 else { return }
    c.bytes.withUnsafeBytes { unsafe r.cq.slot(0).copyMemory(from: $0.baseAddress!, byteCount: AccelRing.slotSize) }
    if r.cq.publish(1) { try? Counter.add(r.clientBell, 1) }
  }

  func release(_ j: AccelJob) {
    for b in j.inputs + j.outputs where b < pool.count { pool[b].host = false }
  }

  // MARK: The device's side

  /// The next job to run, if the session has one and none runs: the device's worker calls this, runs it and the work
  /// tells the session how it ended.
  public func takeWork() -> AccelWork? {
    sync { () -> AccelWork? in
      guard state == .loaded, running == nil, !queue.isEmpty, let m = model else { return nil }
      let j = queue.removeFirst()
      running = j
      stop = StopFlag()
      return AccelWork(
        session: self, job: j, model: m, inputs: j.inputs.map { pool[$0].pinned.base }, outputs: j.outputs.map { pool[$0].pinned.base },
        stop: stop)
    }
  }

  func finish(_ j: AccelJob, _ o: JobOutcome) {
    sync {
      running = nil
      release(j)
      var fence: UInt64 = 0
      if o.status == 0 {
        timelineValue &+= 1
        fence = timelineValue
        if let t = timeline { try? Counter.add(t.counter, 1) }
        lastRunMicroseconds = o.microseconds
      } else {
        if o.status == AccelCode.aborted { aborted &+= 1 } else { failed &+= 1 }
        fail(o.status, o.text.isEmpty ? "job \(j.number) did not end" : o.text)
      }
      publishLocked(JobCompletion(tag: j.tag, status: o.status, microseconds: UInt64(max(0, o.microseconds)), fence: fence, job: j.number))
      if closing {
        closing = false
        releaseResourcesLocked()
      } else {
        _ = drainLocked()
        if !queue.isEmpty { work() }
      }
    }
  }

  // MARK: Text

  var hasWork: Bool { sync { state == .loaded && running == nil && !queue.isEmpty } }

  /// The `model` port's line: what is attached to it.
  public func portText(_ port: Port) -> String {
    sync {
      switch port {
      case .model:
        return "model \(source == nil ? "none" : "attached \(source!.count) bytes") state \(state.name)\n"
      case .io:
        var s = "io rings "
        if let r = rings { s += "\(r.sqSlots) \(r.cqSlots)" } else { s += "-" }
        var held = 0
        for b in pool where b.host { held += 1 }
        return s + " pool \(pool.count) held \(held) submitted \(submitted) completed \(completed) refused \(refused)\n"
      }
    }
  }

  public var statusText: String {
    sync {
      var s = "session \(id)\nstate \(state.name)\n"
      if let m = model {
        s += "model \(backend.name) \(backend.target) bytes \(modelCharged)\n"
        for t in m.inputs { s += "input \(t.index) \(t.dataType) \(t.size) scale-bits \(t.scaleBits) zero-point \(t.zeroPoint)\n" }
        for t in m.outputs { s += "output \(t.index) \(t.dataType) \(t.size) scale-bits \(t.scaleBits) zero-point \(t.zeroPoint)\n" }
      } else {
        s += "model -\n"
      }
      s += "io rings "
      if let r = rings { s += "\(r.sqSlots) \(r.cqSlots)" } else { s += "-" }
      var held = 0
      for b in pool where b.host { held += 1 }
      s += " pool \(pool.count) held \(held) submitted \(submitted) completed \(completed) refused \(refused)\n"
      s += "jobs queued \(queue.count) running \(running == nil ? 0 : 1) failed \(failed) aborted \(aborted)\n"
      s += "timeline \(timelineValue)\ncopies \(copies)\n"
      s += "memory \(modelCharged + charged) of \(account.limit)\n"
      if loadMilliseconds >= 0 {
        s += "budget name=\(backend.budgetPrefix).model_load_ms value=\(loadMilliseconds) unit=ms limit=5000\n"
      }
      if lastRunMicroseconds >= 0 {
        s += "budget name=\(backend.budgetPrefix).model_run_us value=\(lastRunMicroseconds) unit=us limit=5000000\n"
      }
      return s
    }
  }
}
