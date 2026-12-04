// SPDX-License-Identifier: BSD-3-Clause

// vx npu summary [FILE]   what a compiled NPU graph holds (zhouyi(3), vx-npu(1))
//
// FILE is a graph of Arm China's Compass compiler as its runtime writes it (a .cix file); by default the sample
// the firmware package npu-samples caches. Also here: the input tensor `vx firmware fetch` derives from a picture of
// the sample set (the model hub's pre-processing, vx-npu(1)).

import FirmwarePackages
import HostSystem
import NPUSamples
import Zhouyi

private let sampleDirectory = ".cache/firmware/npu"

func npuCommand(_ args: [String]) -> Bool {
  let usage = "usage: vx npu summary [FILE] | vx npu convert [FILE [OUT]]"
  if args.first == "convert", args.count <= 3 { return convert(args) }
  guard args.first == "summary", args.count <= 2 else { fail(usage) }
  let path = args.count == 2 ? args[1] : "\(sampleDirectory)/resnet_v1_50.cix"
  guard let data = FileManager.default.contents(atPath: path) else { fail("npu: can't read \(path) (vx firmware fetch --download npu-samples)") }
  let bytes = [UInt8](data)
  do {
    let graph = try bytes.withUnsafeBytes { raw in try ZhouyiGraph.parse(unsafe ZhouyiBytes(base: raw.baseAddress, count: raw.count)) }
    for line in summary(graph, file: bytes.count) { say(line) }
    return true
  } catch {
    complain("npu: \(path): \(error)")
    return false
  }
}

// MARK: - The model container

/// The `.vxm` of the compiled graph in `bytes` (vxm(5)), or why it can't be made.
func modelContainer(_ bytes: [UInt8]) throws -> [UInt8] {
  try bytes.withUnsafeBytes { raw in
    let file = unsafe ZhouyiBytes(base: raw.baseAddress, count: raw.count)
    let graph = try ZhouyiGraph.parse(file)
    let out = try ZhouyiVxm.encode(graph, file: file)
    // What was written must read back as the same graph, and each tensor must be movable into a buffer of a client's.
    let back = try out.withUnsafeBytes { try ZhouyiVxm.decode(unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
    guard back.params == graph.params, back.remaps == graph.remaps, back.subgraphs == graph.subgraphs, back.inputs == graph.inputs,
      back.outputs == graph.outputs
    else { throw ZhouyiGraphError("the model doesn't read back as its graph") }
    for t in graph.inputs + graph.outputs {
      if let why = ZhouyiLoader.movable(back, t) { throw ZhouyiGraphError("tensor \(t.id) can't be placed in a client's buffer: \(why)") }
    }
    return out
  }
}

/// `vx npu convert [FILE [OUT]]`: a compiled graph written as a model container.
private func convert(_ args: [String]) -> Bool {
  let path = args.count >= 2 ? args[1] : "\(sampleDirectory)/resnet_v1_50.cix"
  var out = args.count == 3 ? args[2] : path
  if args.count < 3 {
    if out.hasSuffix(".cix") { out.removeLast(4) }
    out += ".vxm"
  }
  guard let data = FileManager.default.contents(atPath: path) else { fail("npu: can't read \(path) (vx firmware fetch --download npu-samples)") }
  do {
    let model = try modelContainer([UInt8](data))
    guard FileManager.default.createFile(atPath: out, contents: Data(model)) else { fail("npu: can't write \(out)") }
    say("npu: \(path) (\(data.count) bytes) -> \(out) (\(model.count) bytes)")
    return true
  } catch {
    complain("npu: \(path): \(error)")
    return false
  }
}

private func summary(_ g: ZhouyiGraph, file: Int) -> [String] {
  var out: [String] = []
  out.append("file \(file) bytes; target \(g.targetName) (device word \(zhouyiHex(UInt64(g.device)))), compiler build \(zhouyiHex(UInt64(g.buildVersion)))")
  out.append("text \(g.text.size) bytes, rodata \(g.rodata.size), descriptor \(g.descriptor.size), weights \(g.weight.size)")
  out.append("stack \(g.stackSize) bytes aligned to \(g.stackAlignBytes); \(g.statics.count) static sections (\(g.weightBytes) bytes of weights, \(g.zeroCopyBytes) zero-copy), \(g.reuses.count) reuse sections")
  var dependencies = ""
  for sg in g.subgraphs { dependencies += " \(sg.precursors)" }
  out.append("\(g.subgraphs.count) subgraphs (dependencies:\(dependencies)); \(g.params.count) addresses to patch, \(g.remaps.count) remap entries")
  for (i, r) in g.reuses.enumerated() {
    var what = ""
    for s in r.subSections where s.type != ZhouyiSubSectionType.constant {
      what += s.type == 0 ? " input" : s.type == 1 ? " output" : s.type == 12 ? " printf" : s.type == 13 ? " layer-counter" : ""
    }
    out.append("reuse \(i): \(r.size) bytes, align \(r.align), \(r.subSections.count) sub-sections\(what.isEmpty ? "" : " (" + String(what.dropFirst()) + ")")")
  }
  for (i, t) in g.inputs.enumerated() { out.append("input \(i): \(tensor(t))") }
  for (i, t) in g.outputs.enumerated() { out.append("output \(i): \(tensor(t))") }
  if let layout = try? ZhouyiLayout.make(g, tecs: 4, cores: 3) {
    out.append(
      "layout for 3 cores of 4 TECs: \(layout.groups) groups of \(layout.tasksPerGroup) tasks in \(layout.sets) stack sets, \(layout.tcbCount) TCBs and a hold; "
        + "work region \(layout.workSize) bytes, weight region \(layout.weightSize)")
  }
  return out
}

private func tensor(_ t: ZhouyiTensor) -> String {
  var q = "\(t.dataTypeName) \(t.size) bytes (no shape in the descriptor), in reuse section \(t.section) at \(t.offset), scale bits \(zhouyiHex(UInt64(t.scaleBits))), zero point \(t.zeroPoint)"
  q += ", scale \(t.scale)"
  return q
}

// MARK: - The input tensor of the sample

/// The file `kind` derives, for `vx firmware fetch`: "npu-input" is the first picture of the package, pre-processed for
/// the first graph's input. Nil, with a message, if it can't be made.
func deriveFirmwareFile(kind: String, package: FirmwarePackage) -> [UInt8]? {
  if kind == "npu-model" {
    guard let model = package.files.first(where: { $0.path.hasSuffix(".cix") }),
      let modelData = FileManager.default.contents(atPath: ".cache/firmware/\(model.path)")
    else {
      complain("firmware: the model container needs the package's graph cached first")
      return nil
    }
    do { return try modelContainer([UInt8](modelData)) } catch {
      complain("firmware: the container of \(model.path): \(error)")
      return nil
    }
  }
  guard kind == "npu-input" else {
    complain("firmware: no derivation '\(kind)'")
    return nil
  }
  guard let model = package.files.first(where: { $0.path.hasSuffix(".cix") }), let picture = package.files.first(where: { $0.path.hasSuffix(".JPEG") }),
    let modelData = FileManager.default.contents(atPath: ".cache/firmware/\(model.path)"),
    let pictureData = FileManager.default.contents(atPath: ".cache/firmware/\(picture.path)")
  else {
    complain("firmware: the input needs the package's graph and picture cached first")
    return nil
  }
  do {
    let bytes = [UInt8](modelData)
    let graph = try bytes.withUnsafeBytes { raw in try ZhouyiGraph.parse(unsafe ZhouyiBytes(base: raw.baseAddress, count: raw.count)) }
    let input = graph.inputs[0]
    return try Preprocess.imagenet([UInt8](pictureData), scale: input.scale, zeroPoint: input.zeroPoint, dataType: input.dataType)
  } catch {
    complain("firmware: the input of \(picture.path): \(error)")
    return nil
  }
}
