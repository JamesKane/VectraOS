// SPDX-License-Identifier: BSD-3-Clause

// The `csf` capset's protocol side, in the driver host (D173 section 7):
// `GPUCSFIPC.Context` served from a `CSFService` (Service.swift), one
// context to a client. The host's Device makes one `CSFServer` over its
// backend, serves `server.deviceSession` as the class's Device (capset
// `GPUCapset.csf`) to each connection, calls `server.pump()` from the
// interrupts' threads and runs `server.clock` on one of its own, for what
// falls due. Calls from the dispatcher's thread and the pumps meet at the
// server's lock, which is the service's.

import GPUDevice
import IPC
import Node
import Sys

/// The clients' counters (a page and its Signal: sys-counter(2)) by the number the service holds each as (the host's backend
/// calls these from its `counterValue`, `raiseCounter` and `closeCounter`), under the server's lock.
enum CSFCounters {
  final class Kept {
    let id: UInt32
    let counter: Counter
    init(id: UInt32, counter: consuming Counter) {
      self.id = id
      self.counter = counter
    }
  }
  /// Used under the server's lock alone.
  final class Book: @unchecked Sendable {
    var kept: [Kept] = []
    var next: UInt32 = 1
  }
  static let book = Book()

  static func add(_ counter: consuming Counter) -> UInt32 {
    let id = book.next
    book.next += 1
    book.kept.append(Kept(id: id, counter: counter))
    return id
  }

  static func value(_ id: UInt32) -> UInt64 {
    guard let k = book.kept.first(where: { $0.id == id }) else { return 0 }
    return UInt64(max(k.counter.read(), 0))
  }

  /// Raised by the difference: counters only add.
  static func raise(_ id: UInt32, to value: UInt64) {
    guard let k = book.kept.first(where: { $0.id == id }), let add = CSFCounterValue.delta(now: k.counter.read(), to: value) else { return }
    try? k.counter.add(add)
  }

  static func close(_ id: UInt32) { book.kept.removeAll { $0.id == id } }
}

func gpuError(_ e: CSFServiceError) -> GPUCSFIPC.GPUError {
  switch e {
  case .invalid: .invalid
  case .notFound: .notFound
  case .unavailable: .unavailable
  case .noMemory: .noMemory
  case .lost: .lost
  case .notPermitted: .notPermitted
  }
}

public final class CSFServer<Backend: CSFBackend>: @unchecked Sendable {
  let lock = Lock()
  var service: CSFService<Backend>
  let dispatcher: IPCDispatcher
  /// A VMO over the buffer of a backend key, for a client to map.
  let bufferVMO: (Int) -> Handle?
  /// Pins a client's VMO of `size` bytes as a buffer, and gives its backend key.
  let importVMO: (consuming Handle, UInt64) -> Int?
  /// Whether a handle is the right to the privileged priorities (D198): the host asks the kernel what it is.
  let holdsPriorityRight: (borrowing Handle) -> Bool
  /// Added to when something falls due before the clock thread would wake (nil: none could be made).
  let kick: Counter?
  var connections = 0

  public init(service: consuming CSFService<Backend>, dispatcher: IPCDispatcher, bufferVMO: @escaping (Int) -> Handle?,
              importVMO: @escaping (consuming Handle, UInt64) -> Int? = { _, _ in nil },
              holdsPriorityRight: @escaping (borrowing Handle) -> Bool = { _ in false }) {
    self.service = service
    self.dispatcher = dispatcher
    self.bufferVMO = bufferVMO
    self.importVMO = importVMO
    self.holdsPriorityRight = holdsPriorityRight
    kick = try? Counter.create()
  }

  /// The class's Device for this GPU, for one connection.
  public var deviceSession: CSFDeviceSession<Backend> {
    lock.lock()
    defer { lock.unlock() }
    connections += 1
    return CSFDeviceSession(server: self, connection: connections)
  }

  /// Unlock after a call that may have set an earlier time to pump at.
  func unlock() {
    let wake = service.takeKick()
    lock.unlock()
    if wake { try? kick?.add(1) }
  }

  /// What is due (see `CSFService.pump`).
  public func pump() {
    lock.lock()
    service.pump()
    unlock()
  }

  /// The thread that pumps on time: at the service's next time or `watchdog`'s (read under the lock), and sooner when
  /// a call kicks it. Returns only if there is no counter to sleep on.
  public func clock(watchdog: () -> Int64) {
    guard kick != nil else { return }
    var seen: Int64 = 0
    while true {
      lock.lock()
      let until = Int64(truncatingIfNeeded: service.plan(latest: UInt64(max(0, watchdog()))))
      lock.unlock()
      // Not sooner than 1 ms: a time already past (a halt for the power, with nothing polled) must not spin.
      try? kick?.wait(until: seen + 1, deadline: max(until, Clock.monotonic() + 1_000_000))
      seen = kick?.read() ?? seen
      pump()
    }
  }
}

/// The class's Device over a CSF GPU: the one capset.
public struct CSFDeviceSession<Backend: CSFBackend>: GPUDeviceIPC.DeviceHandler {
  let server: CSFServer<Backend>
  let connection: Int

  public func capsets() -> [UInt32] { [GPUCapset.csf] }

  public func open(capset: UInt32) throws(GPUDeviceIPC.GPUError) -> Handle {
    guard capset == GPUCapset.csf else { throw .notFound }
    guard let ends = try? server.dispatcher.pair() else { throw .noMemory }
    let id: Int
    server.lock.lock()
    do throws(CSFServiceError) {
      id = try server.service.open(connection: connection)
    } catch {
      server.lock.unlock()
      throw error == .lost ? .lost : .unavailable
    }
    server.lock.unlock()
    // The session closes the context when it goes, added or not.
    let session = CSFContextSession(server: server, context: id)
    guard (try? server.dispatcher.add(GPUCSFIPC.ContextServer(channel: ends.b, impl: session))) != nil
    else { throw .noMemory }
    return ends.a
  }
}

/// One client's context; closing its channel closes the context.
public final class CSFContextSession<Backend: CSFBackend>: GPUCSFIPC.ContextHandler {
  let server: CSFServer<Backend>
  let context: Int

  init(server: CSFServer<Backend>, context: Int) {
    self.server = server
    self.context = context
  }

  deinit {
    server.lock.lock()
    server.service.closeContext(context)
    server.unlock()
  }

  public func info() -> GPUCSFIPC.Info {
    server.lock.lock()
    defer { server.lock.unlock() }
    let d = server.service.device
    return GPUCSFIPC.Info(
      gpuID: d.gpuID, csfID: d.csfID, interfaceVersion: d.interfaceVersion, features: d.features,
      shaderPresent: d.shaderPresent, tilerPresent: d.tilerPresent, l2Present: d.l2Present, asPresent: d.asPresent,
      vaBits: UInt32(d.vaBits), pageSizes: 0x0020_1000, groupSlots: UInt32(d.groupSlots),
      queuesPerGroup: UInt32(d.queuesPerGroup), workRegisters: UInt32(d.workRegisters), unpreservedRegisters: 4,
      scoreboards: UInt32(d.scoreboards), priorities: server.service.allowedPriorities)
  }

  public func limits() -> GPUCSFIPC.Limits {
    server.lock.lock()
    defer { server.lock.unlock() }
    let d = server.service.device
    return GPUCSFIPC.Limits(
      maxThreads: d.threadMaxThreads, maxWorkgroupSize: d.threadMaxWorkgroupSize, maxBarrierSize: d.threadMaxBarrierSize,
      threadFeatures: d.threadFeatures)
  }

  public func textureFeatures() -> UInt32 {
    server.lock.lock()
    defer { server.lock.unlock() }
    return server.service.device.textureFeatures0
  }

  public func importBuffer(vmo: consuming Handle, size: UInt64) throws(GPUCSFIPC.GPUError) -> UInt32 {
    server.lock.lock()
    defer { server.lock.unlock() }
    guard let key = server.importVMO(vmo, size) else { throw .noMemory }
    do { return try server.service.adoptBuffer(context, key: key, size: size) } catch { throw gpuError(error) }
  }

  public func createVM(userRange: UInt64) throws(GPUCSFIPC.GPUError) -> GPUCSFIPC.VMInfo {
    server.lock.lock()
    defer { server.lock.unlock() }
    do {
      let vm = try server.service.createVM(context, userRange: userRange)
      return GPUCSFIPC.VMInfo(id: vm.id, userRange: vm.userRange)
    } catch { throw gpuError(error) }
  }

  public func destroyVM(vm: UInt32) throws(GPUCSFIPC.GPUError) {
    server.lock.lock()
    defer { server.unlock() }
    do { try server.service.destroyVM(context, vm) } catch { throw gpuError(error) }
  }

  public func createBuffer(size: UInt64, flags: UInt32) throws(GPUCSFIPC.GPUError) -> GPUCSFIPC.Buffer {
    server.lock.lock()
    defer { server.lock.unlock() }
    let made: (id: UInt32, key: Int, size: UInt64)
    do { made = try server.service.createBuffer(context, size: size, flags: flags) } catch { throw gpuError(error) }
    guard let vmo = server.bufferVMO(made.key) else {
      try? server.service.destroyBuffer(context, made.id)
      throw .noMemory
    }
    return GPUCSFIPC.Buffer(vmo: vmo, id: made.id, size: made.size)
  }

  public func destroyBuffer(id: UInt32) throws(GPUCSFIPC.GPUError) {
    server.lock.lock()
    defer { server.lock.unlock() }
    do { try server.service.destroyBuffer(context, id) } catch { throw gpuError(error) }
  }

  public func bind(vm: UInt32, buffer: UInt32, offset: UInt64, size: UInt64, address: UInt64, flags: UInt32)
    throws(GPUCSFIPC.GPUError)
  {
    server.lock.lock()
    defer { server.lock.unlock() }
    do {
      try server.service.bind(context, vm: vm, buffer: buffer, offset: offset, size: size, address: address, flags: flags)
    } catch { throw gpuError(error) }
  }

  public func unbind(vm: UInt32, address: UInt64, size: UInt64) throws(GPUCSFIPC.GPUError) {
    server.lock.lock()
    defer { server.lock.unlock() }
    do { try server.service.unbind(context, vm: vm, address: address, size: size) } catch { throw gpuError(error) }
  }

  public func createHeap(vm: UInt32, initialChunks: UInt32, chunkSize: UInt32, maxChunks: UInt32, targetInFlight: UInt32)
    throws(GPUCSFIPC.GPUError) -> GPUCSFIPC.HeapInfo
  {
    server.lock.lock()
    defer { server.lock.unlock() }
    do {
      let h = try server.service.createHeap(context, vm: vm, initialChunks: initialChunks, chunkSize: chunkSize,
                                            maxChunks: maxChunks, targetInFlight: targetInFlight)
      return GPUCSFIPC.HeapInfo(handle: h.handle, contextAddress: h.contextVA, firstChunk: h.firstChunk)
    } catch { throw gpuError(error) }
  }

  public func destroyHeap(handle: UInt32) throws(GPUCSFIPC.GPUError) {
    server.lock.lock()
    defer { server.lock.unlock() }
    do { try server.service.destroyHeap(context, heap: handle) } catch { throw gpuError(error) }
  }

  public func createGroup(vm: UInt32, queues: [GPUCSFIPC.QueueConfig], priority: UInt32) throws(GPUCSFIPC.GPUError)
    -> UInt32
  {
    var configs: [(ringSize: UInt32, priority: UInt32)] = []
    for q in queues { configs.append((q.ringSize, q.priority)) }
    server.lock.lock()
    defer { server.unlock() }
    do { return try server.service.createGroup(context, vm: vm, queues: configs, priority: priority) } catch {
      throw gpuError(error)
    }
  }

  public func destroyGroup(group: UInt32) throws(GPUCSFIPC.GPUError) {
    server.lock.lock()
    defer { server.unlock() }
    do { try server.service.destroyGroup(context, group) } catch { throw gpuError(error) }
  }

  public func groupState(group: UInt32) throws(GPUCSFIPC.GPUError) -> GPUCSFIPC.GroupState {
    server.lock.lock()
    defer { server.lock.unlock() }
    do {
      let s = try server.service.groupState(context, group)
      return GPUCSFIPC.GroupState(state: s.state, fatalQueues: s.fatalQueues, resident: s.resident)
    } catch { throw gpuError(error) }
  }

  public func grantPriorities(right: consuming Handle) throws(GPUCSFIPC.GPUError) -> UInt32 {
    // The kernel says what the handle is; the handle goes when this call ends, whichever way it does.
    guard server.holdsPriorityRight(right) else { throw .notPermitted }
    server.lock.lock()
    defer { server.lock.unlock() }
    do { return try server.service.grantPriorities(context) } catch { throw gpuError(error) }
  }

  public func groupPriority(group: UInt32) throws(GPUCSFIPC.GPUError) -> GPUCSFIPC.GroupPriority {
    server.lock.lock()
    defer { server.lock.unlock() }
    do {
      let p = try server.service.groupPriority(context, group)
      return GPUCSFIPC.GroupPriority(priority: p.priority, slotPriority: p.slot ?? 0xFFFF)
    } catch { throw gpuError(error) }
  }

  public func addSync(page: consuming Handle, signal: consuming Handle) throws(GPUCSFIPC.GPUError) -> UInt32 {
    guard let counter = try? Counter(memory: page, signal: signal) else { throw .invalid }
    server.lock.lock()
    defer { server.lock.unlock() }
    let id = CSFCounters.add(counter)
    do { return try server.service.addSync(context, counter: id) } catch {
      CSFCounters.close(id)
      throw gpuError(error)
    }
  }

  public func removeSync(id: UInt32) {
    server.lock.lock()
    server.service.removeSync(context, id)
    server.unlock()
  }

  public func post(group: UInt32, jobs: [GPUCSFIPC.Job], waits: [GPUCSFIPC.SyncValue], signals: [GPUCSFIPC.SyncValue]) {
    var js: [CSFJob] = []
    for j in jobs { js.append(CSFJob(queue: j.queue, stream: j.stream, size: j.size, flush: j.flush)) }
    var ws: [CSFSync] = []
    for w in waits { ws.append(CSFSync(id: w.id, value: w.value)) }
    var ss: [CSFSync] = []
    for s in signals { ss.append(CSFSync(id: s.id, value: s.value)) }
    server.lock.lock()
    defer { server.unlock() }
    server.service.post(context, group: group, jobs: js, waits: ws, signals: ss)
  }

  public func submit(group: UInt32, jobs: [GPUCSFIPC.Job], waits: [GPUCSFIPC.SyncValue],
                     signals: [GPUCSFIPC.SyncValue]) throws(GPUCSFIPC.GPUError) {
    var js: [CSFJob] = []
    for j in jobs { js.append(CSFJob(queue: j.queue, stream: j.stream, size: j.size, flush: j.flush)) }
    var ws: [CSFSync] = []
    for w in waits { ws.append(CSFSync(id: w.id, value: w.value)) }
    var ss: [CSFSync] = []
    for s in signals { ss.append(CSFSync(id: s.id, value: s.value)) }
    server.lock.lock()
    defer { server.unlock() }
    do { try server.service.submit(context, group: group, jobs: js, waits: ws, signals: ss) } catch {
      throw gpuError(error)
    }
  }
}
