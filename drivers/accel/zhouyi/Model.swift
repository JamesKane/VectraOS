// SPDX-License-Identifier: BSD-3-Clause

// bin/zhouyi's models (zhouyi(3), accel(3)): the backend of the accelerator class. A model container (a `.vxm`, vxm(5))
// is read in place, its graph placed in pinned memory, chained and kept; a job patches the addresses of its tensors to
// the client's buffers (pinned for the unit, contiguous, within 2 GiB of the RAM's start, the base of ASID 0 and ASID 1), runs the
// chain on command pool 0 and waits for it, and the pool is destroyed.

import CroiMMIO
import DriverHost
import Node
import Sys

/// How long a job has to run (the vendor's own figure for the ResNet-50 is 3 ms).
let modelDeadline: Int64 = 5_000_000_000

/// A pinned region: its CPU address, its device address and its size.
@safe struct Region {
  @unsafe let pointer: UnsafeMutableRawPointer
  let bus: UInt64
  let size: Int
}

/// What the driver says of its models: the lines of each load and run, the last of them, for `status`.
final class ModelLog: @unchecked Sendable {
  let lock = Lock()
  var lines: [String] = []
  static let most = 48

  func add(_ line: String) {
    lock.withLock {
      lines.append(line)
      if lines.count > Self.most { lines.removeFirst() }
    }
  }

  var text: String {
    lock.withLock {
      var s = ""
      for l in lines { s += l + "\n" }
      return s
    }
  }
}

/// The unit as the class's backend.
final class ZhouyiBackend: AccelBackend, @unchecked Sendable {
  let engine: Engine?
  let log = ModelLog()
  let name = "zhouyi"
  let target = "X2_1204"
  let cores: Int
  let kinds = ["vxm zhouyi X2_1204"]
  let budgetPrefix = "accel.zhouyi"

  init(engine: Engine?) {
    self.engine = engine
    cores = engine?.cores ?? 0
  }

  var ready: Bool { engine != nil }

  func load(_ image: ModelImage) throws(AccelError) -> AccelModel {
    guard let engine else { throw AccelError(AccelCode.unsupported, "the unit is not up") }
    return try engine.loadModel(image, log: log)
  }

  func pin(_ vmo: borrowing Handle, size: Int) -> PinnedBuffer? {
    guard let engine, size > 0, size % 4096 == 0, let pinned = try? engine.memory.pin(vmo, size: size),
      pinned.addresses.count == size / 4096
    else { return nil }
    // The unit reads a tensor as one range: its pages must follow each other, in the unit's reach.
    var contiguous = ZhouyiLoader.holds(pinned.addresses[0], UInt64(size))
    for i in 1..<max(1, pinned.addresses.count) where pinned.addresses[i] != pinned.addresses[i - 1] + 4096 { contiguous = false }
    guard contiguous else {
      try? DMA.unpin(pmt: pinned.pmt)
      log.add("pin: refused a buffer of \(size) bytes at \(zhouyiHex(pinned.addresses[0])): its pages are not one range in the unit's reach")
      return nil
    }
    return PinnedBuffer(token: pinned.pmt, base: pinned.addresses[0])
  }

  func unpin(_ token: UInt32) { try? DMA.unpin(pmt: token) }
}

/// A model loaded: its regions, its chain, and the words to patch for a job's tensors.
final class ZhouyiLoadedModel: AccelModel, @unchecked Sendable {
  let engine: Engine
  let log: ModelLog
  let graph: ZhouyiGraph
  let layout: ZhouyiLayout
  let placed: ZhouyiPlaced
  let work: Region
  let weights: Region
  let inputs: [TensorInfo]
  let outputs: [TensorInfo]
  let bytes: Int
  let loadMilliseconds: Int64
  var released = false

  init(
    engine: Engine, log: ModelLog, graph: ZhouyiGraph, layout: ZhouyiLayout, placed: ZhouyiPlaced, work: Region, weights: Region,
    loadMilliseconds: Int64
  ) {
    self.engine = engine
    self.log = log
    self.graph = graph
    self.layout = layout
    self.placed = placed
    self.work = work
    self.weights = weights
    inputs = graph.inputs.enumerated().map { ZhouyiLoadedModel.info($0.offset, $0.element) }
    outputs = graph.outputs.enumerated().map { ZhouyiLoadedModel.info($0.offset, $0.element) }
    bytes = work.size + weights.size
    self.loadMilliseconds = loadMilliseconds
  }

  static func info(_ index: Int, _ t: ZhouyiTensor) -> TensorInfo {
    TensorInfo(index: index, size: Int(t.size), dataType: t.dataTypeName, scaleBits: t.scaleBits, zeroPoint: t.zeroPoint)
  }

  func run(inputs addresses: [UInt64], outputs outputAddresses: [UInt64], stop: StopFlag) -> JobOutcome {
    engine.lock.withLock {
      var lines: [String] = []
      guard addresses.count == graph.inputs.count, outputAddresses.count == graph.outputs.count else {
        return JobOutcome(status: AccelCode.badSlot, microseconds: 0, text: "the job names the wrong number of tensors")
      }
      // The unit writes into the task TCBs it runs. On the board a job changed 104 words of them and nothing else: of
      // the chain's task TCBs, 32 had `sp` (word 52) and 32 `pp` (56) changed, 16 the core ID (76) and 24 the TEC ID
      // (82); the hold TCB, the rodata and the descriptor were byte for byte what they were before the job. A second
      // dispatch of the chain as the first left it never completed; with the TCBs written again from the placed copy
      // (what the vendor's runtime does before a rerun) the second and third jobs ended like the first. So only
      // the chain is written again; the tensors' words below are patched into the rodata and descriptor each time.
      func restore(_ bytes: [UInt8], at offset: Int) {
        bytes.withUnsafeBytes { source in
          if bytes.count > 0 { unsafe (work.pointer + offset).copyMemory(from: source.baseAddress!, byteCount: bytes.count) }
        }
      }
      restore(placed.tcbs, at: layout.tcbOffset)
      // The tensors go where the client's buffers are: the words that hold their addresses are written again.
      var patched = 0
      for (i, t) in graph.inputs.enumerated() {
        for p in ZhouyiLoader.patches(graph, layout: layout, placed: placed, tensor: t, address: addresses[i], asidBase: ZhouyiLoader.ramBase) {
          unsafe (work.pointer + p.workOffset).storeBytes(of: p.value, as: UInt32.self)
          patched += 1
        }
      }
      for (i, t) in graph.outputs.enumerated() {
        for p in ZhouyiLoader.patches(graph, layout: layout, placed: placed, tensor: t, address: outputAddresses[i], asidBase: ZhouyiLoader.ramBase) {
          unsafe (work.pointer + p.workOffset).storeBytes(of: p.value, as: UInt32.self)
          patched += 1
        }
      }
      var counts = JobCounts()
      guard JobRunner.createPool(npu: engine.npu, clock: engine.clock) else {
        return JobOutcome(status: AccelCode.failed, microseconds: 0, text: "the command pool could not be created")
      }
      let t0 = Clock.monotonic()
      let dispatched = ZhouyiPool.dispatch(engine.npu, pool: 0, head: placed.head, tag: 7)
      var ended = (ended: 0, failed: 0)
      if dispatched != .done {
        JobRunner.dump(npu: engine.npu, pool: 0, label: "after the refusal", lines: &lines)
      } else {
        ended = JobRunner.waitForJobs(
          npu: engine.npu, port: engine.port, pool: 0, lastTasks: [placed.lastTaskPointer], counts: &counts, lines: &lines,
          deadline: modelDeadline, shouldStop: { stop.isRaised })
      }
      let microseconds = (Clock.monotonic() - t0) / 1_000
      let good = dispatched == .done && ended.ended == 1 && ended.failed == 0
      if !good { _ = ZhouyiPool.abort(engine.npu, pool: 0, clock: engine.clock) }
      _ = ZhouyiPool.destroy(engine.npu, pool: 0)
      log.add(
        "job: \(patched) address words moved, interrupts \(counts.interrupts), found by polling \(counts.polled), \(microseconds) us"
          + (good ? "" : ", did not end"))
      if !good { for l in lines { log.add("job: " + l) } }
      if good { return JobOutcome(status: 0, microseconds: microseconds) }
      if stop.isRaised { return JobOutcome(status: AccelCode.aborted, microseconds: microseconds, text: "the job was aborted") }
      if dispatched != .done { return JobOutcome(status: AccelCode.failed, microseconds: microseconds, text: "the TSM refused the dispatch") }
      if ended.ended == 0 && ended.failed == 0 {
        return JobOutcome(status: AccelCode.timedOut, microseconds: microseconds, text: "no completion after \(microseconds) us")
      }
      return JobOutcome(status: AccelCode.failed, microseconds: microseconds, text: "the unit reported the job failed after \(microseconds) us")
    }
  }

  func release() {
    engine.lock.withLock {
      guard !released else { return }
      released = true
      engine.memory.release(bus: work.bus)
      engine.memory.release(bus: weights.bus)
    }
  }
}

extension Engine {
  /// Loads the model of a container: places it and builds its chain. `status` lines of what it did go to `log`.
  func loadModel(_ image: ModelImage, log: ModelLog) throws(AccelError) -> AccelModel {
    let started = Clock.monotonic()
    let file = unsafe ZhouyiBytes(base: image.base, count: image.count)
    let graph: ZhouyiGraph
    let layout: ZhouyiLayout
    do throws(VxmError) {
      graph = try ZhouyiVxm.decode(file)
    } catch {
      throw AccelError(AccelCode.unsupported, "\(error)")
    }
    do throws(ZhouyiGraphError) { layout = try ZhouyiLayout.make(graph, tecs: tecs, cores: cores) } catch {
      throw AccelError(AccelCode.unsupported, "\(error)")
    }
    guard graph.inputs.count <= AccelRing.maxTensors, graph.outputs.count <= AccelRing.maxTensors else {
      throw AccelError(AccelCode.unsupported, "the model has more than \(AccelRing.maxTensors) tensors on a side")
    }
    for (i, t) in graph.inputs.enumerated() {
      if let why = ZhouyiLoader.movable(graph, t) { throw AccelError(AccelCode.unsupported, "input \(i) can't be placed in a buffer: \(why)") }
    }
    for (i, t) in graph.outputs.enumerated() {
      if let why = ZhouyiLoader.movable(graph, t) { throw AccelError(AccelCode.unsupported, "output \(i) can't be placed in a buffer: \(why)") }
    }
    return try lock.withLock { () throws(AccelError) -> AccelModel in
      func region(_ bytes: Int, _ what: String) throws(AccelError) -> Region {
        guard let (p, bus) = try? unsafe memory.allocate(bytes: bytes) else {
          throw AccelError(AccelCode.budget, "no memory for the \(what) (\(bytes) bytes)")
        }
        if !ZhouyiLoader.holds(bus, UInt64(bytes)) {
          memory.release(bus: bus)
          throw AccelError(AccelCode.unsupported, "the \(what) is at \(zhouyiHex(bus)), outside the unit's reach or not on a page")
        }
        return unsafe Region(pointer: p, bus: bus, size: bytes)
      }
      let work = try region(layout.workSize, "work region")
      let weights: Region
      do throws(AccelError) { weights = try region(layout.weightSize, "weights") } catch {
        memory.release(bus: work.bus)
        throw error
      }
      func undo() {
        memory.release(bus: work.bus)
        memory.release(bus: weights.bus)
      }
      let placed: ZhouyiPlaced
      do throws(ZhouyiGraphError) {
        placed = try ZhouyiLoader.place(graph, file: file, layout: layout, work: work.bus, weights: weights.bus, asidBase: ZhouyiLoader.ramBase)
      } catch {
        undo()
        throw AccelError(AccelCode.unsupported, "placing: \(error)")
      }
      guard unsafe ZhouyiLoader.copyWeights(graph, file: file, weights: weights.pointer, zeroCopy: work.pointer + layout.zeroCopyOffset) else {
        undo()
        throw AccelError(AccelCode.unsupported, "a weight section lies outside the model")
      }
      func put(_ bytes: [UInt8], at offset: Int) {
        bytes.withUnsafeBytes { source in
          if bytes.count > 0 { unsafe (work.pointer + offset).copyMemory(from: source.baseAddress!, byteCount: bytes.count) }
        }
      }
      put(placed.text, at: layout.textOffset)
      put(placed.rodata, at: layout.rodataOffset)
      put(placed.descriptor, at: layout.descriptorOffset)
      put(placed.tcbs, at: layout.tcbOffset)
      put(placed.hold, at: layout.holdOffset)
      let loaded = (Clock.monotonic() - started) / 1_000_000
      log.add(
        "model: \(image.count) bytes, target \(graph.targetName), \(graph.subgraphs.count) groups of \(layout.tasksPerGroup) tasks on \(cores) cores, "
          + "\(graph.statics.count) weight sections (\(graph.weightBytes) bytes), \(graph.params.count) addresses patched, \(graph.remaps.count) remapped")
      log.add("model: work region \(zhouyiHex(work.bus)) (\(work.size) bytes), weights \(zhouyiHex(weights.bus)) (\(weights.size) bytes)")
      log.add(
        "model: placed and loaded in \(loaded) ms; chain at \(zhouyiHex(placed.head)), last task TCB \(zhouyiHex(UInt64(placed.lastTaskPointer))), hold TCB \(zhouyiHex(placed.holdAddress))"
      )
      return ZhouyiLoadedModel(
        engine: self, log: log, graph: graph, layout: layout, placed: placed, work: work, weights: weights, loadMilliseconds: loaded)
    }
  }
}
