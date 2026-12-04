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
  let usage = "usage: vx npu summary [FILE]"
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
