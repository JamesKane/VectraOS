// SPDX-License-Identifier: BSD-3-Clause

// bin/zhouyi's no-op jobs (zhouyi-npu 02 sections 2.5 to 2.7): a job's TCBs in
// pinned memory, a command pool created and dispatched, the completion
// interrupt taken and matched to the job (waits bounded), the pool destroyed;
// then two jobs chained through the first one's hold TCB.

import CroiMMIO
import DriverHost
import Sys

/// What the jobs did, for the status.
struct JobCounts {
  var jobsRun = 0
  var interrupts = 0
  var polled = 0
  var errors = 0
  var firstJobMicroseconds: Int64 = 0
}

/// A page of memory the NPU reads: its CPU address and the address the NPU uses.
struct Page {
  let address: UInt
  let bus: UInt64
  let memory: PinnedMemory

  init(_ memory: PinnedMemory) throws(Status) {
    let (pointer, bus) = try unsafe memory.allocate(bytes: 4096)
    address = unsafe UInt(bitPattern: pointer)
    self.bus = bus
    self.memory = memory
  }

  func write(_ bytes: [UInt8], at offset: Int) {
    precondition(offset >= 0 && offset + bytes.count <= 4096)
    bytes.withUnsafeBytes { source in
      unsafe UnsafeMutableRawPointer(bitPattern: address + UInt(offset))!.copyMemory(from: source.baseAddress!, byteCount: bytes.count)
    }
  }

  func write32(_ value: UInt32, at offset: Int) { croi_mmio_write32(UInt64(address) + UInt64(offset), value) }

  func free() { memory.release(bus: bus) }
}

/// How long a job has to complete.
let jobDeadline: Int64 = 200_000_000

enum JobRunner {
  /// The pool's registers as they stand (reads only).
  static func dump(npu: Window, pool: Int, label: String, lines: inout [String]) {
    let base = ZhouyiPoolRegister.base(pool)
    var text = "\(label): TSM_STATUS \(zhouyiHex(UInt64(npu.load32(ZhouyiRegister.status))))"
    let names = ["CONFIG", "STATUS", "INTR_CTRL", "INTR_STATUS", "IRQ_SIGNAL", "FIRST_BAD_CMD", "LAST_EXEC_CMD", "SECURE", "SIGNAL_FLAG", "INTR_TCB_PTR"]
    for i in 0..<names.count { text += ", \(names[i]) \(zhouyiHex(UInt64(npu.load32(base + 4 * i))))" }
    text += ", tick \(zhouyiHex(UInt64(npu.load32(ZhouyiRegister.tickLow))))"
    lines.append(text)
  }

  /// Waits for the interrupts of `lastTasks` (each a job's last task TCB), up to `jobDeadline`; the ones that ended
  /// are counted in `ended` and `failed`. In slices of 2 ms: the interrupt, or else a look at the pool, which counts
  /// an event no interrupt announced apart. A change of the pool's STATUS word is a line (the first eight).
  static func waitForJobs(
    npu: Window, port: borrowing InterruptPort, pool: Int, lastTasks: [UInt32], counts: inout JobCounts, lines: inout [String],
    deadline limit: Int64 = jobDeadline, shouldStop: (() -> Bool)? = nil
  ) -> (ended: Int, failed: Int) {
    var pending = lastTasks
    var ended = 0
    var failed = 0
    var seen = npu.load32(ZhouyiPoolRegister.base(pool) + ZhouyiPoolRegister.status)
    var traced = 0
    var errorSlices = 0
    let deadline = Clock.monotonic() + limit
    while !pending.isEmpty && Clock.monotonic() < deadline {
      if let shouldStop, shouldStop() { break }
      let fired = (try? port.wait(deadline: min(deadline, Clock.monotonic() + 2_000_000))) != nil
      if fired { counts.interrupts += 1 }
      let status = npu.load32(ZhouyiPoolRegister.base(pool) + ZhouyiPoolRegister.status)
      if status != seen && traced < 8 {
        traced += 1
        dump(npu: npu, pool: pool, label: "pool status changed from \(zhouyiHex(UInt64(seen))) to \(zhouyiHex(UInt64(status)))", lines: &lines)
      }
      seen = status
      // A pool that reports an error with no interrupt for 6 ms isn't going to complete: no need to wait it out.
      if status & ZhouyiEvent.abnormal != 0 { errorSlices += 1 }
      if errorSlices >= 3 { break }
      if let record = ZhouyiInterrupt.read(npu, pool: pool) {
        if !fired { counts.polled += 1 }
        if counts.interrupts + counts.polled <= 12 {
          lines.append(
            "\(fired ? "interrupt" : "poll") \(counts.interrupts + counts.polled): INTR_STATUS \(zhouyiHex(UInt64(record.status))), TCB \(zhouyiHex(UInt64(record.tcb))), signal flag "
              + "\(zhouyiHex(UInt64(record.signalFlag))), tick \(zhouyiHex(record.tick))")
        }
        var matched = false
        for i in 0..<pending.count {
          let m = ZhouyiInterrupt.match(record, lastTCB: pending[i])
          if m.ended {
            pending.remove(at: i)
            ended += 1
            if m.failed { failed += 1 }
            matched = true
            break
          }
        }
        ZhouyiInterrupt.acknowledge(npu, record)
        if record.serious && !matched { failed += 1 }
      }
      if fired { try? port.ack() }
    }
    if !pending.isEmpty { dump(npu: npu, pool: pool, label: "no completion", lines: &lines) }
    return (ended, failed)
  }

  /// Looks for further interrupts for up to 20 ms, in slices of 2 ms, acknowledging and logging each (reads and the
  /// acknowledgement only).
  static func observe(npu: Window, port: borrowing InterruptPort, pool: Int, label: String, lines: inout [String]) {
    var seen = 0
    let deadline = Clock.monotonic() + 20_000_000
    while Clock.monotonic() < deadline {
      let fired = (try? port.wait(deadline: min(deadline, Clock.monotonic() + 2_000_000))) != nil
      if let record = ZhouyiInterrupt.read(npu, pool: pool) {
        seen += 1
        lines.append(
          "\(label): INTR_STATUS \(zhouyiHex(UInt64(record.status))), TCB \(zhouyiHex(UInt64(record.tcb))), tick \(zhouyiHex(record.tick))")
        ZhouyiInterrupt.acknowledge(npu, record)
      }
      if fired { try? port.ack() }
    }
    if seen == 0 { lines.append("\(label): no further interrupt in 20 ms") }
  }

  /// Creates pool 0 (once more after a destroy, if the first create fails).
  static func createPool(npu: Window, clock: DeviceClock) -> Bool {
    var r = ZhouyiPool.create(npu, pool: 0)
    if r == .alreadyExists { return true }
    if r != .done {
      _ = ZhouyiPool.destroy(npu, pool: 0)
      r = ZhouyiPool.create(npu, pool: 0)
    }
    return r == .done
  }

  /// The steps: one no-op job (as Arm China's user-mode driver lays a group out, a task for each TEC, and if that
  /// doesn't complete, a group of one task), then two chained. `lines` gets what each did.
  static func run(npu: Window, clock: DeviceClock, memory: PinnedMemory, port: borrowing InterruptPort, tecs: Int, cores: Int, counts: inout JobCounts, lines: inout [String]) {
    let pages: [Page]
    do throws(Status) { pages = [try Page(memory), try Page(memory), try Page(memory)] } catch {
      lines.append("jobs: no memory for the TCBs (status \(error.rawValue))")
      counts.errors += 1
      return
    }
    defer { for p in pages { p.free() } }
    for p in pages where !ZhouyiLoader.holds(p.bus, 4096) {
      lines.append("jobs: a TCB page at \(zhouyiHex(p.bus)) is outside the unit's reach")
      counts.errors += 1
      return
    }
    lines.append("jobs: TCB pages at " + zhouyiHex(pages[0].bus) + ", " + zhouyiHex(pages[1].bus) + ", " + zhouyiHex(pages[2].bus) + " (ASID 0 base " + zhouyiHex(ZhouyiLoader.ramBase) + ")")

    // 1. One job, in the layouts to try: Arm China's user-mode driver's first, then each way the hardware might differ
    // from it, one change at a time, until one completes.
    struct Attempt {
      var name: String
      var tasks: Int
      var variant = ZhouyiJobVariant()
      var qos = ZhouyiCommand.qosSlow
      var tick = false
    }
    let group = max(1, min(tecs, 8))
    var attempts = [Attempt(name: "a group of \(group), no segment MMU TCB", tasks: group)]
    var a = Attempt(name: "a group of one task, no segment MMU TCB", tasks: 1)
    attempts.append(a)
    a = Attempt(name: "a group of \(group) with the segment MMU TCBs the user-mode driver writes for \(cores) cores", tasks: group)
    a.variant.segmentMMUCores = cores
    attempts.append(a)

    var chosen: Attempt?
    var jobs: [ZhouyiNoopJob] = []
    for attempt in attempts where chosen == nil {
      jobs = pages.enumerated().map {
        ZhouyiNoopJob(address: $0.element.bus, asid0Base: ZhouyiLoader.ramBase, gridID: UInt16($0.offset + 1), tasks: attempt.tasks, variant: attempt.variant)
      }
      pages[0].write(jobs[0].image(), at: 0)
      if attempt.tick { npu.store32(ZhouyiRegister.tickControl, 0) }
      guard createPool(npu: npu, clock: clock) else {
        lines.append("job 1 (\(attempt.name)): the pool could not be created")
        counts.errors += 1
        return
      }
      let t0 = Clock.monotonic()
      let dispatched = ZhouyiPool.dispatch(npu, pool: 0, head: jobs[0].head, tag: 1, qos: attempt.qos)
      var ok = false
      if dispatched != .done {
        lines.append("job 1 (\(attempt.name)): the TSM refused the dispatch")
      } else {
        let r = waitForJobs(npu: npu, port: port, pool: 0, lastTasks: [jobs[0].lastTaskPointer], counts: &counts, lines: &lines)
        counts.firstJobMicroseconds = (Clock.monotonic() - t0) / 1_000
        if r.ended == 1 && r.failed == 0 {
          ok = true
          counts.jobsRun += 1
          lines.append("job 1 (\(attempt.name)): ended, matched to its last task TCB \(zhouyiHex(UInt64(jobs[0].lastTaskPointer))), \(counts.firstJobMicroseconds) us")
        } else {
          lines.append("job 1 (\(attempt.name)): " + (r.ended == 0 ? "no completion" : "failed"))
          let aborted = ZhouyiPool.abort(npu, pool: 0, clock: clock)
          lines.append("abort: \(aborted == .done ? "accepted" : "refused")")
        }
      }
      let destroyed = ZhouyiPool.destroy(npu, pool: 0)
      lines.append("pool 0 destroyed: \(destroyed == .done ? "yes" : "refused")")
      if attempt.tick { npu.store32(ZhouyiRegister.tickControl, 0x3) }
      if ok { chosen = attempt }
    }
    guard let chosen else {
      counts.errors += 1
      return
    }
    lines.append("job layout that runs: \(chosen.name)")

    // 2. Two jobs chained through the first one's hold TCB.
    guard createPool(npu: npu, clock: clock) else {
      lines.append("chain: the pool could not be created")
      counts.errors += 1
      return
    }
    pages[0].write(jobs[0].image(), at: 0)
    pages[1].write(jobs[1].image(), at: 0)
    let first = ZhouyiPool.dispatch(npu, pool: 0, head: jobs[0].head, tag: 2, qos: chosen.qos)
    // Job B goes behind A's hold TCB: its `next` is B's head, then a continuing dispatch.
    dump(npu: npu, pool: 0, label: "job A dispatched, before B is linked", lines: &lines)
    pages[0].write32(UInt32(truncatingIfNeeded: jobs[1].head), at: jobs[0].holdNextOffset)
    let second = ZhouyiPool.dispatchContinue(npu, pool: 0, tag: 3, qos: chosen.qos)
    if first != .done || second != .done {
      lines.append("chain: the TSM refused a dispatch (first \(first == .done), continue \(second == .done))")
      counts.errors += 1
    } else {
      let r = waitForJobs(
        npu: npu, port: port, pool: 0, lastTasks: [jobs[0].lastTaskPointer, jobs[1].lastTaskPointer], counts: &counts, lines: &lines)
      if r.ended == 2 && r.failed == 0 {
        counts.jobsRun += 2
        lines.append("chain: both jobs ended, each matched to its last task TCB")
        // Whether job B's hold TCB raises a done of its own: look for up to 20 ms before the pool is destroyed.
        observe(npu: npu, port: port, pool: 0, label: "after B's last task (its hold TCB is \(zhouyiHex(UInt64(jobs[1].holdPointer))))", lines: &lines)
      } else {
        counts.errors += 1
        lines.append("chain: \(r.ended) of 2 ended, \(r.failed) failed")
        _ = ZhouyiPool.abort(npu, pool: 0, clock: clock)
      }
    }

    // 3. The error path's safe half: an abort with nothing running, and the destroy.
    let aborted = ZhouyiPool.abort(npu, pool: 0, clock: clock)
    let after = ZhouyiPool.destroy(npu, pool: 0)
    lines.append("abort of an idle pool: \(aborted == .done ? "accepted" : "refused"); destroy: \(after == .done ? "accepted" : "refused")")
    if aborted != .done || after != .done { counts.errors += 1 }
  }
}
