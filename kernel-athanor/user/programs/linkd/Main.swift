// [BM] linkd: the byte link to the host over the virtio console. It says it is ready, waits for a line from the host, answers "ack " and the line, and
// ends. (The host side connects to the QEMU chardev socket once it has seen the ready line.)
import PCI
import Sys
import VirtioConsole

func run() throws(Status) -> UInt64 {
    let pci = try PCIBus(lease: Lease.root())
    var console: VirtioConsole? = nil
    for f in pci.functions where VirtioConsole.isConsole(f) { console = try VirtioConsole(bus: pci, function: f); break }
    guard let console else { return 1 }
    Log.write("athanor: linkd: ready\n")
    var line: [UInt8] = []
    while !line.contains(0x0A) {
        line += console.receive()
        if !line.contains(0x0A) { sleep(until: Clock.monotonic() + 2_000_000) }
    }
    Log.write("athanor: linkd: the host said " + String(decoding: line.dropLast(), as: UTF8.self) + "\n")
    try console.send(Array("ack ".utf8) + line)
    Log.write("athanor: linkd: answered " + String(line.count) + " bytes\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { _ = try Startup.run(at: startup); code = try run() } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
