// [BM] rgeprobe: every Realtek RTL8126 on the PCI bus (the Orange Pi 6 Plus has two), brought up by rge(3)'s chip code: its revision, its
// address, a frame sent to itself and received through the chip's loopback (no LAN needed), and the link as the PHY then reports it, waited
// for a few seconds. Each chip is stopped after. A machine with none (QEMU has no RTL8126) skips it, saying so. A failure says FAILED and the
// probe ends with 0: it only runs on hardware, and the boot goes on.
import DriverHost
import Sys

func probe(_ f: GrantedFunction) -> String? {
    let at = "athanor: rgeprobe: " + f.place
    let nic: Nic
    do throws(Status) { nic = try Nic(f) } catch { return "would not start: status " + String(error.rawValue) }
    Log.write(at + ": " + nic.revision + ", mac " + nic.address + ", Realtek's code: MAC " + nic.chip.macCode + ", PHY " + nic.chip.phyCode + "\n")
    let how = nic.loopback()
    if let how {
        Log.write(at + ": loopback: a frame to itself came back through the " + how + "'s loopback" + "\n")
    } else {
        Log.write(at + ": loopback: no frame came back (" + String(nic.others) + " other frames)\n")
    }
    // The link: autonegotiation takes about 3 s at 1 Gb/s.
    let end = Clock.monotonic() + 6_000_000_000
    while !nic.chip.link.up, Clock.monotonic() < end { sleep(until: Clock.monotonic() + 100_000_000) }
    let link = nic.chip.link
    Log.write(at + ": link " + (link.up ? "up, " + String(link.mbps) + " Mb/s" : "down") + "\n")
    nic.stop()
    return how == nil ? "loopback" : nil
}

func run(_ started: Startup) throws(Status) -> UInt64 {
    var found: [GrantedFunction] = []
    for f in DeviceResources.functions where f.vendor == 0x10ec && f.device == 0x8126 { found.append(f) }
    guard !found.isEmpty else { Log.write("athanor: rgeprobe: skipped, no rtl8126\n"); return 0 }
    var failed = 0
    for f in found {
        Log.write("athanor: rgeprobe: rtl8126 at " + f.place + "\n")
        if let why = probe(f) { Log.write("athanor: rgeprobe: " + f.place + ": FAILED: " + why + "\n"); failed += 1 }
    }
    Log.write("athanor: rgeprobe: " + String(found.count) + " chips, " + String(failed) + " failed\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { let started = try Startup.run(at: startup); code = try run(started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
