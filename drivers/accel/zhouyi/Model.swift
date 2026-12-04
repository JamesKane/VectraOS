// SPDX-License-Identifier: BSD-3-Clause

// bin/zhouyi's `model` (zhouyi(3)): a compiled graph from /lib/firmware/npu/ read, placed in pinned memory, chained
// and run on command pool 0 with an input of the same directory, its output read back and its top class named.
// Everything the NPU reads is below 2 GiB with ASID 0 and ASID 1 at base 0.

import CroiMMIO
import DriverHost
import Node
import Sys

let modelPath = "/lib/firmware/npu/resnet_v1_50.cix"
let inputPath = "/lib/firmware/npu/resnet_v1_50.input"
/// How long the model has to run (the vendor's own figure for this one is 3 ms).
let modelDeadline: Int64 = 5_000_000_000

/// A file of bootfs mapped, or nil: what the driver was given under /lib/firmware.
func mapFirmware(_ ns: Namespace?, _ path: String) -> Mapping? {
  guard let ns, let m = try? ns.memory(path, executable: false), m.size > 0 else { return nil }
  return try? VMO.map(m.vmo, length: Int(m.size), writable: false)
}

/// A pinned region: its CPU address, its device address and its size.
@safe struct Region {
  @unsafe let pointer: UnsafeMutableRawPointer
  let bus: UInt64
  let size: Int
}

extension Engine {
  /// Runs the model once. `lines` gets what each step did, `model ok: ...` last if it ran and its output was read.
  func runModel(files: Namespace?) -> [String] {
    var lines: [String] = []
    func fail(_ text: String) -> [String] {
      lines.append("model FAILED: " + text)
      return lines
    }
    let started = Clock.monotonic()
    guard let file = mapFirmware(files, modelPath) else { return fail("no \(modelPath) (vx firmware fetch --download npu-samples)") }
    guard let inputFile = mapFirmware(files, inputPath) else { return fail("no \(inputPath)") }
    let graph: ZhouyiGraph
    let layout: ZhouyiLayout
    let image = unsafe ZhouyiBytes(base: UnsafeRawPointer(file.address), count: file.length)
    do throws(ZhouyiGraphError) {
      graph = try ZhouyiGraph.parse(image)
      layout = try ZhouyiLayout.make(graph, tecs: tecs, cores: cores)
    } catch { return fail("graph refused: \(error)") }
    lines.append(
      "model: \(file.length) bytes, target \(graph.targetName), \(graph.subgraphs.count) groups of \(layout.tasksPerGroup) tasks on \(cores) cores, "
        + "\(graph.statics.count) weight sections (\(graph.weightBytes) bytes), \(graph.params.count) addresses patched, \(graph.remaps.count) remapped")
    let input = graph.inputs[0]
    let output = graph.outputs[0]
    guard Int(input.size) == inputFile.length else { return fail("the input is \(inputFile.length) bytes, the graph's is \(input.size)") }

    func region(_ bytes: Int, _ what: String) -> Region? {
      guard let (p, bus) = try? unsafe memory.allocate(bytes: bytes) else {
        lines.append("model: no memory for the \(what) (\(bytes) bytes)")
        return nil
      }
      if bus == 0 || bus & 0xFFF != 0 || bus + UInt64(bytes) > 1 << 31 {
        lines.append("model: the \(what) is at \(zhouyiHex(bus)), outside 0 to 2 GiB or not on a page")
        memory.release(bus: bus)
        return nil
      }
      return unsafe Region(pointer: p, bus: bus, size: bytes)
    }
    guard let work = region(layout.workSize, "work region") else { return lines }
    defer { memory.release(bus: work.bus) }
    guard let weights = region(layout.weightSize, "weights") else { return lines }
    defer { memory.release(bus: weights.bus) }
    lines.append("model: work region \(zhouyiHex(work.bus)) (\(work.size) bytes), weights \(zhouyiHex(weights.bus)) (\(weights.size) bytes)")

    let placed: ZhouyiPlaced
    do throws(ZhouyiGraphError) {
      placed = try ZhouyiLoader.place(graph, file: image, layout: layout, work: work.bus, weights: weights.bus)
    } catch { return fail("placing: \(error)") }
    let copied = unsafe ZhouyiLoader.copyWeights(graph, file: image, weights: weights.pointer, zeroCopy: work.pointer + layout.zeroCopyOffset)
    guard copied else { return fail("a weight section lies outside the file") }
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
    let inputAt = layout.reuseOffsets[input.section] + Int(input.offset)
    unsafe (work.pointer + inputAt).copyMemory(from: inputFile.address, byteCount: inputFile.length)
    let loaded = (Clock.monotonic() - started) / 1_000_000
    lines.append("model: placed and loaded in \(loaded) ms; chain at \(zhouyiHex(placed.head)), last task TCB \(zhouyiHex(UInt64(placed.lastTaskPointer))), hold TCB \(zhouyiHex(placed.holdAddress))")

    var counts = JobCounts()
    guard JobRunner.createPool(npu: npu, clock: clock) else { return fail("the pool could not be created") }
    let t0 = Clock.monotonic()
    let dispatched = ZhouyiPool.dispatch(npu, pool: 0, head: placed.head, tag: 7)
    var ended = (ended: 0, failed: 0)
    if dispatched != .done {
      lines.append("model: the TSM refused the dispatch")
      JobRunner.dump(npu: npu, pool: 0, label: "after the refusal", lines: &lines)
    } else {
      ended = JobRunner.waitForJobs(
        npu: npu, port: port, pool: 0, lastTasks: [placed.lastTaskPointer], counts: &counts, lines: &lines, deadline: modelDeadline)
    }
    let microseconds = (Clock.monotonic() - t0) / 1_000
    if ended.ended != 1 || ended.failed != 0 {
      lines.append("model: \(ended.ended == 0 ? "no completion" : "failed") after \(microseconds) us")
      _ = ZhouyiPool.abort(npu, pool: 0, clock: clock)
    }
    _ = ZhouyiPool.destroy(npu, pool: 0)
    lines.append("model: interrupts \(counts.interrupts), found by polling \(counts.polled), run \(microseconds) us")
    lines.append("budget name=accel.zhouyi.model_run_us value=\(microseconds) unit=us limit=5000000")
    lines.append("budget name=accel.zhouyi.model_load_ms value=\(loaded) unit=ms limit=5000")
    guard ended.ended == 1, ended.failed == 0 else { return fail("the job did not end") }

    // The output, read back through the same mapping.
    let outputAt = layout.reuseOffsets[output.section] + Int(output.offset)
    var result = [UInt8](repeating: 0, count: Int(output.size))
    result.withUnsafeMutableBytes { destination in
      unsafe destination.baseAddress!.copyMemory(from: UnsafeRawPointer(work.pointer + outputAt), byteCount: Int(output.size))
    }
    guard let top = ZhouyiLoader.top1(result, dataType: output.dataType) else { return fail("the output's type \(output.dataTypeName) is not read") }
    var nonzero = 0
    for b in result where b != 0 { nonzero += 1 }
    // The five greatest, for the log.
    var best: [(Int, Int)] = []
    var used = [Bool](repeating: false, count: result.count)
    for _ in 0..<5 {
      var at = -1
      for i in 0..<result.count where !used[i] {
        if at < 0 || Int(Int8(bitPattern: result[i])) > Int(Int8(bitPattern: result[at])) { at = i }
      }
      if at >= 0 {
        used[at] = true
        best.append((at, Int(Int8(bitPattern: result[at]))))
      }
    }
    var five = ""
    for (i, v) in best { five += " \(i):\(v)" }
    lines.append("model output: \(result.count) \(output.dataTypeName) values, \(nonzero) not zero; greatest (class:value)\(five)")
    lines.append("model ok: top1 \(top.index) value \(top.value)")
    return lines
  }
}
