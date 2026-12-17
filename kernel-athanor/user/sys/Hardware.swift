// [BM] Hardware as the kernel leases it (design 05): the root lease, and windows on physical ranges that vm_map maps as Device memory.

public enum Lease {
    /// The root lease (this domain needs the HARDWARE authority) and the firmware's RSDP address (0 if it gave none).
    public static func root() throws(Status) -> Handle {
        let r = sys(Call.lease, 0)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// The firmware's RSDP address (0 if it gave none), as the root lease reports it.
    public static func rsdp() throws(Status) -> UInt64 {
        let r = sys(Call.lease, 0)
        try r.check()
        _ = sys(Call.capClose, r.r1)
        return r.r2
    }

    /// A window on `[base, base + length)` (pages) of `lease`.
    public static func window(_ lease: borrowing Handle, base: UInt64, length: UInt64) throws(Status) -> Handle {
        let r = sys(Call.lease, 1, lease.raw, base, length)
        try r.check()
        return Handle(raw: r.r1)
    }
}

public enum Window {
    /// Maps `length` bytes of `window` from `offset` into this domain (Device memory); the address.
    public static func map(_ window: borrowing Handle, offset: UInt64 = 0, length: UInt64, writable: Bool = true) throws(Status) -> UInt64 {
        let r = sys(Call.vmMap, Process.own, window.raw, offset, length, 0, writable ? Prot.read | Prot.write : Prot.read)
        try r.check()
        return r.r1
    }
}

/// A device register read or written as one access of its width (a byte-wise `load32` would be four reads).
@inline(never) public func mmioRead32(_ address: UInt64) -> UInt32 {
    guard let p = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(address)) else { return 0 }
    return unsafe p.pointee
}
@inline(never) public func mmioWrite32(_ address: UInt64, _ value: UInt32) {
    guard let p = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(address)) else { return }
    unsafe p.pointee = value
}
@inline(never) public func mmioRead64(_ address: UInt64) -> UInt64 {
    UInt64(mmioRead32(address)) | UInt64(mmioRead32(address + 4)) << 32
}

/// Reads from Device memory at any alignment, as aligned 32-bit reads: a device mapping faults on an access that is not aligned to its
/// width (and the compiler merges neighbouring byte loads into one wide one), so tables read through a window go through these.
public func deviceRead8(_ address: UInt64) -> UInt64 { UInt64(mmioRead32(address & ~3) >> UInt32((address & 3) * 8) & 0xff) }
public func deviceRead32(_ address: UInt64) -> UInt64 {
    if address & 3 == 0 { return UInt64(mmioRead32(address)) }
    return deviceRead8(address) | deviceRead8(address + 1) << 8 | deviceRead8(address + 2) << 16 | deviceRead8(address + 3) << 24
}
public func deviceRead64(_ address: UInt64) -> UInt64 { deviceRead32(address) | deviceRead32(address + 4) << 32 }
