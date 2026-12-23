// SPDX-License-Identifier: BSD-3-Clause

// bin/mmio-rng: a driver for virtio's entropy device (Virtual I/O Device
// 1.2, OASIS, §5.4) over virtio-mmio (§4.2), QEMU's platform device: its
// registers, its interrupt and its Stream as devmgr hands them to an ACPI
// device's host. It resets its device before it answers ready, asks for a
// page of random bytes, which the device writes, and serves:
//   status   `filled N`, the bytes that came; `reach ok`, that the Stream
//            refused what its record's reach leaves out; `firmware N`, the
//            bytes of the file its record names that came right, and `absent`
//            that another it names is not there; `power`, what its
//            /dev/acpi/power says
//   ctl      `crash`: asks for another page and faults, the device's to write;
//            `crash standing`: the same, its interrupt up and not taken;
//            `hang`: from now on devmgr's notice to stop is never answered
// Told to stop, it resets its device and says so.
// The tests' alone (kernel-athanor/platform.cmake).

import DriverHost
import IPC
import Node
import Sys
import Virtio

struct Failed: Error { var what: StaticString }

/// The device's registers, in a class for the closures that use them. Swift
/// 6.4 gives a closure's box that holds another module's `~Copyable` value
/// itself a destroy function that calls itself, so letting go of it never
/// ends: a driver that failed would spin, and never say why.
final class Device: Sendable {
  let registers: Registers
  init(_ r: consuming Registers) { registers = r }
  func load32(_ o: Int) -> UInt32 { registers.load32(o) }
  func store32(_ o: Int, _ v: UInt32) { registers.store32(o, v) }
}

@main struct MMIORng {
  static func main() {
    var resources = DeviceResources(take: { Startup.current.take($0)?.release() })
    do throws(Failed) { try run(&resources) } catch {
      print("mmio-rng: FAILED: \(error.what)")
      Process.exit(code: 1)
    }
  }

  static func run(_ resources: inout DeviceResources) throws(Failed) {
    guard resources.confined() else { throw Failed(what: "it reaches more than its device") }
    guard let window = try? resources.map(bar: 0) else { throw Failed(what: "no registers") }
    let r = Device(window)
    guard r.load32(0) == 0x7472_6976 else { throw Failed(what: "not virtio-mmio") }
    if r.load32(8) == 0 { return }  // no device in the slot
    guard r.load32(4) == 2, r.load32(8) == 4 else { throw Failed(what: "not a modern entropy device") }
    // Reset: nothing an earlier host asked for is under way after it (§4.2.3.1).
    r.store32(0x70, 0)
    while r.load32(0x70) != 0 { sleep(until: Clock.monotonic() + 1_000_000) }
    r.store32(0x70, 1); r.store32(0x70, 3)  // ACKNOWLEDGE, DRIVER
    r.store32(0x24, 1); r.store32(0x20, 1)  // VERSION_1, bit 32
    r.store32(0x70, 11)  // FEATURES_OK
    guard r.load32(0x70) & 8 != 0 else { throw Failed(what: "its features were refused") }
    guard let irq = try? resources.interrupt(), let port = try? InterruptPort(irq) else { throw Failed(what: "no interrupt") }
    // What an earlier host's request raised was over with the reset.
    guard (try? port.wait(deadline: Clock.monotonic())) == nil else { throw Failed(what: "an interrupt from before the reset") }
    guard let stream = resources.takeBTI() else { throw Failed(what: "no Stream") }
    // Its reach only narrows, so it can't be made to take in all of memory.
    guard sys(Call.lease, LeaseOp.reach, stream.raw, 0, 1 << 44, 0).status != 0 else { throw Failed(what: "its reach widened") }
    let memory = PinnedMemory(bti: stream)
    let layout = QueueLayout(size: 8)
    guard let rings = unsafe try? memory.allocate(bytes: layout.bytes), let page = unsafe try? memory.allocate(bytes: 4096) else { throw Failed(what: "no memory") }
    let queue = unsafe SplitQueue(layout: layout, unsafe: rings.pointer, busAddress: rings.bus)
    r.store32(0x30, 0); r.store32(0x38, 8)
    let addresses: [(at: Int, bus: UInt64)] = [(0x80, queue.descriptorsAddress), (0x90, queue.availableAddress), (0xA0, queue.usedAddress)]
    for a in addresses { r.store32(a.at, UInt32(truncatingIfNeeded: a.bus)); r.store32(a.at + 4, UInt32(a.bus >> 32)) }
    r.store32(0x44, 1)
    r.store32(0x70, 15)  // DRIVER_OK

    func ask() { _ = unsafe queue.submit([Buffer(address: page.bus, length: 4096, deviceWrites: true)]); r.store32(0x50, 0) }
    ask()
    guard (try? port.wait(deadline: Clock.monotonic() + 30_000_000_000)) != nil else { throw Failed(what: "no interrupt came") }
    r.store32(0x64, r.load32(0x60))
    var filled = 0
    for i in 0..<4096 where unsafe page.pointer.load(fromByteOffset: i, as: UInt8.self) != 0 { filled += 1 }
    guard filled > 0 else { throw Failed(what: "the device wrote nothing") }

    guard let export = Startup.current.export(), let dispatcher = try? IPCDispatcher() else { throw Failed(what: "no export") }
    let tree = NodeTree(dispatcher: dispatcher)
    let ns = Namespace.process
    let file = Array((ns?.readText("/lib/firmware/test/mmio-rng.bin") ?? "").utf8)
    let wrong = file.isEmpty || !file.starts(with: Array("mmio-rng's firmware".utf8))
    let firmware = "firmware \(wrong ? 0 : file.count)" + (ns?.readText("/lib/firmware/test/absent.bin") == nil ? " absent" : "")
    // The firmware names no power resource for it: nothing says that it is on.
    let power = ns?.readText("/dev/acpi/power") ?? "absent\n"
    let clocks = ns?.readText("/dev/acpi/clocks") ?? "absent\n", links = ns?.readText("/dev/acpi/links") ?? "absent\n"
    let hang = Locked(false)
    HostShutdown.shared.add("reset") {
      while hang.withLock({ $0 }) { sleep(until: Clock.monotonic() + 1_000_000_000) }
      r.store32(0x70, 0)
      while r.load32(0x70) != 0 { sleep(until: Clock.monotonic() + 1_000_000) }
      print("mmio-rng: told to stop: its device is reset")
    }
    tree.text("status", read: { "filled \(filled > 0 ? "yes" : "no")\nreach ok\n\(firmware)\ninstance \(Process.epoch)\npower \(power)clocks \(clocks)links \(links).\n" })
    tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in
      if text.utf8.starts(with: "hang".utf8) { hang.withLock { $0 = true }; return }
      ask()
      // `crash standing`: once the device has answered, its interrupt up for the next host to find.
      if text.utf8.starts(with: "crash standing".utf8) { while r.load32(0x60) == 0 { sleep(until: Clock.monotonic() + 1_000_000) } }
      unsafe UnsafeMutablePointer<UInt32>(bitPattern: 0x10)!.pointee = 1
    })
    guard (try? tree.serve(export)) != nil else { throw Failed(what: "can't serve") }
    print("mmio-rng: ready")
    _ = try? dispatcher.run()
    _ = consume port
  }
}
