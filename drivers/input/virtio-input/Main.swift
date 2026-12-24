// SPDX-License-Identifier: BSD-3-Clause

// bin/virtio-input (M3k, M4a; V2 item 7d, D83): the driver host for a
// virtio input device (Virtual I/O Device 1.2 §5.8): keyboards, mice,
// tablets. It asks the configuration for the device's name, ids and event
// types, then fills the event queue with 8-byte buffers in memory the
// device reaches through its BTI and, woken by its interrupt (MSI-X where
// devmgr gave one, else INTx with a 50 ms poll), reads each
// virtio_input_event (le16 type, le16 code, le32 value: evdev's codes) and
// posts the buffer again. The device drops what comes while no buffer is
// posted, so the interrupt's thread does no more than that: another writes
// the events on. A keyboard's keys go to kbdfs as HID usages
// (D83): each batch, up to the device's SYN_REPORT, one write to the
// /dev/kbin devmgr mounted for it. A mouse's or tablet's motion, wheel
// and buttons go to the mouse service the same way, each batch's
// records (PointerReport) one write to /dev/mousein.
// Its tree: `status`.

import DriverHost
import IPC
import InputDevice
import Node
import Sys
import Virtio

/// What the event thread counts, for the status.
final class Counts: @unchecked Sendable {
  let lock = Lock()
  var events = 0
  var keys = 0
  var batches = 0
  var reports = 0
  var reportsRefused = 0
  var interrupts = 0
  var polls = 0
  var refused = 0
}

/// The events read from the device and not yet written on, from the
/// interrupt's thread to the one that writes them.
final class Pending: @unchecked Sendable {
  let events = Locked<[InputEvent]>([])
  let bell: Handle

  init() throws(Status) { bell = try Signal.create() }

  func add(_ more: [InputEvent]) {
    guard !more.isEmpty else { return }
    events.withLock { $0 += more }
    try? Signal.raise(bell, 1)
  }

  /// The events that have come, waiting until some have.
  func take() -> [InputEvent] {
    while true {
      let got = events.withLock { e -> [InputEvent] in
        defer { e = [] }
        return e
      }
      if !got.isEmpty { return got }
      _ = try? Signal.wait(bell, mask: 1)
    }
  }
}

/// Where the events go, and what of them is still gathered: the writing
/// thread's alone.
final class Sink: @unchecked Sendable {
  let hasKbin: Bool, hasMousein: Bool
  var kbin: NodeIPC.NodeClient
  var mousein: NodeIPC.NodeClient
  var batch: [UInt8] = []
  var pointer: PointerReport

  /// Raw handles, now this one's; 0 for none.
  init(kbin: UInt64, mousein: UInt64, pointer: PointerReport) {
    hasKbin = kbin != 0
    hasMousein = mousein != 0
    self.kbin = NodeIPC.NodeClient(channel: Handle(raw: kbin))
    self.mousein = NodeIPC.NodeClient(channel: Handle(raw: mousein))
    self.pointer = pointer
  }

  func take(_ event: InputEvent, _ counts: Counts) {
    let (type, code, value) = (event.type, event.code, event.value)
    counts.lock.withLock { counts.events += 1 }
    // EV_KEY pressed (1) or released (0); a held key's repeats (2)
    // aren't presses.
    if type == 1, value == 0 || value == 1, !PointerReport.isButton(code) {
      let usage = KeyboardUsage.of(evdev: code)
      if usage != 0 { batch += KeyboardUsage.record(usage, down: value == 1) }
    }
    // A pointer's: its records at the SYN_REPORT, one write.
    if hasMousein {
      let records = pointer.take(type: type, code: code, value: value)
      if !records.isEmpty {
        let wrote = (try? mousein.write(offset: 0, records)) != nil
        counts.lock.withLock { if wrote { counts.reports += 1 } else { counts.reportsRefused += 1 } }
      }
    }
    // SYN_REPORT ends the batch: one write.
    if type == 0, code == 0, !batch.isEmpty {
      let n = batch.count / 2
      let wrote = hasKbin && (try? kbin.write(offset: 0, batch)) != nil
      counts.lock.withLock {
        counts.batches += 1
        if wrote { counts.keys += n } else { counts.refused += n }
      }
      batch = []
    }
  }
}

@main struct VirtioInputDriver {
  static func main() {
    let start = Startup.current
    var resources = DeviceResources(take: { start.take($0)?.release() })
    var lines: [String] = []
    let counts = Counts()
    do throws(Status) {
      let input = try VirtioInput(&resources)
      // MSI-X where devmgr granted it and the kernel can, else INTx.
      guard let irq = input.interrupt else { throw input.interruptFailure ?? Status.notFound }
      lines.append("interrupt \(irq.msix ? "MSI-X" : "INTx")")
      lines.append("capabilities \(input.pci.summary)")
      let id = input.identity
      let kind = input.isTablet ? 3 : input.isPointer ? 2 : input.isKeyboard ? 1 : 0
      lines.append("name \(id.name)")
      lines.append("kind \(["other", "keyboard", "mouse", "tablet"][kind])")
      lines.append("events \(id.eventTypes.map { "\($0)" }.joined(separator: ","))")

      // Where a keyboard's keys go, kbdfs's kbin, and a pointer's reports,
      // the mouse service's mousein: devmgr mounted both. One namespace:
      // making it takes the startup's mounts.
      let namespace = try? Namespace(start)
      var kbinRaw: UInt64 = 0
      if let kbin = try? namespace?.connect("/dev/kbin") {
        kbinRaw = kbin.release()
        lines.append("keys to /dev/kbin")
      } else {
        lines.append("no /dev/kbin: keys go nowhere")
      }
      var mouseinRaw: UInt64 = 0
      let ranges = (x: input.xRange, y: input.yRange)
      if kind == 2 || kind == 3 {
        if let mousein = try? namespace?.connect("/dev/mousein") {
          mouseinRaw = mousein.release()
          lines.append("pointer to /dev/mousein")
        } else {
          lines.append("no /dev/mousein: the pointer goes nowhere")
        }
      }

      try input.start()
      lines.append("event queue \(input.size) buffers")

      // Its events, read on the interrupt's thread. On INTx a
      // lost interrupt costs a 50 ms poll, not a stuck device; MSI-X's
      // aren't lost, and an idle desktop takes no wakeups.
      let sink = Sink(kbin: kbinRaw, mousein: mouseinRaw, pointer: PointerReport(rangeX: ranges.x, rangeY: ranges.y))
      let pending = try Pending()
      _ = try Thread.spawn { while true { for event in pending.take() { sink.take(event, counts) } } }.release()
      let msix = irq.msix
      _ = try InterruptThread(irq.handle, lossy: !msix) { interrupted, ack in
        counts.lock.withLock { if interrupted { counts.interrupts += 1 } else { counts.polls += 1 } }
        input.clearCause()
        ack()
        pending.add(input.drain())
      }
    } catch {
      lines.append("FAILED: status \(error.rawValue)")
    }
    let status = lines.joined(separator: "\n") + "\n"
    print("virtio-input: " + lines.joined(separator: "; "))

    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: {
        counts.lock.withLock {
          status + "events read \(counts.events), keys to kbdfs \(counts.keys) in \(counts.batches) batches"
            + ", refused \(counts.refused)\npointer reports to mouse \(counts.reports), refused \(counts.reportsRefused)"
            + "\ninterrupts \(counts.interrupts) polls \(counts.polls)\n"
        }
      })
      guard let export = start.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
    _ = consume resources
  }
}
