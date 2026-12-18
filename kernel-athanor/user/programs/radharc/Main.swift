// [BM] Radharc on Athanor: the compositor. Paints the desk on the boot framebuffer (a window of the root lease) and serves its tree.
import IPC
import Node
import Radharc
import Sys

/// The latch thread: at the vblank after each change.
func runLatch(_ state: State) {
  var seen: Int64 = 0
  var latched: Int64 = 0
  while true {
    let now = Clock.monotonic()
    let due = state.lock.withLock { () -> Int64? in
      state.tick(now)
      return state.due(at: state.clock.at(state.clock.after(now) + 1))
    }
    if due != 0 {
      _ = try? state.work.wait(until: seen + 1, deadline: due ?? 0)
      seen = state.work.read()
      let again = state.lock.withLock { () -> Int64? in
        let woke = Clock.monotonic()
        state.tick(woke)
        return state.due(at: woke + state.period)
      }
      if again != 0 { continue }
    } else {
      seen = state.work.read()
    }
    let vblank = state.lock.withLock { () -> Int64 in
      var n = max(state.clock.after(Clock.monotonic() + state.latchLead), latched + 1)
      if Clock.monotonic() > state.clock.at(n) - state.latchLead { n += 1 }
      latched = n
      return state.clock.at(n)
    }
    sleep(until: vblank - state.latchLead)
    let woke = Clock.monotonic()
    state.lock.withLock { state.latch(vblank: vblank, now: woke) }
  }
}

func radharcMain(_ started: inout Started) throws(Status) {
  let lease = try Lease.root()
  let fb = try Lease.framebuffer(lease)
  let base = fb.base & ~4095
  let length = ((fb.base + fb.stride * fb.height * 4 + 4095) & ~4095) - base
  let window = try Lease.window(lease, base: base, length: length)
  let at = try Windows.map(window, length: length) + (fb.base - base)
  let out = unsafe FramebufferOut(UnsafeMutableRawPointer(bitPattern: UInt(at))!, stride: Int(fb.stride), swap: fb.bgr)
  let state = State(width: Int(fb.width), height: Int(fb.height), framebuffer: out, work: try Counter.create())
  state.lock.withLock {
    state.refreshOutputs()
    state.clock.mode(refresh: 0, now: Clock.monotonic())
  }
  _ = try Thread.spawn { runLatch(state) }
  state.lock.withLock { state.wake() }
  // The first frame: the desk's colour shows at the corner.
  var tries = 0
  while state.lock.withLock({ state.latches }) == 0 {
    sleep(until: Clock.monotonic() + 5_000_000)
    tries += 1
    if tries > 2000 { Process.fail("no first frame") }
  }
  let pixel = state.lock.withLock { state.framebuffer.shown(x: 4, y: 4) } ?? 0
  Log.write("athanor: radharc: painted \(String(pixel, radix: 16)) on \(fb.width)x\(fb.height)\n")
  if started.args.count > 1, started.args[1] == "once" { Process.exit(pixel == 0 ? 3 : 0) }
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do {
    var started = try Startup.run(at: startup)
    try radharcMain(&started)
  } catch { Process.exit(0xe000 | UInt64(error.rawValue)) }
  Process.exit(0)
}
