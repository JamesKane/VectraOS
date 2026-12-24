// [BM] Every virtio input function this program was handed (pci(3)), each driven by the shared driver (drivers/input/virtio-input/lib), with one
// Wait_Set over their Lines: radharc's input, and inputprobe's.
import DriverHost
import Sys
import VirtioInput

final class InputHub {
    private(set) var devices: [VirtioInput] = []
    /// The core each device's message vector was steered to; nil for one on a pin.
    private var cores: [UInt64?] = []
    private let set: Handle
    /// A device's pin is another program's (one Line to an interrupt, and PCI's pins are shared): the hub looks at the devices every 2 ms as well.
    private var polled = false

    static func isInput(_ f: GrantedFunction) -> Bool { f.vendor == 0x1af4 && (f.device == 0x1052 || f.device == 0x1012) }

    /// Whether nothing but the functions handed over can be reached (`confined`), if it was asked.
    private(set) var confined = true

    init(checking: Bool = false) throws(Status) {
        set = try WaitSet.create()
        for f in DeviceResources.functions where Self.isInput(f) {
            var resources = DeviceResources(f)
            if checking, !resources.confined() { confined = false }
            let d = try VirtioInput(&resources)
            if let irq = d.interrupt {
                try WaitSet.watch(set, irq.handle, mask: 1, cookie: UInt64(devices.count))
            } else {
                guard d.interruptFailure == .busy else { throw d.interruptFailure ?? .notFound }
                polled = true
            }
            if case .message(_, _, let core) = f.interrupt { cores.append(core) } else { cores.append(nil) }
            try d.start()
            devices.append(d)
        }
    }

    /// The devices on message lines (MSI-X or MSI).
    var messaged: Int { cores.reduce(0) { $0 + ($1 == nil ? 0 : 1) } }

    /// The message lines that have taken an interrupt, and whether each was taken on the core the kernel steered it to.
    func steering() -> (taken: Int, asSteered: Bool) {
        var taken = 0, ok = true
        for (i, d) in devices.enumerated() {
            guard let core = cores[i], let irq = d.interrupt, let info = try? Line.info(irq.handle), info.count > 0,
                  let detail = try? Line.detail(irq.handle) else { continue }
            taken += 1
            if detail.core != core { ok = false }
        }
        return (taken, ok)
    }

    /// Waits for an interrupt, then takes every event every device has written: the device's index and the event.
    func next() throws(Status) -> [(device: Int, event: InputEvent)] {
        var events = Events()
        do throws(Status) {
            try WaitSet.wait(set, into: &events, deadline: polled ? UInt64(Clock.monotonic() + 2_000_000) : 0)
        } catch { guard polled, error == .timedOut else { throw error } }
        for d in devices { d.clearCause() }
        for i in 0..<events.count { if let irq = devices[Int(events.cookie(i))].interrupt { try Line.ack(irq.handle) } }
        var out: [(device: Int, event: InputEvent)] = []
        for (i, d) in devices.enumerated() { for e in d.drain() { out.append((i, e)) } }
        return out
    }
}
