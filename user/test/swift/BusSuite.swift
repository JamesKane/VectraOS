// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import DevMgr
import DevMgrPCI
import PCI
import Sys
import TDACPI

/// The bus libraries on the firmware tables and the devices this boot was
/// given, what PCITests and ACPITests check over models: the tables from the
/// RSDP, the AML interpreter over the DSDT and SSDTs with their load-time code
/// run, and PCI over the ECAM the MCFG describes, every function's BARs sized
/// and left as they were. It holds the root lease (`resource mmio`), and no
/// driver runs beside it.
@main
struct BusTest {
    static func main() {
        guard let root = RootLease.taken(Startup.current) else { return check(false, "the root lease (its manifest's `resource mmio`)") }
        let raw = root.handle.raw
        let memory = PhysicalMemory(root: raw)
        let read = { (address: UInt64, count: Int) -> [UInt8]? in memory.bytes(address, count) }
        guard let bytes = read(root.rsdp, 36), let rsdp = try? RSDP(bytes), let tables = try? TableSet(rsdp: rsdp, read: read) else {
            return check(false, "the tables from the RSDP")
        }
        acpi(tables)
        pci(tables, raw)
        print("swift: bus passed")
        _ = consume root
    }

    /// What the interpreter asks of the machine: no operation regions here, so
    /// code that needs one fails as `unsupported`, and nothing else may.
    final class Host: ACPIHost {
        func supportsInterface(_ name: [UInt8]) -> Bool { OSInterfaces.claims(name) }
        func sleep(milliseconds: UInt64) {}
        func stall(microseconds: UInt64) {}
        func notify(_ node: Int, _ value: UInt64) {}
        func timer() -> UInt64 { UInt64(Clock.monotonic() / 100) }
        func debug(_ text: [UInt8]) {}
        func fatal(type: UInt8, code: UInt32, argument: UInt64) {}
    }

    static func acpi(_ tables: TableSet) {
        check(tables.fadt != nil, "a FADT")
        guard let dsdt = tables.dsdt else { return check(false, "a DSDT") }
        var ns = TDACPI.Namespace(integerBits: tables.integerBits)
        let host = Host()
        var loaded = true
        for table in [dsdt] + tables.ssdts {
            do throws(ACPIError) { try ns.load(table, host: host) } catch { loaded = false }
        }
        check(loaded, "the DSDT and SSDTs load")
        check(ns.problems.allSatisfy { $0.kind == .codeFailed(.unsupported) }, "loading has no problem but regions")
        let failed = ns.initializeDevices(host: host)
        check(failed.allSatisfy { $0.error == .unsupported }, "devices initialize but for regions")

        var bridges = 0, routes = 0, resources = 0
        var clock: [TDACPI.Resource]? = nil
        for d in ns.deviceNodes() {
            let hid = (try? ns.hardwareID(d, host: host)) ?? nil
            let cids = (try? ns.compatibleIDs(d, host: host)) ?? []
            if let r = (try? ns.currentResources(d, host: host)) ?? nil { resources += r.count }
            if hid == Array("PNP0B00".utf8) { clock = (try? ns.currentResources(d, host: host)) ?? nil }
            guard hid == Array("PNP0A08".utf8) || hid == Array("PNP0A03".utf8) || cids.contains(Array("PNP0A03".utf8)) else { continue }
            bridges += 1
            if let r = (try? ns.routing(d, host: host)) ?? nil { routes += r.count }
        }
        check(bridges >= 1, "a PCI host bridge")
        check(routes > 0, "its _PRT routes")
        check(resources > 0, "devices' _CRS decode")
        #if arch(x86_64)
        var s5 = false
        if let n = ns.lookup("\\_S5_"), case .package(let p)? = try? ns.evaluate(n, host: host), p.elements.count >= 2,
            case .integer = p.elements[0], case .integer = p.elements[1] { s5 = true }
        check(s5, "\\_S5 evaluates to its sleep types")
        let ports = clock?.contains { r in
            if case .io(_, let minimum, _, _, let length) = r { return minimum == 0x70 && length >= 2 }
            if case .fixedIO(let base, let length) = r { return base == 0x70 && length >= 2 }
            return false
        } ?? false
        check(ports, "PNP0B00, the CMOS clock, at ports 0x70")
        #else
        _ = clock
        #endif
    }

    static func pci(_ tables: TableSet, _ root: UInt64) {
        guard let t = tables.table(MCFG.signature), let window = (try? MCFG(t))?.windows.first(where: { $0.segment == 0 }) else {
            return check(false, "an MCFG window for segment 0")
        }
        // Bus 0 alone: the kernel gives no window on a bus the firmware's allocation doesn't decode, and the devices are on it.
        let base = window.base + UInt64(ECAM.offset(bus: Int(window.startBus), device: 0, function: 0))
        let lease = Handle(raw: root)  // borrowed
        let at = try? Lease.window(lease, base: base, length: UInt64(ECAM.size(buses: 1)))
        _ = lease.release()
        guard let at, let mapped = try? Windows.map(at, length: UInt64(ECAM.size(buses: 1))),
            let pointer = unsafe UnsafeMutableRawPointer(bitPattern: UInt(mapped))
        else { return check(false, "the ECAM mapped") }
        let ecam = unsafe ECAM(unsafe: pointer, startBus: window.startBus, endBus: window.startBus)
        let found = enumerate(ecam, bus: window.startBus)
        check(found.contains { $0.classCode == 0x06 && $0.subclass == 0x00 }, "a host bridge on the root bus")

        let edu = found.first { $0.vendor == 0x1234 && $0.device == 0x11E8 }
        check(edu?.classCode == 0x00 && edu?.subclass == 0xFF, "edu's class")
        check(edu?.bars.first.map { $0.index == 0 && $0.space == .memory && $0.size == 0x10_0000 } ?? false, "edu's BAR 0, 1 MiB")
        check(edu?.capability(0x05) != nil, "edu's MSI")

        // Modern virtio: vendor capabilities, MSI-X, and a 64-bit BAR for its registers.
        let virtio = found.filter { $0.vendor == 0x1AF4 }
        check(virtio.count >= 2, "virtio functions")
        check(virtio.allSatisfy { v in v.capabilities.contains { $0.id == 0x09 } && v.capability(0x11) != nil },
              "their vendor capabilities and MSI-X")
        check(virtio.allSatisfy { v in v.bars.contains { $0.space == .memory && $0.is64 && $0.size >= 0x4000 } }, "their 64-bit BARs")

        // Sizing leaves every BAR and command register as it was: a second pass finds the same.
        check(enumerate(ecam, bus: window.startBus) == found, "enumerating again finds the same")
    }
}
