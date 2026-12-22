// [BM] inputprobe: finds the virtio keyboard and tablet, says it is ready, and waits for the events the test host injects through QEMU's QMP
// socket: the key "a" going down and up, and the tablet's pointer moved to a place and a button pressed. A machine with no virtio input
// device skips it, saying so. It holds only what userboot, its bus manager, handed it (pci(3)), and checks that it can reach nothing else.
import DriverHost
import Sys
import VirtioInput

func run(_ started: Startup) throws(Status) -> UInt64 {
    let hub = try InputHub(checking: true)
    guard !hub.devices.isEmpty else { Log.write("athanor: inputprobe: skipped, no virtio-input\n"); return 0 }
    guard hub.confined else { return 4 }
    Log.write("athanor: inputprobe: handed " + String(hub.devices.count) + " functions: the root lease refused, their windows mint nothing, map nothing past their own pages\n")
    var keyboard = -1, tablet = -1, mouse = -1
    for (i, d) in hub.devices.enumerated() { if d.isTablet { tablet = i } else if d.isPointer { mouse = i } else if d.isKeyboard { keyboard = i } }
    guard keyboard >= 0, tablet >= 0 else { return 1 }
    guard let xr = hub.devices[tablet].xRange, let yr = hub.devices[tablet].yRange else { return 2 }
    Log.write("athanor: inputprobe: " + hub.devices[keyboard].identity.name + ", " + hub.devices[tablet].identity.name + " (x " + String(xr.lowerBound) + ".." + String(xr.upperBound) + ", y " + String(yr.lowerBound) + ".." + String(yr.upperBound) + ")\n")
    Log.write("athanor: inputprobe: ready\n")
    var down = false, up = false, x: Int32 = -1, y: Int32 = -1, button = false
    while !(down && up && x >= 0 && y >= 0 && button) {
        for (who, e) in try hub.next() {
            if who == keyboard, e.type == InputEvent.key, e.code == 30 {                   // KEY_A
                if e.value == 1 { down = true } else if e.value == 0 { up = true }
            }
            if who == tablet {
                if e.type == InputEvent.absolute && e.code == 0 { x = e.value }
                if e.type == InputEvent.absolute && e.code == 1 { y = e.value }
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
    do { let started = try Startup.run(at: startup); code = try run(started) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
