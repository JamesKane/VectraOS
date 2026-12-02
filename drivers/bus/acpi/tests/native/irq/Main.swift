// SPDX-License-Identifier: BSD-3-Clause

// bin/irq-test: a device's interrupt taken from user mode on a machine
// whose devices only ACPI names, as the boards' are. The device is the
// first of these the machine has:
//  - an SBSA UART (ARMH0011, a PL011) that isn't the kernel's console, its
//    registers and interrupt from the DSDT's _CRS, which the test puts in
//    loopback so each byte it sends raises its receive interrupt (the
//    boards' case);
//  - QEMU's `edu` PCI device (virt has one PL011, the console's), found
//    through the MCFG's ECAM, its interrupt the one the DSDT's _PRT routes
//    to its slot and pin; the test raises it (register 0x60) and lowers
//    it (0x64).
// Each raise must reach a port through a bound interrupt object; one
// raised before the ack waits for it; and the interrupt goes on arriving
// once interrupt_set_affinity moves it to CPU 1. The device is left as it
// was found. userboot starts it (userboot.next=bin/irq-test, the boot-irq
// test); it exits 0 if every check passed, 2 if there's no such device.

import CroiMMIO
import Sys
import TDACPI

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ condition: Bool, _ name: StaticString) {
  checks += 1
  if !condition {
    failures += 1
    print("irq-test: FAILED: \(name)")
  }
}

/// A PL011's registers (Arm's PrimeCell UART, DDI 0183).
enum PL011 {
  static var data: Int { 0x00 }
  static var flags: Int { 0x18 }      // FR
  static var integer: Int { 0x24 }    // IBRD
  static var fraction: Int { 0x28 }   // FBRD
  static var line: Int { 0x2C }       // LCR_H
  static var control: Int { 0x30 }    // CR
  static var mask: Int { 0x38 }       // IMSC
  static var clear: Int { 0x44 }      // ICR
  static var busy: UInt32 { 1 << 3 }
  static var receiveEmpty: UInt32 { 1 << 4 }
  static var receive: UInt32 { 1 << 4 }  // RXIM, RXIC
  /// UARTEN, LBE, TXE, RXE.
  static var loopback: UInt32 { 1 | 1 << 7 | 1 << 8 | 1 << 9 }
}

/// edu's registers (QEMU's docs/specs/edu.rst).
enum Edu {
  static var raise: Int { 0x60 }
  static var lower: Int { 0x64 }
  /// The device's slot on the root bus (qemu.sh: addr=0x10).
  static var slot: UInt8 { 0x10 }
}

/// What raises the interrupt.
enum Kind { case pl011, edu }

/// A spare device: its registers' page, granted to us alone, and its
/// interrupt; for edu, also where its configuration space is.
struct Device: ~Copyable {
  let resource: Handle
  let base: UInt64
  let interrupt: UInt32
  let mode: Interrupt.Mode
  let kind: Kind
  let config: UInt64
}

func mode(flags: UInt8) -> Interrupt.Mode {
  // _CRS's Extended Interrupt flags: bit 1 edge, bit 2 active low.
  let edge = flags & 2 != 0, low = flags & 4 != 0
  return edge ? (low ? .edgeLow : .edgeHigh) : (low ? .levelLow : .levelHigh)
}

/// The first present ARMH0011 whose page the root resource grants
/// exclusively: the console's is the kernel's, and refused.
func spareUart(_ ns: inout Namespace, _ host: Host, _ root: borrowing Handle) -> Device? {
  for d in ns.deviceNodes() {
    let hid = (try? ns.hardwareID(d, host: host)) ?? nil
    let cids = (try? ns.compatibleIDs(d, host: host)) ?? []
    guard hid == bytes("ARMH0011") || cids.contains(bytes("ARMH0011")) else { continue }
    let status = (try? ns.status(d, host: host)) ?? .assumed
    guard status.present, status.enabled, let resources = (try? ns.currentResources(d, host: host)) ?? nil else {
      continue
    }
    var base: UInt64? = nil
    var interrupt: (number: UInt32, flags: UInt8)? = nil
    for r in resources {
      switch r {
      case .memory32Fixed(_, let address, _): base = base ?? UInt64(address)
      case .extendedIRQ(let flags, let numbers, _) where !numbers.isEmpty: interrupt = interrupt ?? (numbers[0], flags)
      default: break
      }
    }
    guard let base, base & 0xFFF == 0, let interrupt else { continue }
    guard let page = try? Resource.create(parent: root, kind: .mmio, base: base, size: 4096, name: "irq-test",
                                          exclusive: true)
    else { continue }
    return Device(resource: page, base: base, interrupt: interrupt.number, mode: mode(flags: interrupt.flags),
                  kind: .pl011, config: 0)
  }
  return nil
}

/// edu on the root bus: its ECAM page from the MCFG, its BAR 0 where the
/// firmware put it, and the interrupt _PRT routes to its slot and pin.
func eduDevice(_ ns: inout Namespace, _ host: Host, _ root: borrowing Handle, _ tables: TableSet) -> Device? {
  guard let t = tables.table(MCFG.signature), let window = (try? MCFG(t))?.windows.first(where: { $0.segment == 0 })
  else { print("irq-test: no MCFG window"); return nil }
  let config = window.base + UInt64(Int(window.startBus) << 20 | Int(Edu.slot) << 15)
  guard let vmo = try? VMO.physical(resource: root, address: config, size: 4096),
    (try? VMO.setCachePolicy(vmo, .uncachedDevice)) != nil,
    let m = try? VMO.map(vmo, length: 4096, writable: false)
  else { print("irq-test: ECAM page not mapped"); return nil }
  let at = unsafe UInt64(UInt(bitPattern: m.address))
  guard croi_mmio_read16(at) == 0x1234, croi_mmio_read16(at + 2) == 0x11E8 else { print("irq-test: no edu at its slot, id \(croi_mmio_read32(at))"); return nil }
  let bar = UInt64(croi_mmio_read32(at + 0x10) & ~0xF)
  let pin = croi_mmio_read8(at + 0x3D)
  guard bar != 0, bar & 0xFFF == 0, pin >= 1, pin <= 4 else { return nil }
  // The PCI root bridge's _PRT: the slot's pin, a GSI directly.
  for d in ns.deviceNodes() {
    let hid = (try? ns.hardwareID(d, host: host)) ?? nil
    guard hid == bytes("PNP0A08") || hid == bytes("PNP0A03"), let routes = (try? ns.routing(d, host: host)) ?? nil
    else { continue }
    for r in routes where r.device == UInt16(Edu.slot) && r.pin == pin - 1 {
      // A GSI directly (PCI's default: level, active low), or the link
      // device's Extended Interrupt at the route's index.
      var gsi: UInt32? = nil
      var how: Interrupt.Mode = .levelLow
      if let link = r.link {
        for res in (try? ns.currentResources(link, host: host)) ?? [] {
          if case .extendedIRQ(let flags, let numbers, _) = res, Int(r.index) < numbers.count {
            gsi = numbers[Int(r.index)]
            how = mode(flags: flags)
            break
          }
        }
      } else {
        gsi = r.index
      }
      guard let gsi else { continue }
      guard let page = try? Resource.create(parent: root, kind: .mmio, base: bar, size: 4096, name: "irq-test",
                                            exclusive: true)
      else { print("irq-test: BAR 0 refused"); return nil }
      return Device(resource: page, base: bar, interrupt: gsi, mode: how, kind: .edu, config: config)
    }
  }
  return nil
}

@main struct IRQTest {
  static func main() {
    let start = Startup.current
    guard let root = start.take(HandleType.info(HandleType.resource(.root))),
      let bootData = start.take(HandleType.info(HandleType.vmoBootData)),
      let address = rsdpAddress(bootData), let raw = readPhysical(root, address, 36), let rsdp = try? RSDP(raw),
      let tables = try? TableSet(rsdp: rsdp, read: { (a: UInt64, n: Int) -> [UInt8]? in readPhysical(root, a, n) }),
      let dsdt = tables.dsdt
    else {
      print("irq-test: FAILED: no root resource, boot data or ACPI tables")
      Process.exit(code: 1)
    }
    var ns = Namespace(integerBits: tables.integerBits)
    let host = Host()
    for table in [dsdt] + tables.ssdts { _ = try? ns.load(table, host: host) }
    _ = ns.initializeDevices(host: host)
    // A spare UART first (the boards'); QEMU's has only the console's.
    var spare = spareUart(&ns, host, root)
    if spare == nil { spare = eduDevice(&ns, host, root, tables) }
    guard let device = spare else {
      print("irq-test: no PL011 but the console's, and no edu with a routed interrupt")
      Process.exit(code: 2)
    }
    print("irq-test: the \(device.kind == .pl011 ? "PL011" : "edu") at \(hex(device.base)), interrupt \(device.interrupt)")
    run(root, device)
    print("irq-test: \(checks - failures) of \(checks) checks passed")
    Process.exit(code: failures == 0 ? 0 : 1)
  }

  static func run(_ root: borrowing Handle, _ device: borrowing Device) {
    guard let vmo = try? VMO.physical(resource: device.resource, address: device.base, size: 4096),
      let registers = try? VMO.map(vmo, length: 4096),
      let irqs = try? Resource.create(parent: root, kind: .irq, base: UInt64(device.interrupt), size: 1,
                                      name: "irq-test"),
      let interrupt = try? Interrupt.create(resource: irqs, number: device.interrupt, mode: device.mode),
      let port = try? Port.create(bindToInterrupt: true),
      (try? Interrupt.bind(interrupt, port: port, key: 7)) != nil
    else {
      check(false, "the device mapped, its interrupt bound to a port")
      return
    }
    let kind = device.kind
    // Device memory: each access volatile, whole and in order (croi/mmio.h).
    let at = unsafe UInt64(UInt(bitPattern: registers.address))
    func read(_ offset: Int) -> UInt32 { croi_mmio_read32(at + UInt64(offset)) }
    func write(_ offset: Int, _ value: UInt32) { croi_mmio_write32(at + UInt64(offset), value) }
    /// The next packet within `ns`, or nil.
    func next(within ns: Int64) -> Packet? { try? Port.wait(port, deadline: Clock.monotonic() + ns) }
    /// Raises the interrupt: a PL011 sends a byte to itself; edu raises
    /// its status bit.
    func raise(_ byte: UInt32) {
      if kind == .pl011 { write(PL011.data, byte) } else { write(Edu.raise, 1) }
    }
    /// Takes the cause away, once its packet has come: a PL011's received
    /// byte is read and its interrupt cleared; edu's status bit is lowered.
    func settle() {
      if kind == .pl011 {
        while read(PL011.flags) & PL011.receiveEmpty == 0 { _ = read(PL011.data) }
        write(PL011.clear, PL011.receive)
      } else {
        write(Edu.lower, 1)
      }
    }

    // As found, to put back.
    var found = (control: UInt32(0), line: UInt32(0), mask: UInt32(0), integer: UInt32(0), fraction: UInt32(0))
    var command: UInt16 = 0
    var configAt: UInt64 = 0
    var configMap: Mapping? = nil
    if kind == .pl011 {
      found = (control: read(PL011.control), line: read(PL011.line), mask: read(PL011.mask),
               integer: read(PL011.integer), fraction: read(PL011.fraction))
      write(PL011.control, 0)
      while read(PL011.flags) & PL011.busy != 0 {}
      write(PL011.mask, 0)
      write(PL011.clear, 0x7FF)
      // Any divisor serves a loopback: both ends share the clock.
      if found.integer == 0 { write(PL011.integer, 1) }
      write(PL011.line, 0x60)  // 8 bits, no FIFOs: an interrupt per byte (and LCR_H latches the divisor)
      write(PL011.control, PL011.loopback)
      settle()
      write(PL011.mask, PL011.receive)
    } else {
      // Memory space on and INTx not disabled (the command register).
      guard let cvmo = try? VMO.physical(resource: root, address: device.config, size: 4096),
        (try? VMO.setCachePolicy(cvmo, .uncachedDevice)) != nil, let cm = try? VMO.map(cvmo, length: 4096)
      else {
        check(false, "edu's configuration space mapped")
        return
      }
      configAt = unsafe UInt64(UInt(bitPattern: cm.address))
      configMap = consume cm  // mapped until this function ends
      command = croi_mmio_read16(configAt + 4)
      croi_mmio_write16(configAt + 4, (command | 0x2) & ~UInt16(0x400))
      settle()
    }

    raise(0x55)
    let first = next(within: 1_000_000_000)
    check(first?.type == Interrupt.packetType && first?.key == 7, "a raised interrupt reaches the port")
    settle()
    raise(0xAA)
    check(next(within: 50_000_000) == nil, "the next waits for the ack")
    check((try? Interrupt.ack(interrupt)) != nil, "acked")
    check(next(within: 1_000_000_000)?.key == 7, "and arrives once acked")
    settle()
    check((try? Interrupt.setAffinity(interrupt, cpus: 1 << 1)) != nil, "moved to CPU 1")
    check((try? Interrupt.ack(interrupt)) != nil, "acked again")
    raise(0x5A)
    check(next(within: 1_000_000_000)?.key == 7, "and arrives there")
    settle()
    _ = try? Interrupt.ack(interrupt)

    if kind == .pl011 {
      write(PL011.mask, 0)
      write(PL011.control, 0)
      write(PL011.integer, found.integer)
      write(PL011.fraction, found.fraction)
      write(PL011.line, found.line)
      write(PL011.clear, 0x7FF)
      write(PL011.mask, found.mask)
      write(PL011.control, found.control)
    } else {
      croi_mmio_write16(configAt + 4, command)
    }
    _ = consume configMap
  }

  static func hex(_ value: UInt64) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    var v = value
    repeat {
      out.append(digits[Int(v & 0xF)])
      v >>= 4
    } while v != 0
    return "0x" + String(decoding: out.reversed(), as: UTF8.self)
  }
}
