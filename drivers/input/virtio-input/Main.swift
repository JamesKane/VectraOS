// SPDX-License-Identifier: BSD-3-Clause

// bin/virtio-input (M3k, M4a; V2 item 7d, D83): the driver host for a
// virtio input device (Virtual I/O Device 1.2 §5.8): keyboards, mice,
// tablets. It asks the configuration for the device's name, ids and event
// types, then fills the event queue with 8-byte buffers in memory the
// device reaches through its BTI and, woken by its interrupt (MSI-X where
// the kernel has MSIs, else INTx with a 50 ms poll), reads each
// virtio_input_event (le16 type, le16 code, le32 value: evdev's codes) and
// posts the buffer again. A keyboard's keys go to kbdfs as HID usages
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
      // Its addresses are the BTI's: a device that takes them as physical
      // would read and write the wrong memory.
      guard input.features & Feature.accessPlatform != 0 else {
        lines.append("the device bypasses the IOMMU (no ACCESS_PLATFORM)")
        throw Status.notSupported
      }
      let id = input.identity
      let kind = input.isTablet ? 3 : input.isPointer ? 2 : input.isKeyboard ? 1 : 0
      lines.append("name \(id.name)")
      lines.append("kind \(["other", "keyboard", "mouse", "tablet"][kind])")
      lines.append("events \(id.eventTypes.map { "\($0)" }.joined(separator: ","))")

      // Where a keyboard's keys go, kbdfs's kbin, and a pointer's reports,
      // the mouse service's mousein: devmgr mounted both. One namespace:
      // making it takes the startup's mounts.
      let namespace = try? Namespace(start)
      var kbinRaw: UInt32 = 0
      if let kbin = try? namespace?.connect("/dev/kbin") {
        kbinRaw = kbin.release()
        lines.append("keys to /dev/kbin")
      } else {
        lines.append("no /dev/kbin: keys go nowhere")
      }
      var mouseinRaw: UInt32 = 0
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

      // Its events, on a thread of their own.
      let port = try Port.create(bindToInterrupt: true)
      try Interrupt.bind(irq.handle, port: port, key: 1)
      let portRaw = port.release()
      let kbinChannel = kbinRaw, mouseinChannel = mouseinRaw
      _ = try Thread.spawn {
        let port = Handle(raw: portRaw)
        var kbin = NodeIPC.NodeClient(channel: Handle(raw: kbinChannel))
        var mousein = NodeIPC.NodeClient(channel: Handle(raw: mouseinChannel))
        var batch: [UInt8] = []
        var pointer = PointerReport(rangeX: ranges.x, rangeY: ranges.y)
        while true {
          // On INTx, a lost interrupt costs a 50 ms poll, not a stuck
          // device; MSI-X's aren't lost, and an idle desktop takes no
          // wakeups (M6m: the poll was 20 a second for each device).
          let deadline = irq.msix ? infiniteDeadline : Clock.monotonic() + 50_000_000
          if (try? Port.wait(port, deadline: deadline)) != nil {
            counts.lock.withLock { counts.interrupts += 1 }
          } else {
            counts.lock.withLock { counts.polls += 1 }
          }
          input.clearCause()
          try? Interrupt.ack(irq.handle)
          for event in input.drain() {
            let (type, code, value) = (event.type, event.code, event.value)
            counts.lock.withLock { counts.events += 1 }
            // EV_KEY pressed (1) or released (0); a held key's repeats (2)
            // aren't presses.
            if type == 1, value == 0 || value == 1, !PointerReport.isButton(code) {
              let usage = KeyboardUsage.of(evdev: code)
              if usage != 0 { batch += KeyboardUsage.record(usage, down: value == 1) }
            }
            // A pointer's: its records at the SYN_REPORT, one write.
            if mouseinChannel != 0 {
              let records = pointer.take(type: type, code: code, value: value)
              if !records.isEmpty {
                let wrote = (try? mousein.write(offset: 0, records)) != nil
                counts.lock.withLock { if wrote { counts.reports += 1 } else { counts.reportsRefused += 1 } }
              }
            }
            // SYN_REPORT ends the batch: one write.
            if type == 0, code == 0, !batch.isEmpty {
              let n = batch.count / 2
              let wrote = kbinChannel != 0 && (try? kbin.write(offset: 0, batch)) != nil
              counts.lock.withLock {
                counts.batches += 1
                if wrote { counts.keys += n } else { counts.refused += n }
              }
              batch = []
            }
          }
        }
      }.release()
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
