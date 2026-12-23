// SPDX-License-Identifier: BSD-3-Clause

// bin/trace-test: a recording of two processes (V2, D50). The program makes
// a TraceSession, records into a region of its own (zones, a counter, marks
// and a flow's step), and starts itself again with another region in its startup
// block, which records the same flow's other step. It stops, checks both
// recordings, each region's records read back compacted, and then exports
// them over the console (td-trace lines), which `vx trace collect`
// reassembles (check-trace-collect.sh).

import Loader
import Ring
import Sys
import Trace
import TraceSession

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ condition: Bool, _ name: StaticString) {
  checks += 1
  if !condition {
    failures += 1
    print("trace-test: FAILED: \(name)")
  }
}

let work = TraceName("work")
let depth = TraceName("depth")
let step = TraceName("step")

/// A compacted trace file's records (the session's export): every ring's,
/// read through a one ring reader. Kinds and first arguments only.
func records(_ file: [UInt8]) -> [(kind: UInt16, a: UInt64)] {
  func u32(_ at: Int) -> UInt32 { file.withUnsafeBytes { unsafe $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) } }
  func u64(_ at: Int) -> UInt64 { file.withUnsafeBytes { unsafe $0.loadUnaligned(fromByteOffset: at, as: UInt64.self) } }
  guard file.count >= TraceFormat.headerSize, u32(0) == TraceFormat.regionMagic, u32(4) == TraceFormat.version
  else { return [] }
  let ringsAt = Int(u64(TraceFormat.ringsOffset)), ringSize = Int(u64(TraceFormat.ringSize))
  let bytes = ringSize - TraceFormat.ringHeaderSize
  var out: [(kind: UInt16, a: UInt64)] = []
  let memory = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 128)
  defer { unsafe memory.deallocate() }
  for i in 0..<Int(u32(TraceFormat.ringsClaimed)) {
    let at = ringsAt + i * ringSize + TraceFormat.ringHeaderSize
    unsafe file.withUnsafeBytes { unsafe memory.copyMemory(from: $0.baseAddress! + at, byteCount: bytes) }
    guard var reader = unsafe NativeRing(attaching: memory, size: bytes, producer: false,
                                         slotSize: TraceFormat.slotSize, format: TraceFormat.ringFormat,
                                         flags: RingLayout.overwrite) else { continue }
    var slot = InlineArray<5, UInt64>(repeating: 0)
    var dropped: UInt64 = 0
    while unsafe withUnsafeMutableBytes(of: &slot, { unsafe reader.read(to: $0.baseAddress!, dropped: &dropped) }) {
      out.append((UInt16(truncatingIfNeeded: slot[2]), slot[3]))
    }
  }
  return out
}

/// The flow whose two steps are in two processes.
let flow: UInt64 = 0x9d61_a03a_3cfc_0647

@main
struct TraceTest {
  static func main() {
    if Startup.current.args.count > 1 { child() }
    let session = TraceSession(categories: [.app, .mark, .ipc])
    guard let region = session.region(for: "trace-test"), let other = session.region(for: "child") else {
      print("trace-test: no region")
      Process.exit(code: 1)
    }
    check(Trace.start(region: region), "recording into the session's region")
    Trace.flow(flow, step, .ipc)
    Trace.mark("begin")
    for i in 0..<10 {
      Trace.zone(work) { _ = (0..<100).reduce(0, &+) }
      Trace.counter(depth, Int64(i))
    }
    Trace.mark("end")
    check(run(other) == 0, "a program started with a region records into it")
    session.stop()

    let mine = records(session.file(of: "trace-test") ?? [])
    func count(_ kind: TraceKind) -> Int { mine.filter { $0.kind == kind.rawValue }.count }
    check(count(.zone) == 10 && count(.counter) == 10 && count(.mark) == 2, "the region's zones, counters and marks")
    let its = records(session.file(of: "child") ?? [])
    check(its.filter { $0.kind == TraceKind.zone.rawValue }.count == 1, "the other's zone")
    func steps(_ all: [(kind: UInt16, a: UInt64)]) -> Int {
      all.filter { $0.kind == TraceKind.flow.rawValue && $0.a == flow }.count
    }
    check(steps(mine) == 1 && steps(its) == 1, "a step of the flow in each")

    session.export { print($0) }
    print("trace-test: \(checks - failures) of \(checks) checks passed")
    Process.exit(code: failures == 0 ? 0 : 1)
  }

  /// This program again, with `region` to record into: its exit code.
  static func run(_ region: borrowing Handle) -> UInt64 {
    guard let image = Startup.current.take(HandleType.bootfs), let bootfs = try? Bootfs.map(image.raw, me: Process.own),
      let code = try? SharedCode(image: image.raw),
      let made = try? Program.load(bootfs, "bin/trace-test", shared: code, me: Process.own, sched: Process.sched,
                                   authority: 1, stackPages: 4)
    else { return ~0 }
    defer { close(raw: made.domain) }
    var block = StartupBuilder()
    block.args = ["trace-test", "child"]
    do throws(Status) {
      block.add(HandleType.traceRegion, raw: try made.give(region.raw, rights: (Rights.mapRead | Rights.mapWrite).bits))
      try made.start(block)
    } catch { return ~0 }
    return made.exitCode()
  }

  static func child() -> Never {
    Trace.zone(work) { Trace.flow(flow, step, .ipc) }
    Process.exit(code: Trace.enabled(.app) ? 0 : 1)
  }
}
