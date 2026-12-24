// SPDX-License-Identifier: BSD-3-Clause

// bin/edu (M3g; V2 item 7c, D74): the driver host for QEMU's `edu` teaching
// device (QEMU's docs/specs/edu.rst). It is given BAR 0, its configuration
// space, its interrupt and a Stream and nothing else, and proves each: the identification
// register (0x00: major, minor, 0xED), the liveness check (0x04 reads back
// the inverse of what was written), a factorial the device computes (0x08,
// busy while bit 0 of 0x20 is set), the function's ids through its
// configuration space, and that what it holds reaches no further than its
// device. Then its interrupt, a message where devmgr gave it one, else its
// pin's: 100 times the device raises it (0x60), the driver takes it and
// clears its cause (0x64). Then DMA through its Stream, which reaches the
// 28 bits of address the device can name (its record's `dma-bits`): 4 KiB
// copied into the device's buffer (0x40000 in its address space) and back.
// A machine with no memory there has none to give it, and it says so.
// Its tree's `status` says what it found, and FAILED if anything failed.

import DriverHost
import IPC
import Node
import Sys

/// edu's DMA registers (edu.rst): source, destination, count, command.
enum EduDMA {
  static let source = 0x80
  static let destination = 0x88
  static let count = 0x90
  static let command = 0x98
  /// Command bits: start (cleared when done), to RAM (else from it).
  static let start: UInt64 = 1
  static let toRAM: UInt64 = 2
  /// Where the device's own 4 KiB buffer is, in its address space.
  static let buffer: UInt64 = 0x40000
}

@main struct Edu {
  static func main() {
    let start = Startup.current
    var device = DeviceResources(take: { start.take($0)?.release() })

    var findings: [String] = []
    var ok = true
    do throws(Status) {
      let regs = try device.map(bar: 0)
      let id = regs.load32(0x00)
      ok = ok && id & 0xFF == 0xED
      findings.append("edu \(id >> 24).\((id >> 16) & 0xFF)")
      regs.store32(0x04, 0x1234_5678)
      let live = regs.load32(0x04) == ~UInt32(0x1234_5678)
      ok = ok && live
      findings.append(live ? "live" : "not live")
      regs.store32(0x08, 10)
      let deadline = Clock.monotonic() + 1_000_000_000
      while regs.load32(0x20) & 1 != 0, Clock.monotonic() < deadline {}
      let factorial = regs.load32(0x08)
      ok = ok && factorial == 3_628_800
      findings.append("10! = \(factorial)")
      let config = try device.mapConfig()
      let vendor = config.load16(0), product = config.load16(2)
      ok = ok && vendor == 0x1234 && product == 0x11E8
      findings.append("config \(vendor == 0x1234 && product == 0x11E8 ? "1234:11e8" : "wrong")")
      findings.append("bars \(device.barIndices.map { "\($0)" }.joined(separator: ","))")
      let confined = device.confined()
      ok = ok && confined
      findings.append(confined ? "confined" : "not confined")

      // The interrupt, its cause cleared before a pin's ack and after a message's,
      // which is a write of the device's own: bus mastering on.
      config.store16(4, config.load16(4) | 0x4)
      let pin = try PCIInterrupt(device, config: config)
      let irq = try InterruptPort(try device.interrupt())
      for _ in 0..<100 {
        regs.store32(0x60, 1)
        _ = try irq.wait()  // one that never comes hangs the driver, and devmgr says so
        guard regs.load32(0x24) & 1 == 1 else { throw .io }
        if pin.msix { try irq.ack() }
        regs.store32(0x64, 1)
        if !pin.msix { try irq.ack() }
      }
      findings.append(pin.msix ? "MSI 100 taken" : "irq \(try device.interruptNumber()) 100 taken")

      // It has no reset: a transfer an earlier instance began is waited for,
      // into memory that is kept until this one answers (driver(6)).
      let over = Clock.monotonic() + 1_000_000_000
      while regs.load64(EduDMA.command) & EduDMA.start != 0 {
        guard Clock.monotonic() < over else { throw .timedOut }
      }

      // DMA: 4 KiB to the device and back.
      guard let bti = device.takeBTI() else { throw .notFound }
      let pinned = PinnedMemory(bti: bti)
      if let (pointer, address) = unsafe try? pinned.allocate(bytes: 4096) {
        let page = unsafe pointer.bindMemory(to: UInt8.self, capacity: 4096)
        for i in 0..<4096 { unsafe page[i] = UInt8(truncatingIfNeeded: i * 7 + 3) }
        func transfer(from source: UInt64, to destination: UInt64, _ command: UInt64) throws(Status) {
          regs.store64(EduDMA.source, source)
          regs.store64(EduDMA.destination, destination)
          regs.store64(EduDMA.count, 4096)
          regs.store64(EduDMA.command, command | EduDMA.start)
          let until = Clock.monotonic() + 1_000_000_000
          while regs.load64(EduDMA.command) & EduDMA.start != 0 {
            guard Clock.monotonic() < until else { throw .timedOut }
          }
        }
        try transfer(from: address, to: EduDMA.buffer, 0)
        for i in 0..<4096 { unsafe page[i] = 0 }
        try transfer(from: EduDMA.buffer, to: address, EduDMA.toRAM)
        var same = true
        for i in 0..<4096 where unsafe page[i] != UInt8(truncatingIfNeeded: i * 7 + 3) { same = false }
        ok = ok && same
        findings.append("dma \(same ? "4096 bytes there and back" : "came back wrong") at \(hex(address))")
      } else {
        findings.append("no memory below 0x10000000 for its DMA")
      }
      _ = consume pinned
    } catch {
      ok = false
      findings.append("failed: \(error.rawValue)")
    }
    let status = findings.joined(separator: ", ") + (ok ? "" : " FAILED") + "\n"
    print("edu: \(status)", terminator: "")

    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { status })
      guard let export = start.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
  }

  /// `0x` and lower-case hexadecimal.
  static func hex(_ v: UInt64) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    var n = v
    repeat {
      out.insert(digits[Int(n & 0xF)], at: 0)
      n >>= 4
    } while n != 0
    return "0x" + String(decoding: out, as: UTF8.self)
  }
}
