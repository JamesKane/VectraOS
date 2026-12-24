// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's budgets of a copy beside another context (gpucore(2), "The Mali backend"): two GPU applications at once.
// A device on a context of its own draws frames in a loop on a thread, one frame, a wait, the next, as a client with a
// window does; the device under test then times what Radharc's frame asks of the GPU, a copy of memory into an image
// (a window's chrome) before a pass that draws. Each is the median of many round trips from the call to `submit` to the
// wait's return, alone and then with the other's frames running (one every 2 ms, as a window's frames come):
//
//   gpu.mali.copy_800x600_us         an image of 800 x 600 filled from memory, alone
//   gpu.mali.copy_8mib_us            8 MiB of memory copied, alone
//   gpu.mali.beside_copy_800x600_us  the same image, beside the other context's frames: judged (limit 3000)
//   gpu.mali.beside_copy_pass_us     the copy and a pass of one draw in one submission, beside: judged (limit 3500)
//   gpu.mali.beside_pass_us          the pass alone in a submission, beside
//
// A copy moved a unit a thread and took 8.8 ms for the image, alone or beside (17.5 ms for the two chromes of a window of
// Radharc's and a client's): the limits are a third of that and under, and a check the copy is exact (images of 801 x 33,
// 800 x 600 and 3 x 5 filled and read back) comes with them.

import GPUCore
import GPUCoreMali
import Loinnir
import Sys
import Synchronization

/// The other application: a device on its own context drawing until told to stop.
final class BesideLoad: @unchecked Sendable {
  let stop = Atomic<Int>(0)
  let frames = Atomic<Int>(0)
  let device: MaliDevice
  let target: GPUImage
  let pipeline: GPUPipeline
  let quads: GPUMemory
  /// Held by the thread while it runs (Sys has no join: whoever waits for its end takes it).
  let ended = Lock()
  var signalled: UInt64 = 0

  init() throws(GPUError) {
    device = try MaliDevice()
    target = try device.makeImage(ImageDescriptor(format: .rgba8, width: 800, height: 600, usage: .renderTarget | .copySource))
    pipeline = try device.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: LoinnirShaders.triangleVert, fragment: LoinnirShaders.triangleFrag, colorFormats: [.rgba8], blend: .opaque))
    quads = try device.allocate(.upload, bytes: 6 * 32)
    BesideBudgets.quad(quads)
  }

  func start() {
    ended.lock()
    do throws(Status) {
      _ = try Thread.spawn { [self] in
        var list = GPUCommandList()
        list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { l in
          l.draw(pipeline, root: quads.address, vertices: 6)
        }
        while stop.load(ordering: .acquiring) == 0 {
          signalled += 1
          do throws(GPUError) { try device.run(list, signal: signalled) } catch {
            Log.error("loinnir-test: beside: the other context's frame \(signalled): " + BesideBudgets.words(error))
            break
          }
          frames.add(1, ordering: .relaxed)
        }
        ended.unlock()
      }
    } catch {
      ended.unlock()
      Log.error("loinnir-test: FAILED: beside: no thread")
    }
  }

  func finish() {
    stop.store(1, ordering: .releasing)
    ended.lock()
    ended.unlock()
  }
}

final class BesideBudgets {
  /// An error of the GPU's in words.
  static func words(_ error: GPUError) -> String {
    switch error {
    case .unsupported(let why): "unsupported: " + why
    case .invalid(let why): "invalid: " + why
    case .outOfMemory(let what): "out of memory: " + what
    case .failed(let call, let code): "\(call) failed with \(code)"
    case .noDevice(let why): "no device: " + why
    case .noLoader: "no loader"
    case .lost: "the device is lost"
    }
  }
  /// What is being done, for a failure's line.
  var step = "images filled"

  let gpu: MaliDevice
  var signalled: UInt64 = 0
  static let rounds = 11
  /// A frame every so often, as a window is drawn: the group is idle between.
  let pace: Int64 = 2_000_000
  let image: GPUImage
  let chrome: GPUMemory
  let target: GPUImage
  let pipeline: GPUPipeline
  let quads: GPUMemory
  let from: GPUMemory
  let to: GPUMemory
  static let mebibytes = 8
  var failed = 0

  init() throws(GPUError) {
    gpu = try MaliDevice()
    image = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 800, height: 600, usage: .sampled | .copyDestination))
    chrome = try gpu.allocate(.upload, bytes: 800 * 600 * 4)
    target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 800, height: 600, usage: .renderTarget))
    pipeline = try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: LoinnirShaders.triangleVert, fragment: LoinnirShaders.triangleFrag, colorFormats: [.rgba8], blend: .opaque))
    quads = try gpu.allocate(.upload, bytes: 6 * 32)
    BesideBudgets.quad(quads)
    from = try gpu.allocate(.upload, bytes: Self.mebibytes << 20)
    to = try gpu.allocate(.device, bytes: Self.mebibytes << 20)
  }

  /// A quad over the whole target, in triangle.vert's vertices (position at 0, colour at 16; 32 bytes).
  static func quad(_ m: GPUMemory) {
    var k = 0
    for (x, y) in [(Float(-1), Float(-1)), (1, -1), (-1, 1), (1, -1), (1, 1), (-1, 1)] {
      let f = unsafe m.pointer!.advanced(by: k * 32).assumingMemoryBound(to: Float.self)
      unsafe f[0] = x
      unsafe f[1] = y
      unsafe f[2] = 0
      unsafe f[3] = 1
      for i in 0..<4 { unsafe f[4 + i] = 0.5 }
      k += 1
    }
  }

  func pass(_ l: inout GPUCommandList) {
    l.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
      r.draw(pipeline, root: quads.address, vertices: 6)
    }
  }

  /// The median round trip of `list` in microseconds, one every `pace`.
  func measure(_ list: GPUCommandList) throws(GPUError) -> Int64 {
    var t: [Int64] = []
    for _ in 0..<Self.rounds {
      sleep(until: Clock.monotonic() + pace)
      signalled += 1
      let start = Clock.monotonic()
      try gpu.graphicsQueue.submit(list, wait: 0, signal: signalled)
      try gpu.wait(signalled)
      t.append((Clock.monotonic() - start) / 1000)
    }
    t.sort()
    return t[t.count / 2]
  }

  /// Images of 801 x 33, 800 x 600 and 3 x 5 filled from memory with a pattern and read back, word for word.
  func exact() throws(GPUError) {
    for (w, h) in [(801, 33), (800, 600), (3, 5)] {
      let img = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: Int32(w), height: Int32(h), usage: .sampled | .copyDestination | .copySource))
      let src = try gpu.allocate(.upload, bytes: w * h * 4)
      let back = try gpu.allocate(.readback, bytes: w * h * 4)
      let p = unsafe src.pointer!.assumingMemoryBound(to: UInt32.self)
      for i in 0..<(w * h) { unsafe p[i] = UInt32(truncatingIfNeeded: i &* 2654435761) }
      var list = GPUCommandList()
      list.copy(src, to: img)
      list.copy(img, to: back)
      signalled += 1
      try gpu.run(list, signal: signalled)
      let q = unsafe back.pointer!.assumingMemoryBound(to: UInt32.self)
      var bad = 0
      for i in 0..<(w * h) where unsafe q[i] != p[i] { bad += 1 }
      if bad != 0 {
        failed += 1
        Log.error("loinnir-test: FAILED: beside: an image of \(w) x \(h) filled and read back has \(bad) words wrong")
      }
      gpu.destroy(img)
    }
    reportCheck(true, "beside: images filled from memory and read back exactly")
  }

  func judge(_ name: String, _ value: Int64, limit: Int64) {
    print("budget name=\(name) value=\(value) unit=us limit=\(limit)")
    if value > limit {
      failed += 1
      Log.error("loinnir-test: FAILED: beside: \(name) is \(value) us, over its limit of \(limit)")
    }
  }

  func all() -> Int {
    do throws(GPUError) {
      try exact()
      var copy = GPUCommandList(), both = GPUCommandList(), onlyPass = GPUCommandList(), memory = GPUCommandList()
      copy.copy(chrome, to: image)
      both.copy(chrome, to: image)
      pass(&both)
      pass(&onlyPass)
      memory.copy(from, fromOffset: 0, to: to, toOffset: 0, bytes: Self.mebibytes << 20)
      step = "the copies alone"
      let aloneCopy = try measure(copy)
      let aloneMemory = try measure(memory)
      print("budget name=gpu.mali.copy_800x600_us value=\(aloneCopy) unit=us")
      print("budget name=gpu.mali.copy_8mib_us value=\(aloneMemory) unit=us")
      step = "the other context is made"
      let load = try BesideLoad()
      load.start()
      var settle = 0
      while load.frames.load(ordering: .relaxed) < 20 && settle < 2000 {
        sleep(until: Clock.monotonic() + 1_000_000)
        settle += 1
      }
      let before = load.frames.load(ordering: .relaxed)
      step = "a copy beside \(before) frames"
      let besideCopy = try measure(copy)
      step = "a copy and a pass beside"
      let besideBoth = try measure(both)
      step = "a pass beside"
      let besidePass = try measure(onlyPass)
      let ran = load.frames.load(ordering: .relaxed) - before
      load.finish()
      note("loinnir-test: beside: the other context drew \(ran) frames meanwhile")
      print("budget name=gpu.mali.beside_pass_us value=\(besidePass) unit=us")
      judge("gpu.mali.beside_copy_800x600_us", besideCopy, limit: 3000)
      judge("gpu.mali.beside_copy_pass_us", besideBoth, limit: 3500)
    } catch {
      failed += 1
      Log.error("loinnir-test: FAILED: beside: " + step + ": " + Self.words(error))
    }
    return failed
  }
}
