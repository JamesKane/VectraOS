// SPDX-License-Identifier: BSD-3-Clause

// /proc (D79) over a fake kernel: a directory a process, current as it is
// walked and listed; Plan 9's status line; ctl's kill; notes posted to a
// process and to its note group (its job's tree).

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import IPC
import Node
import Proc
import Sys
import HostSystem
import Testing

/// Processes that come and go, and what was done to them.
final class FakeKernel: @unchecked Sendable {
  let lock = Lock()
  var entries: [ProcEntry] = []
  var killed: [UInt64] = []
  var posted: [(UInt64, String)] = []
  var kept: [UInt64] = []

  var host: ProcHost {
    ProcHost(
      processes: { self.lock.withLock { self.entries } },
      status: { koid in
        self.lock.withLock { self.entries.contains { $0.koid == koid } }
          ? ProcStatus(name: "p\(koid)", state: "Running", userMilliseconds: 12, realMilliseconds: 3400, memoryKiB: 96)
          : nil
      },
      kill: { koid in
        self.lock.withLock {
          guard self.entries.contains(where: { $0.koid == koid }) else { return false }
          self.killed.append(koid)
          return true
        }
      },
      isKept: { koid in self.lock.withLock { self.kept.contains(koid) } },
      post: { (koid: UInt64, text: String) throws(NodeError) in
        try self.lock.withLock { () throws(NodeError) in
          guard self.entries.contains(where: { $0.koid == koid }) else { throw .notFound }
          self.posted.append((koid, text))
        }
      })
  }
}

/// /proc served on a thread of its own.
final class ProcService: @unchecked Sendable {
  let dispatcher: IPCDispatcher
  let tree: NodeTree
  let files: ProcFiles
  var thread: pthread_t?

  init(_ kernel: FakeKernel) throws {
    dispatcher = try IPCDispatcher()
    tree = NodeTree(dispatcher: dispatcher)
    files = ProcFiles(tree: tree, host: kernel.host)
    thread = startThread {
      let s = self
      try? s.dispatcher.run()
    }
  }

  func connect() throws -> NodeIPC.NodeClient {
    let ends = try Channel.create()
    try tree.serve(ends.b)
    return NodeIPC.NodeClient(channel: ends.a)
  }

  func stop() {
    dispatcher.stop()
    if let thread { pthread_join(thread, nil) }
  }
}

@Test func statusIsPlan9sLine() {
  let line = Proc.statusLine(ProcStatus(name: "rc", state: "Running", userMilliseconds: 12, realMilliseconds: 3400,
                                        memoryKiB: 96))
  let expected = "rc" + String(repeating: " ", count: 25) + " none" + String(repeating: " ", count: 23) + " Running    "
    + "          12           0        3400           0           0           0          96           0           0\n"
  #expect(line == expected)
  // Plan 9's ps reads it by fields: name, user, state, then nine numbers.
  #expect(line.split(separator: " ").count == 12)
}

@Test func aNoteGroupIsAJobAndTheJobsUnderIt() {
  let all = [ProcEntry(koid: 1, jobs: [10]), ProcEntry(koid: 2, jobs: [10, 20]), ProcEntry(koid: 3, jobs: [10, 20, 30]),
             ProcEntry(koid: 4, jobs: [10, 21])]
  #expect(Proc.noteGroup(of: 2, in: all) == [2, 3])
  #expect(Proc.noteGroup(of: 1, in: all) == [1, 2, 3, 4])
  #expect(Proc.noteGroup(of: 9, in: all) == [])
}

@Test func procFollowsProcessesAndPostsTheirNotes() throws {
  let kernel = FakeKernel()
  kernel.entries = [ProcEntry(koid: 5, jobs: [1]), ProcEntry(koid: 6, jobs: [1, 2]), ProcEntry(koid: 7, jobs: [1, 3])]
  let service = try ProcService(kernel)
  defer { service.stop() }
  var root = try service.connect()
  #expect(try root.readdir(cursor: 0, max: 64).entries.map { $0.name } == ["5", "6", "7"])
  #expect(try root.readText("6/args") == "p6")
  #expect(try root.readText("6/status").hasPrefix("p6 "))

  // A note, its newline dropped; then the note group of 5: all three.
  try root.writeText("interrupt\n", "6/note")
  #expect(kernel.lock.withLock { kernel.posted.map { "\($0.0) \($0.1)" } } == ["6 interrupt"])
  try root.writeText("hangup", "5/notepg")
  #expect(kernel.lock.withLock { kernel.posted.count } == 4)
  try root.writeText("kill\n", "7/ctl")
  #expect(kernel.lock.withLock { kernel.killed } == [7])
  #expect(throws: (any Error).self) { try root.writeText("stop", "7/ctl") }

  // One goes, one comes: the walk and the listing both see it.
  kernel.lock.withLock { kernel.entries = [ProcEntry(koid: 5, jobs: [1]), ProcEntry(koid: 8, jobs: [1])] }
  #expect(try root.readText("8/args") == "p8")
  #expect(throws: (any Error).self) { _ = try root.readText("6/status") }
  #expect(try root.readdir(cursor: 0, max: 64).entries.map { $0.name } == ["5", "8"])
}

/// The one that holds the hardware (5, under 4) can't be ended, nor can a group
/// it is in, in part: nobody in it is. Those under it can, each group whole.
@Test func aGroupWithAKeptProcessIsRefusedWhole() throws {
  let kernel = FakeKernel()
  kernel.entries = [ProcEntry(koid: 4, jobs: [4]), ProcEntry(koid: 5, jobs: [4, 5]), ProcEntry(koid: 6, jobs: [4, 5, 6]),
                    ProcEntry(koid: 7, jobs: [4, 5, 6, 7]), ProcEntry(koid: 8, jobs: [4, 8])]
  kernel.kept = [5]
  let service = try ProcService(kernel)
  defer { service.stop() }
  var root = try service.connect()
  for file in ["5/ctl", "5/note", "5/notepg", "4/notepg"] {
    var denied = false
    do { try root.writeText("kill", file) } catch IPCError<NodeError>.remote(.denied) { denied = true }
    #expect(denied, "\(file)")
  }
  #expect(kernel.lock.withLock { kernel.killed.isEmpty && kernel.posted.isEmpty })
  try root.writeText("kill", "6/notepg")
  #expect(kernel.lock.withLock { kernel.posted.map { $0.0 } } == [6, 7])
  try root.writeText("kill", "6/ctl")
  try root.writeText("kill", "8/notepg")
  #expect(kernel.lock.withLock { kernel.killed == [6] && kernel.posted.map { $0.0 } == [6, 7, 8] })
}

/// /proc/cpu's gauge (D114): busy between two samples of the CPUs' idle
/// times, shown whenever it moves a point; a new count of CPUs, or a reset,
/// starts afresh.
@Test func theCPUGaugeShowsEachPointItMoves() {
  var g = CPUGauge()
  var changed = g.sample(now: 0, idle: [0, 0])
  #expect(!changed && g.text == "busy 0\n")  // the baseline
  // Two CPUs, a second: 1.5 s of 2 idle is 25% busy.
  changed = g.sample(now: 1_000_000_000, idle: [750_000_000, 750_000_000])
  #expect(changed && g.busy == 25)
  // 22%: shown, a few points as it is.
  changed = g.sample(now: 2_000_000_000, idle: [1_530_000_000, 1_530_000_000])
  #expect(changed && g.busy == 22)
  // The same again: nothing to say.
  changed = g.sample(now: 3_000_000_000, idle: [2_310_000_000, 2_310_000_000])
  #expect(!changed && g.busy == 22)
  // 1%: a low load is shown, not held at 0.
  changed = g.sample(now: 4_000_000_000, idle: [3_300_000_000, 3_300_000_000])
  #expect(changed && g.busy == 1)
  // Idle: 0.
  changed = g.sample(now: 5_000_000_000, idle: [4_300_000_000, 4_300_000_000])
  #expect(changed && g.text == "busy 0\n")
  // A CPU more: only a baseline; so is the first after a reset.
  changed = g.sample(now: 6_000_000_000, idle: [0, 0, 0])
  #expect(!changed)
  g.reset()
  changed = g.sample(now: 7_000_000_000, idle: [0, 0, 0])
  #expect(!changed)
  changed = g.sample(now: 8_000_000_000, idle: [0, 0, 0])
  #expect(changed && g.busy == 100)
}

@Test func memoryIsInBytes() {
  #expect(MemoryStat.text(total: 16 << 30, free: 12 << 30) == "total 17179869184\nfree 12884901888\n")
}

@Test func aProcessSaysTheJobsAboveItOutermostFirst() {
  let all = [ProcEntry(koid: 5, jobs: [1, 2, 3]), ProcEntry(koid: 6, jobs: [])]
  #expect(Proc.jobsLine(of: 5, in: all) == "1 2 3\n")
  #expect(Proc.jobsLine(of: 6, in: all) == "\n" && Proc.jobsLine(of: 9, in: all) == "")
}
