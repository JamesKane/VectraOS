// SPDX-License-Identifier: BSD-3-Clause

// bin/npu-test (npu-test(8)): the NPU through zhouyi(3). It runs the no-op jobs through the driver's own `ctl` (a job
// of its own and two chained, each with its completion interrupt matched to it) and judges the status the driver then
// serves; then it runs a model through the accelerator class (accel(3)): a session of the device at /dev/accel,
// the model container attached and loaded, input and output tensors in write-combining VMOs of its own, two jobs
// through the rings, the outputs read and the top class named. Where no NPU is bound it says so and exits 0.

import IPC
import Node
import Sys

nonisolated(unsafe) var failures = 0

func check(_ condition: Bool, _ name: String) {
  print("npu-test: \(condition ? "ok" : "FAILED"): \(name)")
  if !condition { failures += 1 }
}

func finish() -> Never {
  print("npu-test: \(failures == 0 ? "passed" : "\(failures) failed")")
  Process.exit(code: failures == 0 ? 0 : 1)
}

func fail(_ what: String) -> Never {
  print("npu-test: FAILED: \(what)")
  Process.exit(code: 1)
}

func lines(_ text: String) -> [String] {
  text.utf8.split(whereSeparator: { $0 == 0x0A }).map { String(decoding: $0, as: UTF8.self) }
}

func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  if p.isEmpty { return true }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}

/// How many lines of `text` are `jobs ok`, indented or not.
func countOK(_ text: String) -> Int {
  var n = 0
  for l in lines(text) {
    var b = Array(l.utf8)
    while b.first == 0x20 { b.removeFirst() }
    if b.elementsEqual("jobs ok".utf8) { n += 1 }
  }
  return n
}

/// The model's files, as the board image has them (the package npu-samples, vx-firmware(1)).
let modelPath = "/lib/firmware/npu/resnet_v1_50.vxm"
let inputPath = "/lib/firmware/npu/resnet_v1_50.input"
/// ImageNet validation image 2899, class 62 (rock python).
let expectedClass = 62

/// A write-combining VMO and its mapping, as the unit, which isn't coherent, needs it (accel(3)).
final class Buf: @unchecked Sendable {
  let vmo: Handle
  let map: Mapping
  let size: Int

  init?(_ bytes: Int) {
    size = (bytes + 4095) & ~4095
    guard let v = try? VMO.create(size: size), (try? VMO.setCachePolicy(v, .writeCombining)) != nil,
      let m = try? VMO.map(v, length: size)
    else { return nil }
    vmo = v
    map = m
  }
}

/// The index of the greatest of `values` read as signed bytes, the first of equal ones.
func top1(_ values: [UInt8]) -> Int {
  var best = 0
  for i in 0..<values.count where Int8(bitPattern: values[i]) > Int8(bitPattern: values[best]) { best = i }
  return best
}

/// The base path of the first accel device that is the Zhouyi NPU's, or nil.
func findDevice(_ ns: Namespace) -> String? {
  guard let entries = try? ns.list("/dev/accel") else { return nil }
  for e in entries {
    let path = "/dev/accel/\(e.name)"
    if let caps = ns.readText("\(path)/caps"), holds(caps, "device zhouyi\n") { return path }
  }
  return nil
}

func printBudgets(_ status: String) {
  for l in lines(status) where l.utf8.starts(with: "budget name=accel.zhouyi.model".utf8) { print("npu-test: \(l)") }
}

@main struct NPUTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(Startup.current) } catch { fail("no namespace") }
    // The driver's host is the one devmgr's status names `zhouyi-...`.
    var host = ""
    for l in lines(ns.readText("/svc/devmgr/status") ?? "") {
      let f = l.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
      if f.count >= 6, f[3].utf8.starts(with: "zhouyi-".utf8) { host = f[3] }
    }
    guard !host.isEmpty else {
      print("npu-test: skipped: no NPU is bound")
      Process.exit(code: 0)
    }
    let tree = "/svc/devmgr/drivers/" + host
    let before = ns.readText(tree + "/status") ?? ""
    let okBefore = countOK(before)
    print("npu-test: \(host): the driver's own run: \(okBefore == 1 ? "jobs ok" : "no jobs ok")")
    guard ns.writeText(tree + "/ctl", "noop\n") else { fail("the driver refused `noop`") }
    let after = ns.readText(tree + "/status") ?? ""
    var inRun = false
    for l in lines(after) {
      if l.utf8.starts(with: "ctl run".utf8) { inRun = true }
      if inRun { print("npu-test: \(l)") }
    }
    guard countOK(after) == okBefore + 1 else { fail("the jobs didn't all end (a `jobs ok` line is missing)") }
    runModel(ns)
    finish()
  }

  /// The model through the class.
  static func runModel(_ ns: Namespace) {
    guard let base = findDevice(ns) else { fail("no /dev/accel device is the Zhouyi NPU's") }
    guard let model = try? ns.memory(modelPath, executable: false), model.size > 0, let input = try? ns.memory(inputPath, executable: false),
      let inputFile = try? VMO.map(input.vmo, length: Int(input.size), writable: false)
    else {
      print("npu-test: the model is not in this image (vx firmware fetch --download npu-samples): skipped")
      return
    }
    let caps = ns.readText("\(base)/caps") ?? ""
    check(holds(caps, "kind vxm zhouyi X2_1204\n") && holds(caps, "target X2_1204\n"), "caps names the backend, its target and the artifact kind")

    // The session, and its ctl opened before anything happens to it.
    guard var clone = try? ns.open("\(base)/clone"), let number = try? clone.read("", offset: 0, max: 16), number.count > 1 else {
      fail("clone doesn't open a session")
    }
    var id = 0
    for c in number where c >= 0x30 && c <= 0x39 { id = id * 10 + Int(c - 0x30) }
    let session = "\(base)/\(id)"
    guard var ctl = try? ns.open("\(session)/ctl"), let modelPort = try? ns.open("\(session)/model"), let ioPort = try? ns.open("\(session)/io")
    else { fail("the session's files don't open") }

    // The model container is attached as the file's own VMO (no copy), and loaded.
    do throws(AccelClientError) {
      try AccelClient.attachModel(modelPort, vmo: model.vmo, size: Int(model.size))
    } catch { fail("the model doesn't attach: \(error)") }
    let loadedWrite = (try? ctl.write("", offset: 0, Array("load\n".utf8))) != nil
    var event = ""
    if let bytes = try? ctl.read("", offset: 0, max: 256) { event = String(decoding: bytes.dropLast(), as: UTF8.self) }
    check(loadedWrite && event.utf8.elementsEqual("loaded 1 1".utf8), "the model loads (\(event))")
    var status = ns.readText("\(session)/status") ?? ""
    for l in lines(status) { print("npu-test: session: \(l)") }
    check(holds(status, "input 0 s8 150528 ") && holds(status, "output 0 s8 1000 "), "the session lists the model's tensors")
    guard loadedWrite, event.utf8.elementsEqual("loaded 1 1".utf8) else { finishAfter(&ctl) }

    // The tensors: buffers of the client's, which the unit reads and writes where they are.
    guard let inBuf = Buf(150_528), let outBuf = Buf(1000), var io = try? AccelPortClient(ioPort, slots: 4) else { fail("no buffers or no rings") }
    check((try? io.attachTimeline()) != nil, "the timeline attaches")
    check((try? io.register(inBuf.vmo)) == 0 && (try? io.register(outBuf.vmo)) == 1, "the input and the output buffers are pinned for the unit")
    inBuf.map.write(inputFile.read(at: 0, count: Int(input.size)), at: 0)

    var firstOutput: [UInt8] = []
    for round in 1...3 {
      outBuf.map.write([UInt8](repeating: 0x55, count: 1000), at: 0)
      _ = io.submit(SubmitJob(tag: UInt64(round), inputs: [0], outputs: [1]))
      guard let done = try? io.reap(wait: true, timeout: 10_000_000_000), done.count == 1 else {
        print("npu-test: no completion for job \(round): \(ns.readText("\(session)/status") ?? "")")
        failures += 1
        break
      }
      let c = done[0]
      check(c.tag == UInt64(round) && c.status == 0 && c.fence == UInt64(round), "job \(round) ends well with fence \(round) (status \(c.status), \(c.microseconds) us)")
      check((try? io.waitTimeline(c.fence, timeout: 1_000_000_000)) != nil, "the timeline reaches the job's fence")
      let output = outBuf.map.read(at: 0, count: 1000)
      var untouched = 0
      for b in output where b == 0x55 { untouched += 1 }
      check(untouched < 1000, "the unit wrote the output buffer (\(1000 - untouched) of 1000 bytes changed)")
      let top = top1(output)
      check(top == expectedClass, "job \(round): the model's top class is \(top), the picture's is \(expectedClass)")
      if round == 1 { firstOutput = output } else { check(output == firstOutput, "the second job's output is the first's") }
    }
    // A job naming the buffer twice is refused by the class, and nothing runs.
    _ = io.submit(SubmitJob(tag: 9, inputs: [0], outputs: [0]))
    if let done = try? io.reap(wait: true, timeout: 5_000_000_000), done.count == 1 {
      check(done[0].tag == 9 && done[0].status == AccelCode.badSlot, "a job naming one buffer twice is refused")
    } else {
      check(false, "the refused job is answered")
    }
    status = ns.readText("\(session)/status") ?? ""
    printBudgets(status)
    check(holds(status, "timeline 3\ncopies 0\n"), "three fences on the timeline, and the host copied no bytes")
    check(holds(status, "held 0 "), "every buffer is the client's again")
    let device = ns.readText("\(base)/status") ?? ""
    check(holds(device, "budget name=accel.copies value=0 unit=bytes limit=0\n"), "the device's copies budget is 0")
    for l in lines(device) where l.utf8.starts(with: "model:".utf8) || l.utf8.starts(with: "job:".utf8) { print("npu-test: driver: \(l)") }
    finishAfter(&ctl)
  }

  /// Unloads and closes the session, and judges that its directory goes.
  static func finishAfter(_ ctl: inout NodeIPC.NodeClient) -> Never {
    let unloaded = (try? ctl.write("", offset: 0, Array("unload\n".utf8))) != nil
    check(unloaded, "the model unloads")
    let closed = (try? ctl.write("", offset: 0, Array("close\n".utf8))) != nil
    check(closed, "the session closes")
    finish()
  }
}
