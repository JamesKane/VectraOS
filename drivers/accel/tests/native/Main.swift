// SPDX-License-Identifier: BSD-3-Clause

// bin/npu-test (npu-test(8)): runs the no-op jobs on the NPU through zhouyi(3)'s `ctl`: a job of its own and two
// chained, each with its completion interrupt matched to it. It writes `noop` to the driver's `ctl` and judges the
// status the driver then serves. Where no NPU is bound it says so and exits 0.

import Node
import Sys

@main struct NPUTest {
  static func fail(_ what: String) -> Never {
    print("npu-test: FAILED: \(what)")
    Process.exit(code: 1)
  }

  static func lines(_ text: String) -> [String] {
    text.utf8.split(whereSeparator: { $0 == 0x0A }).map { String(decoding: $0, as: UTF8.self) }
  }

  /// How many lines of `text` are `jobs ok`, indented or not.
  static func countOK(_ text: String) -> Int {
    var n = 0
    for l in lines(text) {
      var b = Array(l.utf8)
      while b.first == 0x20 { b.removeFirst() }
      if b.elementsEqual("jobs ok".utf8) { n += 1 }
    }
    return n
  }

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
    // The compiled model: ResNet-50 on the sample picture (ImageNet validation image 2899, class 62, rock python).
    let expected = 62
    guard ns.writeText(tree + "/ctl", "model\n") else { fail("the driver refused `model`") }
    var top1 = -1
    var ran = false
    var absent = false
    for l in lines(ns.readText(tree + "/status") ?? "") {
      var b = Array(l.utf8)
      while b.first == 0x20 { b.removeFirst() }
      let t = String(decoding: b, as: UTF8.self)
      if t.utf8.starts(with: "model".utf8) || t.utf8.starts(with: "budget name=accel.zhouyi.model".utf8) { print("npu-test: \(t)") }
      if t.utf8.starts(with: "model FAILED: no /lib/firmware/npu".utf8) { absent = true }
      if t.utf8.starts(with: "model ok: top1 ".utf8) {
        ran = true
        top1 = Int(String(decoding: Array(t.utf8.dropFirst(15)).prefix { $0 >= 0x30 && $0 <= 0x39 }, as: UTF8.self)) ?? -1
      }
    }
    if absent {
      print("npu-test: the model is not in this image (vx firmware fetch --download npu-samples): skipped")
      print("npu-test: passed")
      Process.exit(code: 0)
    }
    guard ran else { fail("the model did not run (no `model ok` line)") }
    guard top1 == expected else { fail("the model's top class is \(top1), the picture's is \(expected)") }
    print("npu-test: model top1 \(top1) as expected")
    print("npu-test: passed")
    Process.exit(code: 0)
  }
}
