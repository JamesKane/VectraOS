// [BM] inputprobe: finds the virtio keyboard and tablet, says it is ready, and waits for the events the test host injects through QEMU's QMP
// socket: the key "a" going down and up, and the tablet's pointer moved to a place and a button pressed. A machine with no virtio input
// device skips it, saying so.
import PCI
import Sys
import VirtioInput

func run(_ started: inout Started) throws(Status) -> UInt64 {
    let hub = try InputHub(bus: PCIBus(granted: &started))
    guard !hub.devices.isEmpty else { Log.write("athanor: inputprobe: skipped, no virtio-input\n"); return 0 }
    var keyboard = -1, tablet = -1, mouse = -1
    for (i, d) in hub.devices.enumerated() { if d.eventTypes.contains(3) { tablet = i } else if d.eventTypes.contains(2) { mouse = i } else if d.eventTypes.contains(1) && !d.eventTypes.contains(2) { keyboard = i } }
    guard keyboard >= 0, tablet >= 0 else { return 1 }
    guard let xr = hub.devices[tablet].xRange, let yr = hub.devices[tablet].yRange else { return 2 }
    Log.write("athanor: inputprobe: " + hub.devices[keyboard].name + ", " + hub.devices[tablet].name + " (x " + String(xr.lowerBound) + ".." + String(xr.upperBound) + ", y " + String(yr.lowerBound) + ".." + String(yr.upperBound) + ")\n")
    Log.write("athanor: inputprobe: ready\n")
    var down = false, up = false, x: Int32 = -1, y: Int32 = -1, button = false
    while !(down && up && x >= 0 && y >= 0 && button) {
        for (who, e) in try hub.next() {
            if who == keyboard, e.type == InputEvent.key, e.code == 30 {                   // KEY_A
                if e.value == 1 { down = true } else if e.value == 0 { up = true }
            }
            if who == tablet {
                if e.type == InputEvent.abs && e.code == 0 { x = e.value }
                if e.type == InputEvent.abs && e.code == 1 { y = e.value }
            }
            if who == tablet || who == mouse, e.type == InputEvent.key, e.code == 0x110, e.value == 1 { button = true }
        }
    }
    Log.write("athanor: inputprobe: key 30 down and up, pointer at " + String(x) + "," + String(y) + ", button down\n")
    let (taken, asSteered) = hub.steering()
    guard asSteered else { return 3 }
    Log.write("athanor: inputprobe: " + String(hub.messaged) + " devices on MSI-X lines, " + String(taken) + " took their interrupts on the cores they were steered to\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { var started = try Startup.run(at: startup); code = try run(&started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
