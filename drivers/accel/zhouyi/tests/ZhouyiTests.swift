// SPDX-License-Identifier: BSD-3-Clause

// The NPU's host-side logic (zhouyi-npu 01 and 02): the identification words,
// the soft reset and the partition's initialisation, a command pool's
// commands, the interrupt and its match to a job, and the hold TCB, each
// against a model of the registers. Nothing here touches a device.

import Testing

@testable import Zhouyi

// MARK: - Models

/// A register file that records stores and answers loads from a table, with hooks for words that react.
final class RegisterModel: ZhouyiRegisterFile {
  var values: [Int: UInt32] = [:]
  var stores: [(offset: Int, value: UInt32)] = []
  var barriers = 0
  var reads: [Int: (Int) -> UInt32] = [:]
  var loads: [Int: Int] = [:]
  /// What a write to an offset does besides storing it.
  var onStore: [Int: (UInt32) -> Void] = [:]

  func load32(_ offset: Int) -> UInt32 {
    loads[offset, default: 0] += 1
    if let f = reads[offset] { return f(loads[offset]!) }
    return values[offset] ?? 0
  }
  func store32(_ offset: Int, _ value: UInt32) {
    stores.append((offset, value))
    values[offset] = value
    onStore[offset]?(value)
  }
  func barrier() { barriers += 1 }
  func stored(at offset: Int) -> [UInt32] { stores.filter { $0.offset == offset }.map { $0.value } }
}

struct StepClock: ZhouyiClock {
  final class Box { var t: Int64 = 0 }
  let box = Box()
  func now() -> Int64 {
    box.t += 1_000
    return box.t
  }
  func pause(nanoseconds: Int64) { box.t += nanoseconds }
}

/// A part as the spec describes the Sky1's: v3, one partition and 8 pools, cluster 0 present with 3 cores, 2 AIFFs
/// and 4 TECs a core (invented values; the board's are read by the driver).
func sampleModel() -> RegisterModel {
  let m = RegisterModel()
  m.values[ZhouyiRegister.revision] = 0x0001_0000
  m.values[ZhouyiRegister.buildInfo] = 0x0108_0000
  m.values[ZhouyiClusterRegister.base(0) + ZhouyiClusterRegister.config] = 0x1000 | 3 << 8 | 2 << 4 | 4
  return m
}

// MARK: - Identification

@Test func revisionNamesTheV3PartsAndNoOther() {
  #expect(ZhouyiRevision(0x0001_0000).isV3 && ZhouyiRevision(0x0001_0000).isaVersion == 5)
  #expect(ZhouyiRevision(0x0001_0003).isV3)
  #expect(!ZhouyiRevision(0x0001_0100).isV3 && ZhouyiRevision(0x0001_0100).isaVersion == 6)
  #expect(!ZhouyiRevision(0).isV3 && ZhouyiRevision(0).isaVersion == 1)
  #expect(ZhouyiRevision(0x1234_5678).isaVersion == 0 && !ZhouyiRevision(0x1234_5678).isV3)
  #expect(ZhouyiRevision(0x0001_0003).minor == 3 && ZhouyiRevision(0x0001_0003).primaryPart == 1)
}

@Test func buildInfoGivesPartitionsAndPools() {
  let b = ZhouyiBuildInfo(0x0108_0000)
  #expect(b.maxPartitions == 2 && b.commandPools == 8)
  #expect(ZhouyiBuildInfo(0).maxPartitions == 1 && ZhouyiBuildInfo(0).commandPools == 0)
}

@Test func clusterConfigGivesTheCountsAndTheEnableField() {
  let c = ZhouyiClusterConfig(0x1000 | 3 << 8 | 2 << 4 | 4)
  #expect(c.present && c.cores == 3 && c.aiffsPerCore == 2 && c.tecsPerCore == 4)
  #expect(c.enableField == 0x324)
  #expect(!ZhouyiClusterConfig(0x324).present)
}

@Test func globalMemorySizeCodes() {
  #expect(zhouyiGlobalMemoryBytes(code: 0) == 512 << 10)
  #expect(zhouyiGlobalMemoryBytes(code: 1) == 1 << 20)
  #expect(zhouyiGlobalMemoryBytes(code: 3) == 4 << 20)
  #expect(zhouyiGlobalMemoryBytes(code: 7) == 64 << 20)
}

@Test func identifyReadsOnlyAndReportsTheClusters() throws {
  let m = sampleModel()
  let p = try ZhouyiBringUp.identify(m)
  #expect(m.stores.isEmpty, "the identification writes nothing")
  #expect(p.revision.isV3 && p.buildInfo.commandPools == 8)
  #expect(p.presentClusters == [0] && p.totalCores == 3)
  #expect(p.clusters.count == 8)
}

@Test func identifyRefusesAPartThatIsNotV3AndAWindowWithNoCluster() {
  let old = sampleModel()
  old.values[ZhouyiRegister.revision] = 0x0000_0100
  #expect(throws: ZhouyiError.unsupportedRevision(0x100)) { try ZhouyiBringUp.identify(old) }
  #expect(old.stores.isEmpty)
  let none = sampleModel()
  none.values[ZhouyiClusterRegister.base(0)] = 0
  #expect(throws: ZhouyiError.noCluster) { try ZhouyiBringUp.identify(none) }
}

@Test func globalMemoryIsReadThroughTheDebugWindowAndClosedAgain() {
  let m = sampleModel()
  m.values[ZhouyiRegister.gmControl] = 3 << 16
  #expect(ZhouyiBringUp.globalMemoryBytes(m) == 4 << 20)
  #expect(m.stored(at: ZhouyiRegister.debugPage) == [0x1000, 0])
}

// MARK: - Reset and partition

@Test func softResetWritesOneWaitsAndNeedsExactlyTwo() throws {
  let m = sampleModel()
  m.reads[ZhouyiRegister.softReset] = { _ in 2 }
  try ZhouyiBringUp.softReset(m, clock: StepClock())
  #expect(m.stored(at: ZhouyiRegister.softReset) == [1])
}

@Test func softResetReadsAgainWhileTheWordIsNotYetTwoThenGivesUp() throws {
  let slow = sampleModel()
  slow.reads[ZhouyiRegister.softReset] = { n in n < 4 ? 1 : 2 }
  try ZhouyiBringUp.softReset(slow, clock: StepClock())
  #expect(slow.loads[ZhouyiRegister.softReset] == 4)
  let stuck = sampleModel()
  stuck.reads[ZhouyiRegister.softReset] = { _ in 3 }
  #expect(throws: ZhouyiError.resetFailed(3)) { try ZhouyiBringUp.softReset(stuck, clock: StepClock()) }
}

@Test func partitionInitialisationFollowsTheSpecsFiveSteps() throws {
  let m = sampleModel()
  try ZhouyiBringUp.initializePartition(m, partition: 0, clusters: [0])
  #expect(m.stored(at: ZhouyiClusterRegister.base(0) + ZhouyiClusterRegister.control) == [0x1000 | 0x324])
  let pool = ZhouyiPoolRegister.base(0)
  #expect(m.stored(at: pool + ZhouyiPoolRegister.config) == [0])
  #expect(m.stored(at: pool + ZhouyiPoolRegister.secure) == [1])
  #expect(m.stored(at: pool + ZhouyiPoolRegister.interruptControl) == [0x63D])
  #expect(m.stored(at: ZhouyiRegister.tickControl) == [3])
  #expect(m.stores.count == 5)
}

@Test func partitionOneGetsItsNumberInTheClusterAndPoolWords() throws {
  let m = sampleModel()
  m.values[ZhouyiClusterRegister.base(1) + ZhouyiClusterRegister.config] = 0x1000 | 1 << 8 | 1 << 4 | 1
  try ZhouyiBringUp.initializePartition(m, partition: 1, clusters: [1])
  #expect(m.stored(at: ZhouyiClusterRegister.base(1) + ZhouyiClusterRegister.control) == [1 << 16 | 0x1000 | 0x111])
  #expect(m.stored(at: ZhouyiPoolRegister.base(1) + ZhouyiPoolRegister.config) == [1])
}

@Test func anAbsentClusterInThePartitionsTableStopsInitialisation() {
  let m = sampleModel()
  #expect(throws: ZhouyiError.clusterAbsent(2)) { try ZhouyiBringUp.initializePartition(m, partition: 0, clusters: [2]) }
  #expect(m.stores.isEmpty)
}

// MARK: - Commands

@Test func commandHandlesCarryThePoolNumber() {
  #expect(ZhouyiCommand.handle(ZhouyiCommand.create, pool: 0) == 1)
  #expect(ZhouyiCommand.handle(ZhouyiCommand.dispatch, pool: 3) == 0x0003_0004)
  #expect(ZhouyiCommand.handle(ZhouyiCommand.abort, pool: 7) == 0x0007_0003)
}

@Test func createMapsAllClustersOnlyAnIdlePoolAndNeedsItToStopBeingIdle() {
  let m = sampleModel()
  let status = ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.status
  m.values[status] = ZhouyiEvent.idle
  m.onStore[ZhouyiRegister.commandHandle] = { _ in m.values[status] = 0 }
  #expect(ZhouyiPool.create(m, pool: 0) == .done)
  #expect(m.stored(at: ZhouyiRegister.commandHandle) == [0x1001])
  #expect(ZhouyiPool.create(m, pool: 0) == .alreadyExists)
  #expect(m.stored(at: ZhouyiRegister.commandHandle).count == 1)

  let dead = sampleModel()
  dead.values[status] = ZhouyiEvent.idle
  #expect(ZhouyiPool.create(dead, pool: 0) == .notCreated)
}

@Test func aCommandTheTSMRejectsClearsItsFailureFlag() {
  let m = sampleModel()
  let status = ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.status
  m.values[status] = ZhouyiEvent.idle
  m.onStore[ZhouyiRegister.commandHandle] = { _ in m.values[ZhouyiRegister.status] = 0x8000_0003 }
  #expect(ZhouyiPool.create(m, pool: 0) == .failed)
  #expect(m.stored(at: ZhouyiRegister.status) == [0x0000_0003], "bit 31 is cleared and the others are written back")
}

@Test func destroyZeroesTheAddressAndWritesTheInterruptEnablesAgain() {
  let m = sampleModel()
  #expect(ZhouyiPool.destroy(m, pool: 0) == .done)
  #expect(m.stored(at: ZhouyiRegister.commandHandle) == [2])
  #expect(m.stored(at: ZhouyiRegister.commandAddressHigh) == [0] && m.stored(at: ZhouyiRegister.commandAddressLow) == [0])
  #expect(m.stored(at: ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.interruptControl) == [0x63D])
}

@Test func dispatchWritesTheHeadsHalvesAndTheTagBeforeTheHandle() {
  let m = sampleModel()
  let result = ZhouyiPool.dispatch(m, pool: 0, head: 0x1_2345_6000, tag: 0xBEEF)
  #expect(result == .done && m.barriers == 1)
  #expect(m.stores.map { $0.offset } == [
    ZhouyiRegister.commandAddressHigh, ZhouyiRegister.commandAddressLow, ZhouyiRegister.commandInfo, ZhouyiRegister.commandHandle,
  ])
  #expect(m.stores.map { $0.value } == [1, 0x2345_6000, 0xBEEF, 4])
  _ = ZhouyiPool.dispatch(m, pool: 0, head: 0x1000, tag: 1, qos: ZhouyiCommand.qosFast)
  #expect(m.stored(at: ZhouyiRegister.commandHandle).last == 0x204)
}

@Test func aContinuingDispatchLeavesTheAddressRegistersAlone() {
  let m = sampleModel()
  #expect(ZhouyiPool.dispatchContinue(m, pool: 0, tag: 7) == .done)
  #expect(m.stores.map { $0.offset } == [ZhouyiRegister.commandInfo, ZhouyiRegister.commandHandle])
}

@Test func anAbortWaitsFiftyMicroseconds() {
  let m = sampleModel()
  let clock = StepClock()
  #expect(ZhouyiPool.abort(m, pool: 0, clock: clock) == .done)
  #expect(m.stored(at: ZhouyiRegister.commandHandle) == [3])
  #expect(clock.box.t >= 50_000)
}

// MARK: - Interrupts

func interruptModel(status: UInt32, tcb: UInt32 = 0, flag: UInt32 = 0) -> RegisterModel {
  let m = sampleModel()
  let pool = ZhouyiPoolRegister.base(0)
  m.values[pool + ZhouyiPoolRegister.interruptStatus] = status
  m.values[pool + ZhouyiPoolRegister.interruptTCB] = tcb
  m.values[pool + ZhouyiPoolRegister.signalFlag] = flag
  m.values[pool + ZhouyiPoolRegister.signal] = 1 << 16 | 0x12
  m.values[ZhouyiRegister.tickLow] = 0x44
  m.values[ZhouyiRegister.tickHigh] = 0x2
  return m
}

@Test func anInterruptThatSetsNoBitOfTheWorthHandlingGroupIsNotThePools() {
  #expect(ZhouyiInterrupt.read(interruptModel(status: 0x20 << 1 | 0x40), pool: 0) == nil)
  #expect(ZhouyiInterrupt.read(interruptModel(status: 0), pool: 0) == nil)
}

@Test func theInterruptRecordReadsTheSignalTCBAndTick() {
  let r = ZhouyiInterrupt.read(interruptModel(status: ZhouyiEvent.poolLevel | ZhouyiEvent.done, tcb: 0x4000), pool: 0)!
  #expect(r.event == 1 && !r.abnormal && r.tcb == 0x4000)
  #expect(r.signalCount == 1 && r.signalID == 0x12 && r.tick == 0x2_0000_0044 && r.badTag == nil)
}

@Test func anAbnormalInterruptReadsTheBadTagAndWritesZeroToIt() {
  let m = interruptModel(status: ZhouyiEvent.poolLevel | ZhouyiEvent.error)
  m.values[ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.firstBadCommand] = 1 << 31 | 0x77
  let r = ZhouyiInterrupt.read(m, pool: 0)!
  #expect(r.abnormal && r.serious && r.badTag == 0x77)
  #expect(m.stored(at: ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.firstBadCommand) == [0])
}

@Test func acknowledgementsFollowTheSpecsPriorityAndPairAFaultWithItsDone() {
  #expect(ZhouyiInterrupt.acknowledgements(event: 0x01) == [0x01])
  #expect(ZhouyiInterrupt.acknowledgements(event: 0x09) == [0x08, 0x01])
  #expect(ZhouyiInterrupt.acknowledgements(event: 0x10) == [0x10])
  #expect(ZhouyiInterrupt.acknowledgements(event: 0x04) == [0x04])
  #expect(ZhouyiInterrupt.acknowledgements(event: 0x05) == [0x01])
  #expect(ZhouyiInterrupt.acknowledgements(event: 0x21) == [0x01, 0x20])
  #expect(ZhouyiInterrupt.acknowledgements(event: 0x20) == [0x20])
  #expect(ZhouyiInterrupt.acknowledgements(event: 0).isEmpty)
}

@Test func acknowledgingWritesEachWordToThePoolsStatus() {
  let m = interruptModel(status: 0x09, tcb: 4)
  let r = ZhouyiInterrupt.read(m, pool: 0)!
  ZhouyiInterrupt.acknowledge(m, r)
  #expect(m.stored(at: ZhouyiPoolRegister.base(0) + ZhouyiPoolRegister.status) == [0x08, 0x01])
}

@Test func anInterruptEndsTheJobWhoseLastTCBItNamesWithDoneOrException() {
  func record(_ status: UInt32, _ tcb: UInt32, _ flag: UInt32 = 0) -> ZhouyiInterruptRecord {
    ZhouyiInterrupt.read(interruptModel(status: status, tcb: tcb, flag: flag), pool: 0)!
  }
  let done = ZhouyiInterrupt.match(record(0x801, 0x4000), lastTCB: 0x4000)
  #expect(done.ended && !done.failed)
  let other = ZhouyiInterrupt.match(record(0x801, 0x4080), lastTCB: 0x4000)
  #expect(!other.ended)
  let exception = ZhouyiInterrupt.match(record(0x804, 0x4000), lastTCB: 0x4000)
  #expect(exception.ended && exception.failed)
  let fault = ZhouyiInterrupt.match(record(0x809, 0x9999), lastTCB: 0x4000)
  #expect(fault.ended && fault.failed, "an error or fault ends the first running job whatever TCB it names")
  let signalException = ZhouyiInterrupt.match(record(0x820, 0x1, 1 << 31 | 5), lastTCB: 0x4000)
  #expect(signalException.ended && signalException.failed)
  let printf = ZhouyiInterrupt.match(record(0x820, 0x4000, 1 << 29 | 3), lastTCB: 0x4000)
  #expect(!printf.ended, "a signal that isn't an exception ends no job")
}

// MARK: - TCBs

@Test func theStubIsTheSpecsSixteenBytes() {
  #expect(ZhouyiTCB.stub.count == 16 && ZhouyiTCB.stub.starts(with: [0x00, 0x80, 0x4F, 0x01]))
  #expect(Array(ZhouyiTCB.stub[4...]) == [0xFF, 0x7F, 0x0C, 0x40, 0xFF, 0x7F, 0x0C, 0x40, 0xFF, 0x7F, 0x0C, 0x40])
  #expect(ZhouyiTCB.stubOffset == 256 && ZhouyiTCB.size == 128)
}

@Test func theHoldTCBCopiesTheLastTaskAndChangesFiveFields() {
  var last = ZhouyiTCB()
  for i in 0..<ZhouyiTCB.size { last.bytes[i] = UInt8(truncatingIfNeeded: i &+ 1) }
  last.set(ZhouyiTCB.Field.flag, 0x1_0081)
  last.set(ZhouyiTCB.Field.interrupt, 0x1FF)
  let hold = ZhouyiTCB.hold(copying: last, startPC: 0x2100, tcbPointer: 0x2000)
  #expect(hold.flag == 0x41, "task type and group end; grid end clear")
  #expect(hold.interrupt == 0xFF, "bit 8 cleared, the rest kept")
  #expect(hold.next == 0 && hold.startPC == 0x2100 && hold.tcbPointer == 0x2000)
  for i in 0..<ZhouyiTCB.size where !(0..<8).contains(i) && !(12..<20).contains(i) && !(108..<112).contains(i) {
    #expect(hold.bytes[i] == last.bytes[i], "byte \(i) is the copy's")
  }
}

@Test func tcbWordsAreLittleEndianAndOffsetsAreRelativeToTheBase() {
  var t = ZhouyiTCB()
  t.set(4, 0xAABB_CCDD)
  #expect(t.bytes[4] == 0xDD && t.bytes[7] == 0xAA && t.next == 0xAABB_CCDD)
  t.set16(20, 0x1234)
  #expect(t.bytes[20] == 0x34 && t.bytes[21] == 0x12)
  #expect(zhouyiOffset(0x1_2000_4000, base: 0x1_2000_0000) == 0x4000)
}

// MARK: - A job's chain

@Test func theInitTCBNamesItsSegmentMMUTCBsGridAndASID0() {
  let t = ZhouyiTCB.gridInit(next: 0x8100, segmentMMUCount: 1, gridID: 5, asid0: 0x1_2000_0000)
  #expect(t.flag == 1 << 16 && t.next == 0x8100)
  #expect(t.word(20) == 5 << 16)
  #expect(t.word(48) == 0x2000_0060)
  #expect(t.word(52) == 1)
  #expect(ZhouyiTCB.gridInit(next: 0, segmentMMUCount: 2, gridID: 0, asid0: 0).flag == 3 << 16)
}

@Test func theSegmentMMUTCBLeavesAddressesAlone() {
  let t = ZhouyiTCB.segmentMMU()
  #expect(t.flag == 0 && t.next == 0 && t.word(24) == 0x31 && t.word(28) == 0)
}

@Test func theTasksOfAGroupGoOnToEachOtherAndOnlyTheLastEndsTheGroup() {
  let first = ZhouyiTCB.task(index: 0, count: 4, next: 0x4180, startPC: 0x4300, tcbPointer: 0x4100, gridID: 7)
  #expect(first.flag == 1 && first.next == 0x4180 && first.interrupt == 0x3D)
  #expect(first.bytes[22] == 7 && first.bytes[26] == 0 && first.bytes[34] == 4 && first.bytes[28] == 1 && first.bytes[40] == 1)
  let last = ZhouyiTCB.task(index: 3, count: 4, next: 0, startPC: 0x4300, tcbPointer: 0x4280, gridID: 7)
  #expect(last.flag == 0x41, "group end; grid end clear")
  #expect(last.interrupt == 0x3D | 0x200 | 0x400, "the core and cluster levels too")
  #expect(last.bytes[26] == 3 && last.bytes[46] == 3 && last.tcbPointer == 0x4280)
}

@Test func aNoopJobsMemoryHoldsItsTCBsInOrderAndTheStubWhereTheHoldTCBsSpcSays() {
  let job = ZhouyiNoopJob(address: 0x4000, asid0Base: 0, gridID: 3)
  let image = job.image()
  func tcb(_ o: Int) -> ZhouyiTCB { ZhouyiTCB(bytes: Array(image[o..<o + 128])) }
  #expect(job.head == 0x4000 && job.holdOffset == 768 && job.stubOffset == 1024 && image.count == 1040)
  #expect(job.lastTaskPointer == 0x4280)
  let initTCB = tcb(0), segment = tcb(128), hold = tcb(768)
  #expect(initTCB.next == 0x4100 && initTCB.flag == 0, "no segment MMU TCB: the Sky1 reports an error with one")
  #expect(segment.bytes == [UInt8](repeating: 0, count: 128))
  var withSegment = ZhouyiJobVariant()
  withSegment.segmentMMUCores = 1
  let other = ZhouyiNoopJob(address: 0x4000, asid0Base: 0, gridID: 3, variant: withSegment).image()
  #expect(ZhouyiTCB(bytes: Array(other[0..<128])).flag == 1 << 16 && ZhouyiTCB(bytes: Array(other[128..<256])).word(24) == 0x31)
  for i in 0..<4 {
    let t = tcb(256 + 128 * i)
    #expect(t.next == (i == 3 ? 0x4300 : UInt32(0x4180 + 128 * i)), "task \(i) goes on to the next, the last to the hold TCB")
    #expect(t.startPC == 0x4400 && t.tcbPointer == UInt32(0x4100 + 128 * i))
  }
  #expect(hold.next == 0 && hold.flag == 0x41 && hold.startPC == 0x4400 && hold.tcbPointer == 0x4300)
  #expect(hold.interrupt == 0x3D | 0x200 | 0x400, "bit 8 was clear already; the rest is the last task's")
  #expect(Array(image[1024..<1040]) == ZhouyiTCB.stub)
  #expect(job.holdNextOffset == 772)
}

@Test func aSingleTaskJobIsAGroupOfOne() {
  let job = ZhouyiNoopJob(address: 0x4000, asid0Base: 0, gridID: 1, tasks: 1)
  let t = ZhouyiTCB(bytes: Array(job.image()[256..<384]))
  #expect(t.flag == 0x41 && t.bytes[34] == 1 && job.holdOffset == 384 && job.lastTaskPointer == 0x4100)
}

@Test func aJobsOffsetsAreRelativeToTheASID0BaseAndItsLinksAreAbsolute() {
  let job = ZhouyiNoopJob(address: 0x1_0000_4000, asid0Base: 0x1_0000_0000, gridID: 1)
  let task = ZhouyiTCB(bytes: Array(job.image()[256..<384]))
  #expect(task.startPC == 0x4400 && task.tcbPointer == 0x4100, "offsets from the ASID 0 base")
  #expect(task.next == 0x4180, "the low 32 bits of the next TCB's address")
  #expect(job.lastTaskPointer == 0x4280)
}


@Test func aThreeCoreJobHasTwoSegmentMMUTCBsFilledAsTheUserModeDriverFillsThem() {
  var variant = ZhouyiJobVariant()
  variant.segmentMMUCores = 3
  let job = ZhouyiNoopJob(address: 0x4000, asid0Base: 0, gridID: 1, variant: variant)
  let image = job.image()
  func tcb(_ o: Int) -> ZhouyiTCB { ZhouyiTCB(bytes: Array(image[o..<o + 128])) }
  #expect(tcb(0).flag == 3 << 16 && tcb(0).next == 0x4180, "two TCBs, and the first task after them")
  #expect(tcb(128).word(24) == 0x31 && tcb(128).word(88) == 0x31, "cores 0 and 1 fill the first TCB's two slots")
  #expect(tcb(256).word(24) == 0x31 && tcb(256).word(88) == 0, "core 2 fills the second TCB's first")
  #expect(job.firstTaskOffset == 384 && job.lastTaskPointer == 0x4000 + 384 + 3 * 128)
  var odd = variant
  odd.flagCount = 1
  #expect(ZhouyiTCB(bytes: Array(ZhouyiNoopJob(address: 0x4000, asid0Base: 0, gridID: 1, variant: odd).image()[0..<128])).flag == 1 << 16)
}
