// SPDX-License-Identifier: BSD-3-Clause

// A client's side of a session's two ports (D208): the model container attached at `model`, and at `io` its ring
// pair, its tensor buffers registered one VMO at a time and its timeline. The boot test and the host tests drive the
// class through this; a program that runs models would be the same.
//
//     try AccelClient.attachModel(try ns.open("/dev/accel/0/3/model"), vmo: file.vmo, size: file.size)
//     var io = try AccelPortClient(try ns.open("/dev/accel/0/3/io"), slots: 8)
//     try io.attachTimeline()
//     let input = try io.register(inputVMO)           // the buffer's number, in order
//     _ = io.submit(SubmitJob(tag: 1, inputs: [UInt32(input)], outputs: [UInt32(output)]))
//     for done in try io.reap(wait: true) { ... done.status, done.fence ... }

import IPC
import Node
import Ring
import Sys

public enum AccelClientError: Error {
  /// The host refused (a Node error).
  case remote(NodeIPC.NodeError)
  case transport(Status)
  case timedOut
  /// The host's ring or reply isn't what the format says.
  case wire
}

extension AccelClientError {
  static func from(_ e: IPCError<NodeIPC.NodeError>) -> AccelClientError {
    if case .remote(let r) = e { return .remote(r) }
    if case .transport(let s) = e { return .transport(s) }
    return .wire
  }
}

public enum AccelClient {
  /// Attaches `vmo` (a `.vxm`, `size` bytes of it) at a session's `model` node, which `node` is opened at.
  public static func attachModel(_ node: consuming NodeIPC.NodeClient, vmo: borrowing Handle, size: Int) throws(AccelClientError) {
    var node = node
    let bulk: NodeIPC.Bulk
    do throws(Status) {
      bulk = NodeIPC.Bulk(memory: try vmo.duplicate(), serverBell: try Counter.create(), clientBell: try Counter.create(),
                          sqSlots: 0, cqSlots: 0, cqOffset: 0, dataOffset: 0, dataSize: UInt64(size))
    } catch { throw .transport(error) }
    do throws(IPCError<NodeIPC.NodeError>) { try node.attach(bulk) } catch { throw AccelClientError.from(error) }
  }
}

@safe public struct AccelPortClient: ~Copyable {
  var node: NodeIPC.NodeClient
  let mapping: Mapping
  var sq: NativeRing
  var cq: NativeRing
  let serverBell: Handle
  let clientBell: Handle
  public let slots: Int
  /// Buffers registered so far: the next one's index.
  public private(set) var registered = 0
  /// The session's timeline: it rises by one for each job that ended well once `attachTimeline` has given it to the host.
  public let timeline: Handle

  /// Makes a ring pair of `slots` (a power of 2) and attaches it to the port `node` is opened at.
  public init(_ node: consuming NodeIPC.NodeClient, slots: Int = 8) throws(AccelClientError) {
    var node = node
    func sys<R: ~Copyable>(_ body: () throws(Status) -> R) throws(AccelClientError) -> R {
      do throws(Status) { return try body() } catch { throw .transport(error) }
    }
    guard let ringSize = RingLayout.size(slotSize: AccelRing.slotSize, count: slots) else { throw .transport(.invalidArgs) }
    let page = 4096
    let cqOffset = (ringSize + page - 1) & ~(page - 1)
    let size = cqOffset + ((ringSize + page - 1) & ~(page - 1))
    let memory = try sys { () throws(Status) in try VMO.create(size: size) }
    let mapping = try sys { () throws(Status) in try VMO.map(memory, length: size) }
    let base = unsafe mapping.address
    guard unsafe NativeRing.create(base, size: cqOffset, slotSize: AccelRing.slotSize, count: slots, format: AccelRing.submitFormat),
      unsafe NativeRing.create(base + cqOffset, size: size - cqOffset, slotSize: AccelRing.slotSize, count: slots,
                               format: AccelRing.completionFormat),
      let sq = unsafe NativeRing(attaching: base, size: cqOffset, producer: true, slotSize: AccelRing.slotSize,
                                 format: AccelRing.submitFormat),
      let cq = unsafe NativeRing(attaching: base + cqOffset, size: size - cqOffset, producer: false, slotSize: AccelRing.slotSize,
                                 format: AccelRing.completionFormat)
    else { throw .wire }
    let serverBell = try sys { () throws(Status) in try Counter.create() }
    let clientBell = try sys { () throws(Status) in try Counter.create() }
    let timeline = try sys { () throws(Status) in try Counter.create() }
    let bulk = NodeIPC.Bulk(memory: memory, serverBell: try sys { () throws(Status) in try serverBell.duplicate() },
                            clientBell: try sys { () throws(Status) in try clientBell.duplicate() }, sqSlots: UInt32(slots),
                            cqSlots: UInt32(slots), cqOffset: UInt64(cqOffset), dataOffset: UInt64(size), dataSize: 0)
    do throws(IPCError<NodeIPC.NodeError>) { try node.attach(bulk) } catch { throw AccelClientError.from(error) }
    self.node = node
    self.mapping = mapping
    self.sq = sq
    self.cq = cq
    self.serverBell = serverBell
    self.clientBell = clientBell
    self.slots = slots
    self.timeline = timeline
  }

  /// Registers `vmo` as the pool's next buffer: its index. The VMO's size is the buffer's; it should be
  /// write-combining (a device that isn't cache coherent reads and writes it where it is).
  public mutating func register(_ vmo: borrowing Handle) throws(AccelClientError) -> Int {
    let bulk: NodeIPC.Bulk
    do throws(Status) {
      let size = try VMO.size(vmo)
      bulk = NodeIPC.Bulk(memory: try vmo.duplicate(), serverBell: try Counter.create(), clientBell: try Counter.create(),
                          sqSlots: 0, cqSlots: 0, cqOffset: 0, dataOffset: 0, dataSize: UInt64(size))
    } catch { throw .transport(error) }
    do throws(IPCError<NodeIPC.NodeError>) { try node.attach(bulk) } catch { throw AccelClientError.from(error) }
    registered += 1
    return registered - 1
  }

  /// Gives the host the session's timeline counter to add to.
  public mutating func attachTimeline() throws(AccelClientError) {
    let bulk: NodeIPC.Bulk
    do throws(Status) {
      bulk = NodeIPC.Bulk(memory: try VMO.create(size: 4096), serverBell: try timeline.duplicate(), clientBell: try Counter.create(),
                          sqSlots: 0, cqSlots: 0, cqOffset: 0, dataOffset: 0, dataSize: 0)
    } catch { throw .transport(error) }
    do throws(IPCError<NodeIPC.NodeError>) { try node.attach(bulk) } catch { throw AccelClientError.from(error) }
  }

  /// Puts a job on the submit ring, ringing the host if it sleeps. False if the ring is full.
  public mutating func submit(_ s: SubmitJob) -> Bool {
    guard sq.space() > 0 else { return false }
    s.bytes.withUnsafeBytes { unsafe sq.slot(0).copyMemory(from: $0.baseAddress!, byteCount: AccelRing.slotSize) }
    if sq.publish(1) { try? Counter.add(serverBell, 1) }
    return true
  }

  /// The completions there are; with `wait`, at least one, or `timedOut`.
  public mutating func reap(wait: Bool, timeout: Int64 = 10_000_000_000) throws(AccelClientError) -> [JobCompletion] {
    let now = Clock.monotonic()
    let deadline = timeout > Int64.max - now ? Int64.max : now + timeout
    while true {
      let n = cq.ready()
      if cq.broken { throw .wire }
      if n > 0 {
        var out: [JobCompletion] = []
        for i in 0..<n {
          var bytes = [UInt8](repeating: 0, count: AccelRing.slotSize)
          bytes.withUnsafeMutableBytes { unsafe cq.get(i, to: $0.baseAddress!) }
          guard let c = JobCompletion(bytes: bytes) else { throw .wire }
          out.append(c)
        }
        if cq.release(n) { try? Counter.add(serverBell, 1) }
        return out
      }
      guard wait else { return [] }
      if cq.prepareSleep() {
        if let rung = try? Counter.read(clientBell), rung > 0 {
          try? Counter.add(clientBell, -rung)
          cq.endSleep()
          continue
        }
        do throws(Status) { try Counter.wait(clientBell, until: 1, deadline: deadline) } catch {
          cq.endSleep()
          throw error == .timedOut ? .timedOut : .transport(error)
        }
        if let rung = try? Counter.read(clientBell), rung > 0 { try? Counter.add(clientBell, -rung) }
        cq.endSleep()
      }
    }
  }

  /// The timeline's value now.
  public func timelineValue() -> Int64 { (try? Counter.read(timeline)) ?? 0 }

  /// Waits for the timeline to reach `value`.
  public func waitTimeline(_ value: UInt64, timeout: Int64 = 10_000_000_000) throws(AccelClientError) {
    do throws(Status) { try Counter.wait(timeline, until: Int64(value), deadline: Clock.monotonic() + timeout) } catch {
      throw error == .timedOut ? .timedOut : .transport(error)
    }
  }
}
