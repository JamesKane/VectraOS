// SPDX-License-Identifier: BSD-3-Clause

// The root lease as it is handed on (pci(3)): from userboot, which takes it from the kernel, to the launcher, and from the launcher to
// devmgr, each keeping none. The lease goes as a handle of the program's own kind (`user0`, argument 1), with where the firmware's tables
// are beside it, since only a program with the hardware authority can ask the kernel for that.
import Sys

@frozen public struct RootLease: ~Copyable {
    public var handle: Handle
    /// The firmware's RSDP address, 0 if it gave none.
    public var rsdp: UInt64

    static let argument: UInt32 = 1
    static let word: StaticString = "rsdp"

    public init(handle: consuming Handle, rsdp: UInt64) { self.handle = handle; self.rsdp = rsdp }

    /// A root lease from the kernel: this domain needs the hardware authority.
    public static func fromKernel() throws(Status) -> RootLease {
        let r = sys(Call.lease, 0)
        try r.check()
        return RootLease(handle: Handle(raw: r.r1), rsdp: r.r2)
    }

    /// The one this program was started with, taken; nil if it was given none.
    public static func taken(_ started: Startup) -> RootLease? {
        guard let handle = started.take(HandleType.user0, argument: argument) else { return nil }
        var rsdp: UInt64 = 0
        for n in started.names {
            let w = Framebuffer.words(n)
            if w.count == 2, Framebuffer.same(w[0], word), let v = UInt64(w[1], radix: 16) { rsdp = v }
        }
        return RootLease(handle: handle, rsdp: rsdp)
    }

    /// Gives it to the program in `domain`, not yet started, by its startup `block` (after the block's mounts); the giver has it no longer.
    public consuming func give(to domain: UInt64, into block: inout StartupBuilder) throws(Status) {
        let r = sys(Call.capCopy, handle.raw, (Rights.grant | Rights.inspect | Rights.manage).bits, domain)
        try r.check()
        block.add(HandleType.user0, argument: Self.argument, raw: r.r1)
        block.names.append("rsdp " + String(rsdp, radix: 16))
    }
}
