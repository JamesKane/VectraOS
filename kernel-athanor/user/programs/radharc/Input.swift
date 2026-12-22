// [BM] Radharc's input: kbdfs's keys (/dev/kbd) and the mouse service's pointer (/dev/mouse), each read by a thread of its own and routed.
import Kbdfs
import Node
import Radharc
import Sys

/// Reads `path` for good on a thread of its own, giving each read's bytes
/// to `body` under the state's lock: /dev/kbd's and /dev/mouse's readers.
func reading(_ ns: Namespace, _ path: String, _ state: State, _ body: @escaping @Sendable ([UInt8]) -> Void) -> Bool {
  guard var file = try? ns.open(path) else { return false }
  let raw = file.takeChannel().release()
  do throws(Status) {
    _ = try Thread.spawn {
      var file = NodeIPC.NodeClient(channel: Handle(raw: raw))
      var backoff = Backoff()
      while true {
        while let bytes = try? file.read(offset: 0, max: 256), !bytes.isEmpty {
          backoff.reset()
          state.lock.withLock { body(bytes) }
        }
        print("radharc: \(path) ended")
        // The service behind it may restart: opened again, after waits that grow while it isn't there.
        while true {
          sleep(until: Clock.monotonic() + backoff.next())
          if var opened = try? ns.open(path) {
            file = NodeIPC.NodeClient(channel: Handle(raw: opened.takeChannel().release()))
            break
          }
        }
        print("radharc: \(path) opened again")
      }
    }.release()
  } catch {
    return false
  }
  return true
}

/// Starts the readers, and tells the mouse service the screen its pointer stays inside; what it found, for `status`.
func startInput(_ state: State, _ kit: KeyboardKit, _ ns: Namespace) -> String {
  let size = state.lock.withLock { (state.scene.width, state.scene.height) }
  _ = ns.writeText("/dev/mousectl", "screen \(size.0) \(size.1)")
  let haveKeys = reading(ns, "/dev/kbd", state) { bytes in
    let events = kit.decoder.withLock { $0.decode(bytes, time: Clock.monotonic()) }
    for e in events {
      // The window that gets the key: none while a prompt or the lock has the keys.
      let target = state.scene.prompts.showing == nil && !state.scene.locked ? state.scene.focused : 0
      route(e, state)
      kit.noted(e, window: target)
    }
    for rune in KeyboardDecoder.typed(bytes) where state.scene.prompts.showing != nil {
      state.prompted(state.scene.promptTyped(rune, now: Clock.monotonic()))
      state.wake()
    }
  }
  let mouse = Locked(MouseDecoder())
  let havePointer = reading(ns, "/dev/mouse", state) { bytes in
    let events = mouse.withLock { $0.decode(bytes) }
    for e in events { route(e, state) }
  }
  if !haveKeys { print("radharc: no /dev/kbd: no keys") }
  if !havePointer { print("radharc: no /dev/mouse: no pointer") }
  return (haveKeys ? "keys /dev/kbd" : "no keys") + ", " + (havePointer ? "pointer /dev/mouse" : "no pointer")
}
