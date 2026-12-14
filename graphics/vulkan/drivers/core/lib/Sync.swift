// SPDX-License-Identifier: BSD-3-Clause

// Fences, semaphores and submission (D174 step 5, part 3). The device has one timeline, and every fence and
// semaphore is a value on it:
//  - a submission waits for the greatest device value among its waits and signals the next;
//  - a fence is the device value of the submission that signalled it;
//  - a binary semaphore is the device value that signalled it (0: not signalled);
//  - a timeline semaphore keeps the device value each of its values was signalled at, and a host signal is
//    reached at once.
// A wait for a value nothing has been submitted to signal can't be given to the core, which only waits for
// values it has signalled: such a submission fails (VK_ERROR_FEATURE_NOT_PRESENT). A host wait for one looks
// again until it is signalled or the timeout passes.

#if os(macOS)
  import Darwin
#elseif os(Linux)
  import Glibc
#else
  import Sys
#endif
import GPUCore
import TDVulkan

final class FenceObject: CoreObject {
  var signaled: Bool
  /// The device value of the submission that signals it (0: none yet).
  var value: UInt64 = 0
  init(signaled: Bool) { self.signaled = signaled }

  func done(_ completed: UInt64) -> Bool { signaled || (value != 0 && completed >= value) }
}

/// A semaphore: any thread may signal, wait for or read it, so its values are under its own lock.
final class SemaphoreObject: CoreObject {
  let timeline: Bool
  private let gate = DeviceGate()
  /// Binary: the device value that signalled it, or 0. Timeline: the highest value reached that no point is kept for.
  private(set) var value: UInt64
  /// Timeline: each value a submission signals and the device has not reached, with the device value it is reached at, in
  /// increasing order.
  private(set) var points: [(semaphore: UInt64, device: UInt64)] = []

  init(timeline: Bool, initial: UInt64) {
    self.timeline = timeline
    value = initial
  }

  /// The points the timeline has passed become the value (called under the lock).
  private func prune(_ completed: UInt64) {
    var n = 0
    while n < points.count && points[n].device <= completed {
      value = max(value, points[n].semaphore)
      n += 1
    }
    points.removeFirst(n)
  }

  /// The device value after which the semaphore has reached `v`: 0 if it already has, nil if no submission signals it.
  func deviceValue(reaching v: UInt64) -> UInt64? {
    gate.run {
      if v <= value { return 0 }
      for p in points where p.semaphore >= v { return p.device }
      return nil
    }
  }

  /// The timeline semaphore's value now.
  func counter(_ completed: UInt64) -> UInt64 {
    gate.run {
      prune(completed)
      return value
    }
  }

  func hostSignal(_ v: UInt64) { gate.run { value = max(value, v) } }

  /// A submission signals `v` at the device value `signal`.
  func submitted(_ v: UInt64, at signal: UInt64, completed: UInt64) {
    gate.run {
      if timeline {
        points.append((v, signal))
        prune(completed)
      } else {
        value = signal
      }
    }
  }

  /// A binary semaphore's signal, and taking it.
  func signal(_ deviceValue: UInt64) { gate.run { value = deviceValue } }
  var signalledAt: UInt64 { gate.run { value } }
  func consume() { gate.run { value = 0 } }
}

func core_vkCreateFence(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkFenceCreateInfo>?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                        _ pFence: UnsafeMutablePointer<VkFence?>?) -> VkResult
{
  guard let info = unsafe pCreateInfo, let out = unsafe pFence else { return VK_ERROR_INITIALIZATION_FAILED }
  unsafe out.pointee = Handle.make(FenceObject(signaled: unsafe info.pointee.flags & VK_FENCE_CREATE_SIGNALED_BIT.rawValue != 0))
  return VK_SUCCESS
}

func core_vkDestroyFence(_ device: VkDevice?, _ fence: VkFence?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  unsafe Handle.destroy(fence)
}

func core_vkResetFences(_ device: VkDevice?, _ fenceCount: UInt32, _ pFences: UnsafePointer<VkFence?>?) -> VkResult {
  for i in 0..<Int(fenceCount) {
    if let f = unsafe Handle.get(pFences![i], FenceObject.self) {
      f.signaled = false
      f.value = 0
    }
  }
  return VK_SUCCESS
}

func core_vkGetFenceStatus(_ device: VkDevice?, _ fence: VkFence?) -> VkResult {
  guard let d = unsafe Handle.get(device, DeviceObject.self), let f = unsafe Handle.get(fence, FenceObject.self) else { return VK_ERROR_DEVICE_LOST }
  d.retire()
  return f.done(d.gpu.completed) ? VK_SUCCESS : VK_NOT_READY
}

/// Nanoseconds of a monotonic clock, and a pause of `nanoseconds`.
func monotonicNanoseconds() -> UInt64 {
  #if os(macOS) || os(Linux)
    var t = timespec()
    unsafe clock_gettime(CLOCK_MONOTONIC, &t)
    return UInt64(t.tv_sec) &* 1_000_000_000 &+ UInt64(t.tv_nsec)
  #else
    return UInt64(Clock.monotonic())
  #endif
}

private func pause(_ nanoseconds: UInt64) {
  #if os(macOS) || os(Linux)
    var t = timespec(tv_sec: 0, tv_nsec: Int(nanoseconds))
    unsafe nanosleep(&t, nil)
  #else
    sleep(until: Clock.monotonic() + Int64(nanoseconds))
  #endif
}

/// Waits until the device reaches the values `needed` gives (all of them, or the first of any), within `timeout`: a timeout of 0
/// only looks. While a value waited for is one nothing signals yet (nil), another thread may signal or submit it, so they are
/// asked for again until the timeout. Once every value is known the core's wait takes over, which takes no time limit.
func waitForValues(_ d: DeviceObject, _ needed: () -> [UInt64?], all: Bool, timeout: UInt64) -> VkResult {
  let start = timeout == 0 ? 0 : monotonicNanoseconds()
  var nap: UInt64 = 20_000
  while true {
    let values = needed()
    let done = d.gpu.completed
    var top: UInt64 = 0
    var first: UInt64?
    var unknown = false
    var reached = false
    for n in values {
      guard let n else {
        unknown = true
        continue
      }
      top = max(top, n)
      first = min(first ?? n, n)
      if n <= done { reached = true }
    }
    if all ? !unknown && top <= done : reached { return VK_SUCCESS }
    if timeout == 0 { return VK_TIMEOUT }
    if !unknown {
      do throws(GPUError) { try d.gpu.wait(all ? top : first ?? 0) } catch { return vkResult(error) }
      d.retire()
      return VK_SUCCESS
    }
    if monotonicNanoseconds() &- start >= timeout { return VK_TIMEOUT }
    pause(nap)
    nap = min(nap * 2, 1_000_000)
  }
}

func core_vkWaitForFences(_ device: VkDevice?, _ fenceCount: UInt32, _ pFences: UnsafePointer<VkFence?>?, _ waitAll: VkBool32,
                          _ timeout: UInt64) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self) else { return VK_ERROR_DEVICE_LOST }
  var fences: [FenceObject] = []
  for i in 0..<Int(fenceCount) {
    guard let f = unsafe Handle.get(pFences![i], FenceObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
    fences.append(f)
  }
  // A signalled fence is reached already; one no submission signals is not known to be.
  return waitForValues(d, { fences.map { f -> UInt64? in f.signaled ? 0 : (f.value == 0 ? nil : f.value) } }, all: waitAll != 0, timeout: timeout)
}

func core_vkCreateSemaphore(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkSemaphoreCreateInfo>?,
                            _ pAllocator: UnsafePointer<VkAllocationCallbacks>?, _ pSemaphore: UnsafeMutablePointer<VkSemaphore?>?) -> VkResult
{
  guard let info = unsafe pCreateInfo, let out = unsafe pSemaphore else { return VK_ERROR_INITIALIZATION_FAILED }
  var timeline = false
  var initial: UInt64 = 0
  if let t = unsafe findStructure(info.pointee.pNext, VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO) {
    let c = unsafe t.load(as: VkSemaphoreTypeCreateInfo.self)
    timeline = unsafe c.semaphoreType == VK_SEMAPHORE_TYPE_TIMELINE
    initial = unsafe c.initialValue
  }
  unsafe out.pointee = Handle.make(SemaphoreObject(timeline: timeline, initial: timeline ? initial : 0))
  return VK_SUCCESS
}

func core_vkDestroySemaphore(_ device: VkDevice?, _ semaphore: VkSemaphore?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  unsafe Handle.destroy(semaphore)
}

func core_vkGetSemaphoreCounterValue(_ device: VkDevice?, _ semaphore: VkSemaphore?, _ pValue: UnsafeMutablePointer<UInt64>?) -> VkResult {
  guard let d = unsafe Handle.get(device, DeviceObject.self), let s = unsafe Handle.get(semaphore, SemaphoreObject.self), s.timeline else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  unsafe pValue?.pointee = s.counter(d.gpu.completed)
  return VK_SUCCESS
}

func core_vkSignalSemaphore(_ device: VkDevice?, _ pSignalInfo: UnsafePointer<VkSemaphoreSignalInfo>?) -> VkResult {
  guard let i = unsafe pSignalInfo, let s = unsafe Handle.get(i.pointee.semaphore, SemaphoreObject.self), s.timeline else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  s.hostSignal(unsafe i.pointee.value)
  return VK_SUCCESS
}

func core_vkWaitSemaphores(_ device: VkDevice?, _ pWaitInfo: UnsafePointer<VkSemaphoreWaitInfo>?, _ timeout: UInt64) -> VkResult {
  guard let d = unsafe Handle.get(device, DeviceObject.self), let info = unsafe pWaitInfo else { return VK_ERROR_DEVICE_LOST }
  var waits: [SubmitSemaphore] = []
  for i in 0..<Int(unsafe info.pointee.semaphoreCount) {
    guard let s = unsafe Handle.get(info.pointee.pSemaphores[i], SemaphoreObject.self), s.timeline else {
      return VK_ERROR_INITIALIZATION_FAILED
    }
    waits.append(SubmitSemaphore(semaphore: s, value: unsafe info.pointee.pValues[i]))
  }
  let any = unsafe info.pointee.flags & VK_SEMAPHORE_WAIT_ANY_BIT.rawValue != 0
  return waitForValues(d, { waits.map { $0.semaphore.deviceValue(reaching: $0.value) } }, all: !any, timeout: timeout)
}

// MARK: Submission

struct SubmitSemaphore {
  var semaphore: SemaphoreObject
  var value: UInt64
}

/// The device value a batch waits for: the greatest its semaphores need, nil where one waits for a value nothing signals. A
/// binary semaphore is taken (`batchTake`) once the submission is.
func batchWait(_ waits: [SubmitSemaphore]) -> UInt64? {
  var wait: UInt64 = 0
  for w in waits {
    if w.semaphore.timeline {
      guard let v = w.semaphore.deviceValue(reaching: w.value) else {
        say("unsupported: a wait for a semaphore value no submission signals")
        return nil
      }
      wait = max(wait, v)
    } else {
      wait = max(wait, w.semaphore.signalledAt)
    }
  }
  return wait
}

/// Takes the signals of the binary semaphores a submitted batch waited for.
func batchTake(_ waits: [SubmitSemaphore]) {
  for w in waits where !w.semaphore.timeline { w.semaphore.consume() }
}

/// A batch's semaphores signalled at the device value `signal`.
func batchSignal(_ signals: [SubmitSemaphore], _ signal: UInt64, completed: UInt64) {
  for s in signals { s.semaphore.submitted(s.value, at: signal, completed: completed) }
}

/// One batch: it waits, runs the command buffers' lists in order, and signals.
func submitBatch(_ q: QueueObject, waits: [SubmitSemaphore], buffers: [CommandBufferObject], signals: [SubmitSemaphore]) -> (VkResult, UInt64) {
  let d = q.device
  guard let wait = batchWait(waits) else { return (VK_ERROR_FEATURE_NOT_PRESENT, 0) }
  var list = GPUCommandList()
  for b in buffers { list.append(contentsOf: b.list) }
  let signal: UInt64
  do throws(GPUError) {
    signal = try d.submitNext { (v) throws(GPUError) in try d.gpu.graphicsQueue.submit(list, wait: wait, signal: v) }
  } catch { return (vkResult(error), 0) }
  batchTake(waits)
  var inFlight: [CommandBufferObject] = []
  for b in buffers {
    b.pendingValue = signal
    inFlight.append(b)
    // The secondary buffers it executed are in flight with it, and its events are as it left them.
    for s in b.executed {
      s.pendingValue = signal
      inFlight.append(s)
    }
    for w in b.eventWrites { w.event.isSet = w.set }
    for op in b.queryOps {
      switch op {
      case .reset(let pool, let first, let count): pool.mark(first: first, count: count, false)
      case .written(let pool, let index): pool.mark(first: index, count: 1, true)
      }
    }
  }
  d.noteSubmitted(signal, inFlight)
  batchSignal(signals, signal, completed: d.gpu.completed)
  d.retire()
  return (VK_SUCCESS, signal)
}

// MARK: Sparse binding

/// The semaphores of a submission's or a bind's arrays, with the values a VkTimelineSemaphoreSubmitInfo gives them.
func semaphores(_ count: UInt32, _ list: UnsafePointer<VkSemaphore?>?, _ values: UnsafePointer<UInt64>?) -> [SubmitSemaphore]? {
  var out: [SubmitSemaphore] = []
  for k in 0..<Int(count) {
    guard let sem = unsafe Handle.get(list![k], SemaphoreObject.self) else { return nil }
    out.append(SubmitSemaphore(semaphore: sem, value: unsafe values.map { unsafe $0[k] } ?? 0))
  }
  return out
}

/// The core's memory a sparse bind names: nil for VK_NULL_HANDLE (a range bound to nothing).
func boundMemory(_ m: VkDeviceMemory?) -> GPUMemory? {
  unsafe Handle.get(m, MemoryObject.self)?.gpu
}

/// The core's binds for one VkBindSparseInfo, or nil where it names a buffer or image that isn't sparse.
func sparseBindings(_ info: VkBindSparseInfo) -> SparseBindings? {
  var b = SparseBindings()
  for i in 0..<Int(unsafe info.bufferBindCount) {
    let bb = unsafe info.pBufferBinds[i]
    guard let buffer = unsafe Handle.get(bb.buffer, BufferObject.self), let sparse = buffer.sparse else { return nil }
    for k in 0..<Int(unsafe bb.bindCount) {
      let m = unsafe bb.pBinds[k]
      unsafe b.buffers.append(SparseBufferBind(buffer: sparse, offset: Int(m.resourceOffset), size: Int(m.size), memory: unsafe boundMemory(m.memory),
                                        memoryOffset: Int(m.memoryOffset)))
    }
  }
  for i in 0..<Int(unsafe info.imageOpaqueBindCount) {
    let ob = unsafe info.pImageOpaqueBinds[i]
    guard let image = unsafe Handle.get(ob.image, ImageObject.self) else { return nil }
    for k in 0..<Int(unsafe ob.bindCount) {
      let m = unsafe ob.pBinds[k]
      unsafe b.opaque.append(SparseImageOpaqueBind(image: image.image, offset: Int(m.resourceOffset), size: Int(m.size),
                                            memory: unsafe boundMemory(m.memory), memoryOffset: Int(m.memoryOffset),
                                            metadata: m.flags & VK_SPARSE_MEMORY_BIND_METADATA_BIT.rawValue != 0))
    }
  }
  for i in 0..<Int(unsafe info.imageBindCount) {
    let ib = unsafe info.pImageBinds[i]
    guard let image = unsafe Handle.get(ib.image, ImageObject.self) else { return nil }
    for k in 0..<Int(unsafe ib.bindCount) {
      let m = unsafe ib.pBinds[k]
      var aspects = ImageAspects(rawValue: 0)
      if unsafe m.subresource.aspectMask & VK_IMAGE_ASPECT_COLOR_BIT.rawValue != 0 { aspects = aspects | .color }
      if unsafe m.subresource.aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT.rawValue != 0 { aspects = aspects | .depth }
      if unsafe m.subresource.aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT.rawValue != 0 { aspects = aspects | .stencil }
      unsafe b.images.append(SparseImageBind(image: image.image, aspects: aspects, mip: m.subresource.mipLevel, layer: m.subresource.arrayLayer,
                                      offset: Offset3D(x: m.offset.x, y: m.offset.y, z: m.offset.z),
                                      extent: Extent3D(width: m.extent.width, height: m.extent.height, depth: m.extent.depth),
                                      memory: unsafe boundMemory(m.memory), memoryOffset: Int(m.memoryOffset)))
    }
  }
  return b
}

/// Each VkBindSparseInfo is a batch of the core's queue: it waits for its semaphores, binds in order with the submissions,
/// and signals the next device value.
func core_vkQueueBindSparse(_ queue: VkQueue?, _ bindInfoCount: UInt32, _ pBindInfo: UnsafePointer<VkBindSparseInfo>?, _ fence: VkFence?) -> VkResult {
  guard let q = unsafe Handle.get(queue, QueueObject.self) else { return VK_ERROR_DEVICE_LOST }
  let d = q.device
  var last: UInt64 = 0
  for i in 0..<Int(bindInfoCount) {
    let info = unsafe pBindInfo![i]
    var waitValues: UnsafePointer<UInt64>?
    var signalValues: UnsafePointer<UInt64>?
    if let t = unsafe findStructure(info.pNext, VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO) {
      let ti = unsafe t.load(as: VkTimelineSemaphoreSubmitInfo.self)
      unsafe waitValues = ti.pWaitSemaphoreValues
      unsafe signalValues = ti.pSignalSemaphoreValues
    }
    guard let waits = unsafe semaphores(info.waitSemaphoreCount, info.pWaitSemaphores, waitValues),
      let signals = unsafe semaphores(info.signalSemaphoreCount, info.pSignalSemaphores, signalValues)
    else { return VK_ERROR_INITIALIZATION_FAILED }
    guard let bindings = unsafe sparseBindings(info) else {
      say("invalid: a sparse bind of a buffer or image that isn't sparse")
      return VK_ERROR_INITIALIZATION_FAILED
    }
    guard let wait = batchWait(waits) else { return VK_ERROR_FEATURE_NOT_PRESENT }
    let signal: UInt64
    do throws(GPUError) {
      signal = try d.submitNext { (v) throws(GPUError) in try d.gpu.graphicsQueue.bindSparse(bindings, wait: wait, signal: v) }
    } catch { return vkResult(error) }
    batchTake(waits)
    batchSignal(signals, signal, completed: d.gpu.completed)
    d.retire()
    last = signal
  }
  return unsafe finishSubmit(q, fence, last)
}

func core_vkQueueSubmit(_ queue: VkQueue?, _ submitCount: UInt32, _ pSubmits: UnsafePointer<VkSubmitInfo>?, _ fence: VkFence?) -> VkResult {
  guard let q = unsafe Handle.get(queue, QueueObject.self) else { return VK_ERROR_DEVICE_LOST }
  var last: UInt64 = 0
  for i in 0..<Int(submitCount) {
    let s = unsafe pSubmits![i]
    // A timeline semaphore's values come with the submission.
    var waitValues: UnsafePointer<UInt64>?
    var signalValues: UnsafePointer<UInt64>?
    if let t = unsafe findStructure(s.pNext, VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO) {
      let ti = unsafe t.load(as: VkTimelineSemaphoreSubmitInfo.self)
      unsafe waitValues = ti.pWaitSemaphoreValues
      unsafe signalValues = ti.pSignalSemaphoreValues
    }
    var waits: [SubmitSemaphore] = []
    for k in 0..<Int(unsafe s.waitSemaphoreCount) {
      guard let sem = unsafe Handle.get(s.pWaitSemaphores[k], SemaphoreObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
      waits.append(SubmitSemaphore(semaphore: sem, value: unsafe waitValues.map { unsafe $0[k] } ?? 0))
    }
    var signals: [SubmitSemaphore] = []
    for k in 0..<Int(unsafe s.signalSemaphoreCount) {
      guard let sem = unsafe Handle.get(s.pSignalSemaphores[k], SemaphoreObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
      signals.append(SubmitSemaphore(semaphore: sem, value: unsafe signalValues.map { unsafe $0[k] } ?? 0))
    }
    var buffers: [CommandBufferObject] = []
    for k in 0..<Int(unsafe s.commandBufferCount) {
      guard let b = unsafe Handle.get(s.pCommandBuffers[k], CommandBufferObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
      buffers.append(b)
    }
    let (r, v) = submitBatch(q, waits: waits, buffers: buffers, signals: signals)
    if r != VK_SUCCESS { return r }
    last = v
  }
  return unsafe finishSubmit(q, fence, last)
}

func core_vkQueueSubmit2(_ queue: VkQueue?, _ submitCount: UInt32, _ pSubmits: UnsafePointer<VkSubmitInfo2>?, _ fence: VkFence?) -> VkResult {
  guard let q = unsafe Handle.get(queue, QueueObject.self) else { return VK_ERROR_DEVICE_LOST }
  var last: UInt64 = 0
  for i in 0..<Int(submitCount) {
    let s = unsafe pSubmits![i]
    var waits: [SubmitSemaphore] = []
    for k in 0..<Int(unsafe s.waitSemaphoreInfoCount) {
      let w = unsafe s.pWaitSemaphoreInfos[k]
      guard let sem = unsafe Handle.get(w.semaphore, SemaphoreObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
      waits.append(SubmitSemaphore(semaphore: sem, value: unsafe w.value))
    }
    var signals: [SubmitSemaphore] = []
    for k in 0..<Int(unsafe s.signalSemaphoreInfoCount) {
      let w = unsafe s.pSignalSemaphoreInfos[k]
      guard let sem = unsafe Handle.get(w.semaphore, SemaphoreObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
      signals.append(SubmitSemaphore(semaphore: sem, value: unsafe w.value))
    }
    var buffers: [CommandBufferObject] = []
    for k in 0..<Int(unsafe s.commandBufferInfoCount) {
      guard let b = unsafe Handle.get(s.pCommandBufferInfos[k].commandBuffer, CommandBufferObject.self) else {
        return VK_ERROR_INITIALIZATION_FAILED
      }
      buffers.append(b)
    }
    let (r, v) = submitBatch(q, waits: waits, buffers: buffers, signals: signals)
    if r != VK_SUCCESS { return r }
    last = v
  }
  return unsafe finishSubmit(q, fence, last)
}

/// The fence of a submission is the value of its last batch; a fence with no batch is signalled by an empty one.
func finishSubmit(_ q: QueueObject, _ fence: VkFence?, _ last: UInt64) -> VkResult {
  guard let f = unsafe Handle.get(fence, FenceObject.self) else { return VK_SUCCESS }
  var value = last
  if value == 0 {
    let (r, v) = submitBatch(q, waits: [], buffers: [], signals: [])
    if r != VK_SUCCESS { return r }
    value = v
  }
  f.signaled = false
  f.value = value
  return VK_SUCCESS
}
