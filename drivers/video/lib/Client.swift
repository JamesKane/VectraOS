// SPDX-License-Identifier: BSD-3-Clause

// A client's side of a port (D207): its ring pair, its pool registered
// buffer by buffer, its timeline. The boot test and the host tests drive the
// class through this; a player's would be the same.
//
//     var port = try VideoPortClient(node, slots: 8)   // node: a channel opened at S/out
//     try port.attachTimeline()   // port.timeline: a counter that rises with each completion
//     let index = try port.register(vmo, size: 4096)    // the buffer's number, in order
//     _ = port.submit(SubmitSlot(buffer: UInt32(index), length: 4096))
//     for done in try port.reap(wait: true) { ... done.fence ... }

import IPC
import Node
import Ring
import Sys

public enum VideoClientError: Error {
  /// The host refused (a Node error).
  case remote(NodeIPC.NodeError)
  case transport(Status)
  case timedOut
  /// The host's ring or reply isn't what the format says.
  case wire
}

extension VideoClientError {
  static func from(_ e: IPCError<NodeIPC.NodeError>) -> VideoClientError {
    if case .remote(let r) = e { return .remote(r) }
    if case .transport(let s) = e { return .transport(s) }
    return .wire
  }
}

@safe public struct VideoPortClient: ~Copyable {
  var node: NodeIPC.NodeClient
  let mapping: Mapping
  var sq: NativeRing
  var cq: NativeRing
  let serverBell: Handle
  let clientBell: Handle
  public let slots: Int
  /// Buffers registered so far: the next one's index.
  public private(set) var registered = 0
  /// The session's timeline: it rises by one for each completion with data once `attachTimeline` has given it to the host.
  public let timeline: Handle

  /// Makes a ring pair of `slots` (a power of 2) and attaches it to the port `node` is opened at.
  public init(_ node: consuming NodeIPC.NodeClient, slots: Int = 8) throws(VideoClientError) {
    var node = node
    func sys<R: ~Copyable>(_ body: () throws(Status) -> R) throws(VideoClientError) -> R {
      do throws(Status) { return try body() } catch { throw .transport(error) }
    }
    guard let ringSize = RingLayout.size(slotSize: VideoRing.slotSize, count: slots) else {
      throw .transport(.invalidArgs)
    }
    let page = 4096
    let cqOffset = (ringSize + page - 1) & ~(page - 1)
    let size = cqOffset + ((ringSize + page - 1) & ~(page - 1))
    let memory = try sys { () throws(Status) in try VMO.create(size: size) }
    let mapping = try sys { () throws(Status) in try VMO.map(memory, length: size) }
    let base = unsafe mapping.address
    guard unsafe NativeRing.create(base, size: cqOffset, slotSize: VideoRing.slotSize, count: slots,
                                   format: VideoRing.submitFormat),
      unsafe NativeRing.create(base + cqOffset, size: size - cqOffset, slotSize: VideoRing.slotSize, count: slots,
                               format: VideoRing.completionFormat),
      let sq = unsafe NativeRing(attaching: base, size: cqOffset, producer: true, slotSize: VideoRing.slotSize,
                                 format: VideoRing.submitFormat),
      let cq = unsafe NativeRing(attaching: base + cqOffset, size: size - cqOffset, producer: false,
                                 slotSize: VideoRing.slotSize, format: VideoRing.completionFormat)
    else { throw .wire }
    let serverBell = try sys { () throws(Status) in try Counter.create() }
    let clientBell = try sys { () throws(Status) in try Counter.create() }
    let timeline = try sys { () throws(Status) in try Counter.create() }
    let bulk = NodeIPC.Bulk(memory: memory, serverBell: try sys { () throws(Status) in try serverBell.duplicate() },
                            clientBell: try sys { () throws(Status) in try clientBell.duplicate() },
                            sqSlots: UInt32(slots), cqSlots: UInt32(slots), cqOffset: UInt64(cqOffset),
                            dataOffset: UInt64(size), dataSize: 0)
    do throws(IPCError<NodeIPC.NodeError>) { try node.attach(bulk) } catch { throw VideoClientError.from(error) }
    self.node = node
    self.mapping = mapping
    self.sq = sq
    self.cq = cq
    self.serverBell = serverBell
    self.clientBell = clientBell
    self.slots = slots
    self.timeline = timeline
  }


  static func bufferBulk(_ vmo: borrowing Handle, size: Int) throws(Status) -> NodeIPC.Bulk {
    NodeIPC.Bulk(memory: try vmo.duplicate(), serverBell: try Counter.create(), clientBell: try Counter.create(),
                 sqSlots: 0, cqSlots: 0, cqOffset: 0, dataOffset: 0, dataSize: UInt64(size))
  }

  static func timelineBulk(_ counter: borrowing Handle) throws(Status) -> NodeIPC.Bulk {
    NodeIPC.Bulk(memory: try VMO.create(size: 4096), serverBell: try counter.duplicate(), clientBell: try Counter.create(),
                 sqSlots: 0, cqSlots: 0, cqOffset: 0, dataOffset: 0, dataSize: 0)
  }

  /// Registers `vmo` as the pool's next buffer, `size` bytes of it usable: its index.
  public mutating func register(_ vmo: borrowing Handle, size: Int) throws(VideoClientError) -> Int {
    let bulk: NodeIPC.Bulk
    do throws(Status) { bulk = try Self.bufferBulk(vmo, size: size) } catch { throw .transport(error) }
    do throws(IPCError<NodeIPC.NodeError>) { try node.attach(bulk) } catch { throw VideoClientError.from(error) }
    registered += 1
    return registered - 1
  }

  /// Gives the host the session's timeline counter to add to.
  public mutating func attachTimeline() throws(VideoClientError) {
    let bulk: NodeIPC.Bulk
    do throws(Status) { bulk = try Self.timelineBulk(timeline) } catch { throw .transport(error) }
    do throws(IPCError<NodeIPC.NodeError>) { try node.attach(bulk) } catch { throw VideoClientError.from(error) }
  }

  /// Puts a slot on the submit ring, ringing the host if it sleeps. False if the ring is full.
  public mutating func submit(_ s: SubmitSlot) -> Bool {
    guard sq.space() > 0 else { return false }
    s.bytes.withUnsafeBytes { unsafe sq.slot(0).copyMemory(from: $0.baseAddress!, byteCount: VideoRing.slotSize) }
    if sq.publish(1) { try? Counter.add(serverBell, 1) }
    return true
  }

  /// The completions there are; with `wait`, at least one, or `timedOut`.
  public mutating func reap(wait: Bool, timeout: Int64 = 10_000_000_000) throws(VideoClientError) -> [Completion] {
    let now = Clock.monotonic()
    let deadline = timeout > Int64.max - now ? Int64.max : now + timeout
    while true {
      let n = cq.ready()
      if cq.broken { throw .wire }
      if n > 0 {
        var out: [Completion] = []
        for i in 0..<n {
          var bytes = [UInt8](repeating: 0, count: VideoRing.slotSize)
          bytes.withUnsafeMutableBytes { unsafe cq.get(i, to: $0.baseAddress!) }
          guard let c = Completion(bytes: bytes) else { throw .wire }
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
  public func timelineValue() -> Int64 {
    (try? Counter.read(timeline)) ?? 0
  }

  /// Waits for the timeline to reach `value`.
  public func waitTimeline(_ value: UInt64, timeout: Int64 = 10_000_000_000) throws(VideoClientError) {
    do throws(Status) { try Counter.wait(timeline, until: Int64(value), deadline: Clock.monotonic() + timeout) } catch {
      throw error == .timedOut ? .timedOut : .transport(error)
    }
  }
}
