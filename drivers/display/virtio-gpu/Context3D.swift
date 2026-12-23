// SPDX-License-Identifier: BSD-3-Clause

// virtio-gpu's 3D side in its driver host (D121, after todhchai's): the GPU class
// (`GPUDeviceIPC`) over contexts on the device's capsets. A context's blobs
// are made by the host's renderer; a mappable one is mapped in a chunk of
// the host-visible region that is the context's alone (Chunks.swift): a
// Window divided from the BAR's, cached as the host says, which the client
// is given a handle of with the chunk's first blob. The chunk's last blob
// released, or the context closed, destroys that Window, which unmaps the
// client, and only then may the chunk be another's.
// Fences go as empty SUBMIT_3D requests
// on the stream's timeline; the device answers them once the work before
// is done, and their syncs (the client's counters) are raised then.

import GPUDevice
import IPC
import Sys
import Virtio
import VirtioGPU

/// A context: its blobs and the client's sync counters.
final class ContextState {
  let id: UInt32
  let capset: UInt32
  var blobs: [(resource: UInt32, size: UInt64, place: BlobChunks.Place?)] = []
  var chunks = BlobChunks()
  var windows: [ChunkWindow] = []
  var syncs: [(id: UInt32, counter: SyncCounter)] = []
  var nextSync: UInt32 = 1
  init(id: UInt32, capset: UInt32) {
    self.id = id
    self.capset = capset
  }
}

/// A client's sync: the counter it gave.
final class SyncCounter {
  let counter: Counter
  init(_ counter: consuming Counter) { self.counter = counter }
}

/// The Window on a context's chunk, of which the client has a handle.
final class ChunkWindow {
  let chunk: UInt32
  let window: Handle
  init(chunk: UInt32, window: consuming Handle) {
    self.chunk = chunk
    self.window = window
  }
}

/// A fence in flight: what it raises when the device answers it.
struct FenceSlot {
  let context: ContextState
  let syncs: [GPUDeviceIPC.SyncValue]
}

extension GPUDevice {
  /// One context's most fences in flight: the rest are others'.
  static var fenceShare: Int { slotCount * 2 / 3 }

  /// A fence on `timeline` of `context` raising `syncs` when it signals.
  /// With its share or every slot in flight, it waits a second for one, in
  /// all: the dispatcher serves every client.
  func fence(_ context: ContextState, timeline: UInt32, syncs: [GPUDeviceIPC.SyncValue]) throws(GPUDeviceIPC.GPUError) {
    let slot = GPU.take(within: 1_000_000_000, now: { Clock.monotonic() }, {
      self.lock.withLock {
        GPU.freeSlot(Self.slotCount, context: context.id, share: Self.fenceShare) { self.fences[$0]?.context.id }
      }
    }, wait: { self.waitForInterrupt(deadline: $0) })
    guard let i = slot else { throw .lost }
    let request = GPU.submit3D(context.id, stream: [], fence: nextFence, ring: UInt8(timeline))
    nextFence += 1
    let at = unsafe UnsafeMutableRawPointer(bitPattern: slab.address + UInt(i * Self.slotSize))!
    request.withUnsafeBytes { unsafe at.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    let bus = slab.bus + UInt64(i * Self.slotSize)
    // Its slot is taken before the device can answer it.
    lock.withLock { fences[i] = FenceSlot(context: context, syncs: syncs) }
    guard submit([Buffer(address: bus, length: UInt32(request.count), deviceWrites: false),
                  Buffer(address: bus + 64, length: UInt32(GPU.headerSize), deviceWrites: true)])
    else {
      lock.withLock { fences[i] = nil }
      throw .lost
    }
  }

  /// A fence's answer: its syncs raised (never lowered). Under the lock.
  func completeFence(_ i: Int) {
    guard i >= 0, i < fences.count, let slot = fences[i] else { return }
    fences[i] = nil
    let response = unsafe UnsafeRawPointer(bitPattern: slab.address + UInt(i * Self.slotSize + 64))!
    let type = unsafe response.load(as: UInt32.self)
    if type >= GPU.Response.errorBase { failures += 1 }
    for s in slot.syncs {
      guard let c = slot.context.syncs.first(where: { $0.id == s.id }) else { continue }
      // (The client raises it too, so by the difference.)
      if let step = GPU.counterStep(to: s.value, from: c.counter.counter.read()) { try? c.counter.counter.add(step) }
    }
  }

  /// Opens a context on `capset`.
  func openContext(capset: UInt32) throws(GPUDeviceIPC.GPUError) -> ContextState {
    guard has3D, capsets.contains(where: { $0.id == capset }) else { throw .notFound }
    let context = ContextState(id: nextContext, capset: capset)
    nextContext += 1
    try command3D(GPU.contextCreate(context.id, capset: capset, name: Array("todhchai".utf8)))
    contexts += 1
    return context
  }

  /// Its blobs released, then it.
  func closeContext(_ c: ContextState) {
    for b in c.blobs { releaseBlob(c, b.resource) }
    try? command3D(GPU.contextDestroy(c.id))
    contexts -= 1
  }

  func releaseBlob(_ c: ContextState, _ resource: UInt32) {
    guard let i = c.blobs.firstIndex(where: { $0.resource == resource }) else { return }
    let b = c.blobs.remove(at: i)
    if let p = b.place { unmapBlob(c, resource, p) }
    try? command3D(GPU.contextDetach(c.id, resource: resource))
    try? command3D(GPU.unref(id: resource))
  }

  /// The blob at `p` unmapped by the host, and its place given back. Its chunk goes with its last blob: the client's mapping first, since
  /// what the host puts there next is another's.
  func unmapBlob(_ c: ContextState, _ resource: UInt32, _ p: BlobChunks.Place) {
    let gone = c.chunks.remove(p)
    if let gone, let i = c.windows.firstIndex(where: { $0.chunk == gone.id }) {
      try? Lease.destroy(c.windows[i].window)
      c.windows.remove(at: i)
    }
    try? command3D(GPU.unmapBlob(c.id, resource: resource))
    if let gone { visible.give(gone.offset, gone.size) }
  }

  /// The blob placed for a chunk cached as `cache` and mapped there by the host: its place, or nil where the host caches it another way
  /// (`chunks.last` then) and it is unmapped again.
  func mapBlob(_ c: ContextState, _ resource: UInt32, size: UInt64, cache: UInt32?) throws(GPUDeviceIPC.GPUError)
    -> BlobChunks.Place?
  {
    guard let p = c.chunks.place(size, cache: cache, region: &visible) else { throw .noMemory }
    guard let r = try? send(GPU.mapBlob(c.id, resource: resource, offset: c.chunks.regionOffset(p)), response: GPU.mapInfoSize),
      let said = GPU.mapInfo(r)
    else {
      if let gone = c.chunks.remove(p) { visible.give(gone.offset, gone.size) }
      failures += 1
      throw .unavailable
    }
    if c.chunks.settle(p, cache: said) { return p }
    unmapBlob(c, resource, p)
    return nil
  }

  func command3D(_ bytes: [UInt8]) throws(GPUDeviceIPC.GPUError) {
    guard let r = try? send(bytes, response: GPU.headerSize), GPU.responseType(r) == GPU.Response.okNoData else {
      failures += 1
      throw .unavailable
    }
  }
}

/// The class's Device: the capsets, and contexts on them.
struct GPUDeviceSession: GPUDeviceIPC.DeviceHandler {
  let gpu: GPUDevice

  func capsets() -> [UInt32] { gpu.capsets.map { $0.id } }

  func open(capset: UInt32) throws(GPUDeviceIPC.GPUError) -> Handle {
    guard let dispatcher = gpu.dispatcher else { throw .noMemory }
    let session = ContextSession(gpu: gpu, context: try gpu.openContext(capset: capset))
    guard let ends = try? dispatcher.pair(),
      (try? dispatcher.add(GPUDeviceIPC.ContextServer(channel: ends.b, impl: session))) != nil
    else { throw .noMemory }
    return ends.a
  }
}

/// One client's context; closing its channel closes the context.
final class ContextSession: GPUDeviceIPC.ContextHandler {
  let gpu: GPUDevice
  let context: ContextState

  init(gpu: GPUDevice, context: ContextState) {
    self.gpu = gpu
    self.context = context
  }

  deinit { gpu.closeContext(context) }

  func capset() -> [UInt8] { gpu.capsets.first { $0.id == context.capset }?.bytes ?? [] }

  func createBlob(id: UInt64, size: UInt64, flags: UInt32) throws(GPUDeviceIPC.GPUError) -> UInt32 {
    guard size > 0, size <= 1 << 32 else { throw .invalid }
    let resource = gpu.nextID
    gpu.nextID += 1
    try gpu.command3D(GPU.createBlob(context.id, resource: resource, flags: flags, blobID: id, size: size))
    try? gpu.command3D(GPU.contextAttach(context.id, resource: resource))  // the host may have attached it already
    context.blobs.append((resource, size, nil))
    gpu.blobs += 1
    return resource
  }

  func map(resource: UInt32) throws(GPUDeviceIPC.GPUError) -> GPUDeviceIPC.BlobPlace {
    guard let i = context.blobs.firstIndex(where: { $0.resource == resource }), context.blobs[i].place == nil,
      let region = gpu.region
    else { throw .invalid }
    let size = context.blobs[i].size
    // In a chunk cached as the last blob was, and if the host caches this one another way, in one that is cached so.
    var place = try gpu.mapBlob(context, resource, size: size, cache: context.chunks.last)
    if place == nil { place = try gpu.mapBlob(context, resource, size: size, cache: context.chunks.last) }
    guard let p = place, let chunk = context.chunks.chunk(p.chunk) else { throw .unavailable }
    var theirs: Handle?
    if !context.windows.contains(where: { $0.chunk == p.chunk }) {
      let type: WindowType = chunk.cache == GPU.MapCache.cached ? .cached : chunk.cache == GPU.MapCache.writeCombined ? .writeCombine : .device
      guard let part = try? Windows.divide(gpu.bar, offset: region.offset + chunk.offset, length: chunk.size, type: type) else {
        gpu.unmapBlob(context, resource, p)
        throw .noMemory
      }
      let given = try? part.duplicate(.grant | .inspect | .mapRead | .mapWrite)
      context.windows.append(ChunkWindow(chunk: p.chunk, window: part))
      guard let given else {
        gpu.unmapBlob(context, resource, p)
        throw .noMemory
      }
      theirs = consume given
    }
    context.blobs[i].place = p
    return GPUDeviceIPC.BlobPlace(chunk: p.chunk, offset: p.offset, size: chunk.size, window: theirs)
  }

  func release(resource: UInt32) {
    gpu.releaseBlob(context, resource)
  }

  // (A context's syncs are read by fences answered on the interrupt's
  // thread: under the device's lock.)
  func addSync(page: consuming Handle, signal: consuming Handle) throws(GPUDeviceIPC.GPUError) -> UInt32 {
    guard let counter = try? Counter(memory: page, signal: signal) else { throw .invalid }
    let sync = SyncCounter(counter)
    return gpu.lock.withLock {
      let id = context.nextSync
      context.nextSync += 1
      context.syncs.append((id, sync))
      return id
    }
  }

  func removeSync(id: UInt32) {
    // (Its page is unmapped after the lock.)
    _ = gpu.lock.withLock { () -> SyncCounter? in
      guard let i = context.syncs.firstIndex(where: { $0.id == id }) else { return nil }
      return context.syncs.remove(at: i).counter
    }
  }

  func submit(timeline: UInt32, stream: [UInt8], syncs: [GPUDeviceIPC.SyncValue]) throws(GPUDeviceIPC.GPUError) {
    guard timeline < 64, stream.count % 4 == 0 else { throw .invalid }
    if !stream.isEmpty { try gpu.command3D(GPU.submit3D(context.id, stream: stream)) }
    if !syncs.isEmpty { try gpu.fence(context, timeline: timeline, syncs: syncs) }
    gpu.submits += 1
  }
}
