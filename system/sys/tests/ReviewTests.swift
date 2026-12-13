// SPDX-License-Identifier: BSD-3-Clause

// Checks from the component review of Sys and SysHost (wave 5 of
// docs/review.md): where the hosted kernel departs from the kernel's own
// semantics, and where it leaves state behind. Each check names the
// kernel's behaviour it compares with. Checks that look inside the hosted
// kernel make one of their own (`HostKernel()`), so tests running beside
// them don't see its tables.

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Sys
@testable import SysHost
import Testing

/// Runs `condition` under `k`'s lock until it holds: for a thread that
/// registers itself in a kernel table (no event says it has).
func settle(_ k: HostKernel, _ what: String, _ condition: () -> Bool) {
  let deadline = HostKernel.now() + 10 * second
  while HostKernel.now() < deadline {
    pthread_mutex_lock(k.lock)
    let done = condition()
    pthread_mutex_unlock(k.lock)
    if done { return }
    sched_yield()
  }
  Issue.record("never reached: \(what)")
}

// MARK: Channels

/// kernel/Kernel/Object/Channel.swift: closing an end clears the peer's
/// WRITABLE as it sets PEER_CLOSED (a write to it can only fail).
@Test func peerCloseClearsWritable() throws {
  let ends = try Channel.create()
  let a = ends.a
  let b = ends.b
  #expect(try b.wait(for: Signals.writable, deadline: 0) & Signals.writable != 0)
  _ = consume a
  #expect(try b.wait(for: Signals.peerClosed, deadline: 0) & Signals.peerClosed != 0)
  #expect(statusOf { () throws(Status) in try b.wait(for: Signals.writable, deadline: 0) } == .timedOut)
}

/// IpcSyscalls.build: a message past CROI_CHANNEL_MAX_BYTES is outOfRange,
/// for channel_call as for channel_write (invalidArgs is a call's under 4
/// bytes).
@Test func anOversizeCallIsOutOfRangeAsAnOversizeWriteIs() throws {
  let ends = try Channel.create()
  let a = ends.a
  let b = ends.b
  let big = [UInt8](repeating: 0, count: Channel.maxBytes + 1)
  #expect(statusOf { () throws(Status) in try Channel.write(a, bytes: big) } == .outOfRange)
  #expect(statusOf { () throws(Status) in _ = try Channel.call(a, bytes: big, deadline: 0) } == .outOfRange)
  #expect(statusOf { () throws(Status) in _ = try Channel.call(a, bytes: [1, 2, 3], deadline: 0) } == .invalidArgs)
  _ = b.release()
}

/// A table with one slot free: channel_create makes both ends or neither
/// (kernel/Kernel/User/IpcSyscalls.swift closes the first when the second
/// can't be added).
@Test func channelCreateLeavesNoHandleWhenTheTableFillsBetweenTheEnds() throws {
  let k = HostKernel()
  let filler = CounterObject(k, type: ObjectType.counter)
  filler.refs = 1
  let full = Int(HandleTable.indexMask)
  k.hostProcess.table.slots = [HandleTable.Slot](
    repeating: HandleTable.Slot(object: filler, rights: [], generation: 0), count: full - 1)
  #expect(statusOf { () throws(Status) in _ = try k.channelCreate() } == .noResources)
  let held = k.hostProcess.table.slots.reduce(0) { $0 + ($1.object == nil ? 0 : 1) }
  #expect(held == full - 1)
}

// MARK: Jobs, processes, threads

/// Processes.rootHeight: Zircon's 32 levels of jobs below the root; the
/// kernel refuses a deeper one (outOfRange), which also bounds the
/// recursion of a kill. Hosted, kill recurses once a level, unbounded.
@Test func jobsNestToTheKernelsDepthAndNoFurther() throws {
  let root = try Job.root()
  var chain: [UInt32] = [try Job.create(parent: root).release()]  // one level below the root
  var refused: Status = .ok
  while chain.count < 64 {
    do throws(Status) {
      let child = try lending(chain[chain.count - 1]) { (parent: borrowing Handle) throws(Status) -> UInt32 in
        try Job.create(parent: parent).release()
      }
      chain.append(child)
    } catch {
      refused = error
      break
    }
  }
  try lending(chain[0]) { (top: borrowing Handle) throws(Status) in try kill(top) }
  Sys.close(raw: chain)
  #expect(refused == .outOfRange)
  #expect(chain.count == 32)
}

/// A process's handles closing at its end cancel the bindings made
/// through them, as any close does (Bind.swift): a binding of a counter
/// that outlives the process, to a port that does, queues nothing after it.
@Test func aProcessEndingCancelsTheBindingsItMade() throws {
  let k = HostKernel()
  let job = try k.rootJobHandle()
  let port = try k.portCreate(options: 0)
  let counter = try k.counterCreate()
  let process = try k.processCreate(job: job, name: "binder")
  let thread = try k.threadCreate(process: process)
  let bound = Locked(0)
  let sharedPort = try k.duplicate(port, rights: .sameRights)
  let sharedCounter = try k.duplicate(counter, rights: .sameRights)
  try k.threadStart(thread, args: [sharedPort, sharedCounter], first: true) { raws in
    var items = [Binding.signals(raws[1], Signals.positive, key: 9, persistent: true)]
    do {
      let n = try items.withUnsafeMutableBufferPointer { try k.bind(raws[0], $0) }
      bound.withLock { $0 = n }
    } catch {
      bound.withLock { $0 = -1 }
    }
  }  // the process ends here, with both handles open
  _ = try k.wait(Binding.signals(process, Signals.terminated, key: 0), deadline: soon())
  #expect(bound.withLock { $0 } == 1)  // the child did bind
  var add = [CounterAdd(counter: counter, status: 0, amount: 1)]
  _ = try add.withUnsafeMutableBufferPointer { try k.counterAdd($0) }
  var packets = [Packet](repeating: Packet(), count: 1)
  var status: Status = .ok
  do {
    // An untyped closure (CLAUDE.md, "Toolchain pitfalls").
    _ = try packets.withUnsafeMutableBufferPointer { try k.portWait(port, deadline: 0, $0) }
  } catch {
    status = (error as? Status) ?? .internal
  }
  #expect(status == .timedOut)
}

/// A thread killed in a futex wait leaves no waiter behind: its wait ends
/// by pthread_exit, which runs no Swift cleanup.
@Test func aKilledThreadLeavesNoFutexWaiter() throws {
  let k = HostKernel()
  let job = try k.rootJobHandle()
  let process = try k.processCreate(job: job, name: "futex")
  let thread = try k.threadCreate(process: process)
  let word = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
  word.initialize(to: 0)
  let address = UInt(bitPattern: word)
  try k.threadStart(thread, first: true) { _ in
    try? k.futexWait(UnsafeMutablePointer<UInt32>(bitPattern: address)!, current: 0, deadline: HostKernel.infinite)
  }
  settle(k, "the thread waits") { k.futexWaiters.count == 1 }
  try k.kill(process)
  _ = try k.wait(Binding.signals(thread, Signals.terminated, key: 0), deadline: soon())
  #expect(k.futexWaiters.isEmpty)
  word.deallocate()
}

/// kernel Process.start: a process's first thread starts once (badState
/// after), and what the call was given is consumed whatever happens
/// (system/sys/backend/native/Loader.swift: "consumed whatever happens").
@Test func aProcessStartsOnce() throws {
  let root = try Job.root()
  let job = try Job.create(parent: root)
  defer { try? kill(job) }
  let process = try Process.create(job: job, name: "once")
  let first = try Channel.create()
  let startup = Startup()
  startup.add(first.b, info: HandleType.info(HandleType.user0))
  _ = try Process.start(process, entry: entry { gate in _ = try? gate.wait(for: Signals.readable) }, startup)

  let second = try Channel.create()
  let again = Startup()
  again.add(second.b, info: HandleType.info(HandleType.user0))
  let status = statusOf { () throws(Status) in
    _ = try Process.start(process, entry: ProgramEntry { s in _ = s.take(HandleType.info(HandleType.user0)) }, again)
  }
  #expect(status == .badState)
  #expect(try second.a.wait(for: Signals.peerClosed, deadline: soon()) & Signals.peerClosed != 0)
}

/// Process's and Job's default rights: the kernel's include NOTE (D87).
@Test func processAndJobDefaultRightsAreTheKernels() throws {
  let note = Rights(rawValue: CROI_RIGHT_NOTE)
  let root = try Job.root()
  let job = try Job.create(parent: root)
  let process = try Process.create(job: job, name: "rights")
  #expect(try job.info().rights.contains(note))
  #expect(try process.info().rights.contains(note))
  try kill(job)
}

// MARK: Boot data

/// A VMO holding a ZBI container whose `length` covers `items` bytes, with
/// `payloads` written after the header (zbi.h).
func bootData(containerLength: UInt32, items: [(type: UInt32, payload: [UInt8])]) throws -> Handle {
  let vmo = try VMO.create(size: 4096)
  let m = try VMO.map(vmo, length: 4096)
  m.store(UInt32(0x544f_4f42), at: 0)
  m.store(containerLength, at: 4)
  m.store(UInt32(0x868c_f7e6), at: 8)
  var at = 32
  for item in items {
    m.store(item.type, at: at)
    m.store(UInt32(item.payload.count), at: at + 4)
    m.write(item.payload, at: at + 32)
    at += 32 + ((item.payload.count + 7) & ~7)
  }
  return vmo
}

func framebufferPayload() -> [UInt8] {
  var p = [UInt8](repeating: 0, count: 24)
  p[0] = 0x00
  p[1] = 0x10  // base 0x1000
  p[8] = 64  // width
  p[12] = 32  // height
  p[16] = 64  // stride
  p[20] = 5  // format
  return p
}

/// zbi.h: "the VMO's size is rounded up to a page: read the container's
/// length, not the size." An item past the container's length isn't in it.
@Test func bootDataReadsTheContainersLengthNotTheVMOs() throws {
  let swfb: UInt32 = 0x4246_5753, crsh: UInt32 = 0x4853_5243
  let inside = try bootData(containerLength: 32 + 24, items: [(swfb, framebufferPayload())])
  #expect(BootFramebuffer(bootData: inside)?.width == 64)
  let outside = try bootData(containerLength: 0, items: [(swfb, framebufferPayload())])
  #expect(BootFramebuffer(bootData: outside) == nil)

  let record = [UInt8](repeating: 7, count: 16)
  let kept = try bootData(containerLength: 32 + 16, items: [(crsh, record)])
  #expect(BootCrashLog.read(bootData: kept) == record)
  let stale = try bootData(containerLength: 0, items: [(crsh, record)])
  #expect(BootCrashLog.read(bootData: stale) == nil)
}

// MARK: What a killed thread and an ended process leave

/// The slots of a handle table in use.
func held(_ table: HandleTable) -> Int { table.slots.reduce(0) { $0 + ($1.object == nil ? 0 : 1) } }

/// A thread killed alone, in a wait on a counter, takes its temporary
/// binding with it (its process lives on).
@Test func aKilledThreadLeavesNoWaitBinding() throws {
  let k = HostKernel()
  let job = try k.rootJobHandle()
  let counter = try k.counterCreate()
  let process = try k.processCreate(job: job, name: "waits")
  let first = try k.threadCreate(process: process)
  let word = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
  word.initialize(to: 0)
  let address = UInt(bitPattern: word)
  let given = Locked<UInt32>(0)
  try k.threadStart(first, args: [try k.duplicate(counter, rights: .sameRights)], first: true) { raws in
    given.withLock { $0 = raws[0] }
    try? k.futexWait(UnsafeMutablePointer<UInt32>(bitPattern: address)!, current: 0, deadline: HostKernel.infinite)
  }
  settle(k, "the first thread waits") { k.futexWaiters.count == 1 }
  let second = try k.threadCreate(process: process)
  try k.threadStart(second) { _ in
    let raw = given.withLock { $0 }
    _ = try? k.wait(Binding.signals(raw, Signals.positive, key: 0), deadline: HostKernel.infinite)
  }
  settle(k, "the second thread waits") { k.bindings.count == 1 }
  try k.kill(second)
  _ = try k.wait(Binding.signals(second, Signals.terminated, key: 0), deadline: soon())
  #expect(k.bindings.isEmpty)
  try k.kill(process)
  _ = try k.wait(Binding.signals(first, Signals.terminated, key: 0), deadline: soon())
  word.deallocate()
}

/// A thread killed in a channel call leaves no pending call on the channel.
@Test func aKilledThreadLeavesNoPendingCall() throws {
  let k = HostKernel()
  let job = try k.rootJobHandle()
  let ends = try k.channelCreate()
  let process = try k.processCreate(job: job, name: "calls")
  let thread = try k.threadCreate(process: process)
  // The end moves to the process, which ends with the thread and would clear
  // the end's calls itself: one more reference keeps it as it was left.
  let end = try k.lookup(ends.0, [], as: ChannelEnd.self)
  end.refs += 1
  try k.threadStart(thread, args: [ends.0], first: true) { raws in
    _ = try? k.channelCall(raws[0], bytes: [0, 0, 0, 0], handles: [], deadline: HostKernel.infinite)
  }
  settle(k, "the call is pending") { end.calls.count == 1 }
  try k.kill(thread)
  _ = try k.wait(Binding.signals(thread, Signals.terminated, key: 0), deadline: soon())
  #expect(end.calls.isEmpty)
  try k.close(ends.1)
}

/// Processes and jobs nothing refers to leave their parent's lists.
@Test func unreferencedProcessesAndJobsLeaveTheirParents() throws {
  let k = HostKernel()
  let job = try k.rootJobHandle()
  let processes = k.rootJob.processes.count, children = k.rootJob.children.count
  let process = try k.processCreate(job: job, name: "never started")
  let child = try k.jobCreate(parent: job)
  #expect(k.rootJob.processes.count == processes + 1 && k.rootJob.children.count == children + 1)
  try k.close(process)
  try k.close(child)
  #expect(k.rootJob.processes.count == processes && k.rootJob.children.count == children)
}

/// Note.notify that the kernel refuses (hosted: always) closes the handle
/// it made.
@Test func aRefusedNotifyLeavesNoHandle() throws {
  let root = try Job.root()
  let job = try Job.create(parent: root)
  defer { try? kill(job) }
  let process = try Process.create(job: job, name: "notifies")
  let counts = Locked<[Int]>([])
  _ = try Process.start(process, entry: ProgramEntry { _ in
    let before = held(HostKernel.shared.current.table)
    _ = statusOf { () throws(Status) in try Note.notify { _ in true } }
    counts.withLock { $0 = [before, held(HostKernel.shared.current.table)] }
  }, Startup())
  _ = try process.wait(for: Signals.terminated, deadline: soon())
  let got = counts.withLock { $0 }
  #expect(got.count == 2 && got[0] == got[1])
}
