// SPDX-License-Identifier: BSD-3-Clause

// The GPU class's client side (D121, after todhchai's): a context on a
// GPU's capset, over a display host's `gpu` service in /dev (devmgr mounts
// each at /dev/display<n>, D120), with its blobs mapped into this
// process and its syncs as counters of ours. It knows nothing of Vulkan: a
// driver's transport is built on it (the Venus client driver's, in the
// native driver registry, graphics/vulkan/drivers/native).

import GPUDevice
import IPC
import Node
import Sys

public enum GPUClientError: Error {
  case noDevice
  case failed
}

/// A blob's mapping in this process, until it is released.
final class BlobMapping {
  let resource: UInt32
  let mapping: Mapping
  /// The Window on it, a part of the device's memory.
  let window: Handle
  init(resource: UInt32, mapping: consuming Mapping, window: consuming Handle) {
    self.resource = resource
    self.mapping = mapping
    self.window = window
  }
}

public final class GPUContext: @unchecked Sendable {
  /// Where a process's GPUs are: its namespace, set by the program before
  /// a driver connects (natively, the namespace from its Startup).
  public static var namespace: Namespace? {
    get { settings.namespace }
    set { settings.namespace = newValue }
  }
  final class Settings: @unchecked Sendable { var namespace: Namespace? }
  static let settings = Settings()

  var client: GPUDeviceIPC.ContextClient
  /// Guards each call on the channel.
  let io = Lock()
  /// The driver's lock for its own state (`lock`), apart from `io`: the
  /// driver calls us while holding it.
  let state = Lock()
  public let capset: [UInt8]
  public let device: String
  var mappings: [BlobMapping] = []
  var syncs: [(id: UInt32, counter: SyncCounter)] = []

  /// A context on capset `capset` of the first GPU in /dev that has it.
  public init(capset id: UInt32) throws(GPUClientError) {
    guard let ns = Self.namespace else { throw .noDevice }
    let names = ((try? ns.list("/dev")) ?? []).map { $0.name }.filter { $0.utf8.starts(with: "display".utf8) }
    for name in names {
      guard let channel = try? ns.connect("/dev/\(name)/gpu") else { continue }
      var device = GPUDeviceIPC.DeviceClient(channel: channel)
      guard let sets = try? device.capsets(), sets.contains(id), let context = try? device.open(capset: id) else {
        continue
      }
      client = GPUDeviceIPC.ContextClient(channel: context)
      guard let bytes = try? client.capset() else { throw .failed }
      capset = bytes
      self.device = name
      return
    }
    throw .noDevice
  }


  /// The last thing that failed, in words, for whoever gives the context up.
  public private(set) var lastFailure = ""

  /// A blob that came to nothing: said, with how many this program has mapped. Under `io`.
  func failed(_ what: String) -> GPUClientError {
    lastFailure = what + ", with \(mappings.count) mapped"
    Log.warning("gpu: " + lastFailure)
    return .failed
  }

  /// What a call answered: the driver's error, or that it got no answer.
  static func code(_ e: IPCError<GPUDeviceIPC.GPUError>) -> String {
    switch e {
    case .remote(let r): return "error \(r.rawValue)"
    case .transport(let s): return "status \(s.rawValue)"
    case .wire: return "no answer it could read"
    }
  }

  public func lock() { state.lock() }
  public func unlock() { state.unlock() }

  /// A blob, mapped if `flags` says mappable (1): its resource and address.
  public func createBlob(id: UInt64, size: Int, flags: UInt32) throws(GPUClientError)
    -> (resource: UInt32, address: UnsafeMutableRawPointer?)
  {
    try unsafe io.withLock { () throws(GPUClientError) in
      let resource: UInt32
      do throws(IPCError<GPUDeviceIPC.GPUError>) { resource = try client.createBlob(id: id, size: UInt64(size), flags: flags) } catch {
        throw failed("the driver made no blob of \(size) bytes (\(Self.code(error)))")
      }
      guard flags & 1 != 0 else { return (resource, nil) }
      let window: Handle
      do throws(IPCError<GPUDeviceIPC.GPUError>) { window = try client.map(resource: resource) } catch {
        try? client.release(resource: resource)
        throw failed("the driver mapped no blob of \(size) bytes (\(Self.code(error)))")
      }
      let mapping: Mapping
      do throws(Status) { mapping = try Mapping(window: window, length: UInt64(size)) } catch {
        try? client.release(resource: resource)
        throw failed("a blob of \(size) bytes is not mapped here (status \(error.rawValue))")
      }
      let address = unsafe mapping.address
      mappings.append(BlobMapping(resource: resource, mapping: mapping, window: window))
      return unsafe (resource, address)
    }
  }


  /// Unmaps a blob and lets it go.
  public func release(resource: UInt32) {
    io.withLock {
      mappings.removeAll { $0.resource == resource }
      try? client.release(resource: resource)
    }
  }

  /// A sync: a counter of ours at `initial`, which the driver raises.
  public func createSync(_ initial: UInt64) throws(GPUClientError) -> UInt32 {
    try io.withLock { () throws(GPUClientError) -> UInt32 in
      guard let counter = try? SyncCounter(initial), let theirs = counter.handles(),
        let id = try? client.addSync(page: Handle(raw: theirs.page), signal: Handle(raw: theirs.signal))
      else { throw .failed }
      syncs.append((id, counter))
      return id
    }
  }

  public func destroySync(_ id: UInt32) {
    io.withLock {
      guard let i = syncs.firstIndex(where: { $0.id == id }) else { return }
      _ = syncs.remove(at: i)
      try? client.removeSync(id: id)
    }
  }

  func counter(_ id: UInt32) -> SyncCounter? { io.withLock { syncs.first { $0.id == id }?.counter } }

  public func readSync(_ id: UInt32) throws(GPUClientError) -> UInt64 {
    guard let c = counter(id) else { throw .failed }
    return c.value
  }

  public func writeSync(_ id: UInt32, _ value: UInt64) throws(GPUClientError) {
    guard let c = counter(id) else { throw .failed }
    c.raise(to: value)
  }

  public func submit(_ stream: [UInt8], timeline: UInt32, syncs: [(id: UInt32, value: UInt64)]) throws(GPUClientError) {
    try io.withLock { () throws(GPUClientError) in
      let values = syncs.map { GPUDeviceIPC.SyncValue(id: $0.id, value: $0.value) }
      guard (try? client.submit(timeline: timeline, stream: stream, syncs: values)) != nil else { throw .failed }
    }
  }

  /// Until the syncs reach their values (each, or any), or the timeout;
  /// false on the timeout.
  public func wait(_ syncs: [(id: UInt32, value: UInt64)], any: Bool, timeoutNanoseconds: UInt64) throws(GPUClientError)
    -> Bool
  {
    var all: [(sync: SyncCounter, value: UInt64)] = []
    for s in syncs {
      guard let c = counter(s.id) else { throw .failed }
      all.append((c, s.value))
    }
    return SyncCounter.wait(all, any: any, deadline: deadline(after: timeoutNanoseconds))
  }

  public func pause(nanoseconds: UInt64) { sleep(until: Clock.monotonic() + Int64(nanoseconds)) }
}
