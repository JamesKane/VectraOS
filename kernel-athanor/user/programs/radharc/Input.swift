// [BM] Radharc's input on Athanor: the virtio keyboard and pointers read directly (the PCI function by the root lease), what kbdfs and the
// mouse service did in Croi done here: evdev keys to HID usages, to the keyboard's kbd messages, to `KeyboardDecoder`; pointer reports to
// the cursor, to `MouseDecoder`; each event routed.
import InputDevice
import Kbdfs
import PCI
import Radharc
import Sys
import VirtioInput

/// Starts the input thread; what it found, for `status`.
func startInput(_ state: State, _ kit: KeyboardKit) -> String {
  guard let lease = try? Lease.root() else { Log.write("athanor: radharc: input: no lease\n"); return "no keys, no pointer" }
  let bus: PCIBus
  do { bus = try PCIBus(lease: lease) } catch { Log.write("athanor: radharc: input: pci \(error.rawValue)\n"); return "no keys, no pointer" }
  let hub: InputHub
  do { hub = try InputHub(bus: bus) } catch { Log.write("athanor: radharc: input: hub \(error.rawValue)\n"); return "no keys, no pointer" }
  if hub.devices.isEmpty { Log.write("athanor: radharc: input: no devices\n"); return "no keys, no pointer" }
  var haveKeys = false, havePointer = false
  var ranges: [(x: ClosedRange<Int32>?, y: ClosedRange<Int32>?)] = []
  for d in hub.devices {
    if d.eventTypes.contains(1) && !d.eventTypes.contains(3) && !d.eventTypes.contains(2) { haveKeys = true }
    if d.eventTypes.contains(3) || d.eventTypes.contains(2) { havePointer = true }
    ranges.append((d.xRange, d.yRange))
  }
  let width = state.scene.width, height = state.scene.height
  let summary = (haveKeys ? "keys /dev/kbd" : "no keys") + ", " + (havePointer ? "pointer /dev/mouse" : "no pointer")
  _ = try? Thread.spawn {
    let keyboard = kit.keyboard
    keyboard.kbdOpen = 1
    var pointers = ranges.map { PointerReport(rangeX: $0.x, rangeY: $0.y) }
    let decoder = kit.decoder
    var mouse = MouseDecoder()
    var cx = width / 2, cy = height / 2
    while true {
      guard let batch = try? hub.next() else { sleep(until: Clock.monotonic() + 10_000_000); continue }
      for (who, e) in batch {
        if e.type == InputEvent.key, e.value == 0 || e.value == 1, !PointerReport.isButton(e.code) {
          let usage = KeyboardUsage.of(evdev: e.code)
          if usage != 0 { kit.keyLock.withLock { _ in keyboard.usage(usage, down: e.value == 1) } }
        }
        let records = pointers[who].take(type: e.type, code: e.code, value: e.value)
        if !records.isEmpty {
          // The records, one line each: `a<x> <y> <buttons>` (an absolute device, 0 to 2^31) or `m<dx> <dy> <buttons>`.
          for line in records.split(separator: 0x0A) {
            var numbers: [Int64] = []
            var value: Int64 = 0, negative = false, digits = false
            for b in line.dropFirst() {
              if b >= 0x30 && b <= 0x39 { value = value * 10 + Int64(b - 0x30); digits = true } else if b == 0x2D { negative = true } else {
                if digits { numbers.append(negative ? -value : value) }
                value = 0; negative = false; digits = false
              }
            }
            if digits { numbers.append(negative ? -value : value) }
            guard numbers.count == 3 else { continue }
            if line.first == UInt8(ascii: "a") {
              cx = Int(numbers[0] * Int64(width) >> 31)
              cy = Int(numbers[1] * Int64(height) >> 31)
            } else {
              cx += Int(numbers[0]); cy += Int(numbers[1])
            }
            cx = min(max(cx, 0), width - 1)
            cy = min(max(cy, 0), height - 1)
            let message = Array("m\(cx) \(cy) \(numbers[2]) \(Clock.monotonic() / 1_000_000)".utf8)
            let events = mouse.decode(message)
            state.lock.withLock { for ev in events { route(ev, state) } }
          }
        }
        if e.type == InputEvent.sync, e.code == 0, let bytes = keyboard.takeKbd(256) {
          let events = decoder.withLock { $0.decode(bytes, time: Clock.monotonic()) }
          state.lock.withLock {
            for ev in events {
              // The window that gets the key: none while a prompt or the lock has the keys.
              let target = state.scene.prompts.showing == nil && !state.scene.locked ? state.scene.focused : 0
              route(ev, state)
              kit.noted(ev, window: target)
            }
            for rune in KeyboardDecoder.typed(bytes) where state.scene.prompts.showing != nil {
              state.prompted(state.scene.promptTyped(rune, now: Clock.monotonic()))
              state.wake()
            }
          }
        }
      }
    }
  }
  return summary
}
