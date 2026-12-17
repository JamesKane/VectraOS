// [BM] hwprobe: finds the QEMU `edu` device through leased windows alone: the RSDP, the XSDT and the MCFG table (firmware memory),
// the PCI configuration space of bus 0 (ECAM), the device's BAR0, and its registers (the identification and the liveness check).
import Sys

func hex(_ v: UInt64) -> String { String(v, radix: 16) }

/// A window on `[phys, phys + length)` mapped here: the address of `phys`.
func map(_ lease: borrowing Handle, _ phys: UInt64, _ length: UInt64) throws(Status) -> UInt64 {
    let base = phys & ~4095
    let size = (phys + length + 4095) & ~4095 - base
    let w = try Lease.window(lease, base: base, length: size)
    let at = try Window.map(w, length: size)
    _ = w.release()                                                                       // the mapping stays
    return at + (phys & 4095)
}

func run() throws(Status) -> UInt64 {
    let rsdp = try Lease.rsdp()
    let lease = try Lease.root()
    guard rsdp != 0 else { return 1 }
    // RSDP -> XSDT -> MCFG
    let r = try map(lease, rsdp, 36)
    guard deviceRead8(r) == 0x52, deviceRead8(r + 1) == 0x53, deviceRead8(r + 2) == 0x44, deviceRead8(r + 3) == 0x20 else { return 2 }       // "RSD "
    let xsdt = deviceRead64(r + 24)
    guard xsdt != 0 else { return 3 }
    let head = try map(lease, xsdt, 36)
    let xsdtLength = deviceRead32(head + 4)
    let table = try map(lease, xsdt, xsdtLength)
    var mcfg: UInt64 = 0
    var i: UInt64 = 36
    while i + 8 <= xsdtLength {
        let entry = deviceRead64(table + i)
        let h = try map(lease, entry, 36)
        if deviceRead8(h) == 0x4d, deviceRead8(h + 1) == 0x43, deviceRead8(h + 2) == 0x46, deviceRead8(h + 3) == 0x47 { mcfg = entry; break }       // "MCFG"
        i += 8
    }
    guard mcfg != 0 else { return 4 }
    let m = try map(lease, mcfg, 64)
    let ecam = deviceRead64(m + 44)
    Log.write("athanor: hwprobe: ECAM at 0x" + hex(ecam) + "\n")
    // bus 0, every device and function: the config space is 4 KiB each
    let config = try map(lease, ecam, 1 << 20)
    var found: UInt64 = 0
    var device: UInt64 = 0
    while device < 32 {
        let at = config + (device << 15)
        let id = mmioRead32(at)
        if id == 0x11e8_1234 { found = at; break }                                          // edu: vendor 0x1234, device 0x11e8
        device += 1
    }
    guard found != 0 else { return 5 }
    var bar = mmioRead32(found + 0x10)
    guard bar & 1 == 0 else { return 6 }                                                   // a memory BAR
    var bar0 = UInt64(bar & 0xffff_fff0)
    if bar & 6 == 4 { bar0 |= UInt64(mmioRead32(found + 0x14)) << 32 }
    guard bar0 != 0 else { return 7 }
    mmioWrite32(found + 4, mmioRead32(found + 4) & 0xffff | 6)                              // memory space and bus master
    let regs = try map(lease, bar0, 4096)
    let id = mmioRead32(regs)
    Log.write("athanor: hwprobe: edu at 00:" + hex(device) + ".0, BAR0 0x" + hex(bar0) + ", id 0x" + hex(UInt64(id)) + "\n")
    guard id & 0xff == 0xed else { return 8 }
    mmioWrite32(regs + 4, 0x1234_5678)
    guard mmioRead32(regs + 4) == ~0x1234_5678 else { return 9 }                           // the liveness register answers the complement
    // The device's interrupt, as a Line: raise it by its own register, wait for the event, read the time, clear its cause and ack.
#if arch(arm64)
    let number: UInt64 = 32 + 3 + (device % 4)                                              // QEMU virt: INTA of a slot, swizzled onto the 4 PCI SPIs
    let level = true, low = false
#else
    let number = UInt64(mmioRead32(found + 0x3c) & 0xff)                                    // firmware wrote the I/O APIC input here
    let level = true, low = true
#endif
    let set = try WaitSet.create()
    let line = try Line.make(lease, number: number, level: level, activeLow: low)
    try WaitSet.watch(set, line, mask: 1, cookie: 0x11e8)
    mmioWrite32(regs + 0x60, 0x100)                                                         // edu: raise interrupt 0x100
    var events = Events()
    try WaitSet.wait(set, into: &events)
    guard events.count == 1, events.cookie(0) == 0x11e8, events.bits(0) == 1 else { return 10 }
    let (when, count) = try Line.info(line)
    guard when != 0, count == 1, mmioRead32(regs + 0x24) == 0x100 else { return 11 }
    mmioWrite32(regs + 0x64, 0x100)                                                         // edu: clear the cause
    try Line.ack(line)
    mmioWrite32(regs + 0x60, 0x101)                                                         // and once more: the Line is armed again
    events = Events()
    try WaitSet.wait(set, into: &events)
    guard events.count == 1, try Line.info(line).count == 2 else { return 12 }
    mmioWrite32(regs + 0x64, 0x101)
    try Line.ack(line)
    Log.write("athanor: hwprobe: edu's interrupt came as a Line event twice, with its time\n")
    Log.write("athanor: hwprobe: the firmware tables, PCI configuration and a device's registers through leased windows\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { _ = try Startup.run(at: startup); code = try run() } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
