import CroiRuntime

/// DMA objects (K9e) as a driver host uses them (V2 item 7c). A PMT keeps
/// its BTI until the PMT goes, so a driver may close its BTI's last handle
/// while memory is still pinned and unpin afterwards: pmt_unpin closes the
/// PMT's handle after the unpin, and that close takes the BTI's lock
/// (the kernel panicked on the freed BTI's lock when the unpin dropped
/// the last reference). Through the stub IOMMU, so on every machine.
enum DmaSuite {
    static func run() {
        let root = Handle(adopting: td_startup_take(croi_pa_hnd(UInt32(CROI_PA_RESOURCE), 0)))
        unpinAfterTheBTI(root)
        aBusOffsetMovesDeviceAddresses(root)
        noWaitRefusesAPagersPages(root)
        print("swift: dma passed")
    }

    static func unpinAfterTheBTI(_ root: borrowing Handle) {
        let system = InterruptSuite.resource(root, UInt32(CROI_RSRC_KIND_SYSTEM), UInt64(CROI_RSRC_SYSTEM_IOMMU_BASE), 1)
        var desc: UInt8 = 0
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_IOMMU_CREATE, system.arg, UInt64(CROI_IOMMU_TYPE_STUB), Sys.address(&desc), 1,
                       Sys.address(&raw)) == 0, "the stub IOMMU")
        let iommu = Handle(adopting: raw)
        // A handle without OP_CHILDREN can't claim a device.
        let reduced = Handle(adopting: ChannelSuite.duplicate(iommu, UInt32(CROI_RIGHT_DUPLICATE | CROI_RIGHT_TRANSFER)))
        check(Sys.call(CROI_SYS_BTI_CREATE, reduced.arg, 0, 0x7C, Sys.address(&raw)) == Status.accessDenied,
              "bti_create needs OP_CHILDREN on the IOMMU")
        _ = consume reduced
        check(Sys.call(CROI_SYS_BTI_CREATE, iommu.arg, 0, 0x7C, Sys.address(&raw)) == 0, "a BTI")
        let bti = Handle(adopting: raw)
        let vmo = Handle(vmo: 2 * pageSize)
        var addresses: (UInt64, UInt64) = (0, 0)
        var pmt: UInt32 = 0
        let rw = UInt64(CROI_BTI_PERM_READ | CROI_BTI_PERM_WRITE)
        check(Sys.call(CROI_SYS_BTI_PIN, bti.arg | rw << 32, vmo.arg | 2 << 32, 0, 2 * pageSize,
                       Sys.address(&addresses), Sys.address(&pmt)) == 0 && addresses.0 != 0, "two pages pinned")
        _ = consume bti  // its last handle, with the PMT live
        check(Sys.call(CROI_SYS_PMT_UNPIN, UInt64(pmt)) == 0, "unpinned after the BTI's last handle closed")
        check(croi_handle_close(pmt) == Status.badHandle, "pmt_unpin consumed its handle")
        // The BTI, its PMT and the VMO's pin all go: the harness checks nothing is left.
        _ = consume iommu
    }

    /// D182: without an IOMMU a page's device address is its physical
    /// address less the BTI's bus offset. Pinned once with none, the page's
    /// address is physical; with a window around it and an offset of the
    /// window's base, the same page pins at its distance into the window.
    /// The offset changes only with nothing pinned, never past the window's
    /// base, and not without a window.
    static func aBusOffsetMovesDeviceAddresses(_ root: borrowing Handle) {
        let system = InterruptSuite.resource(root, UInt32(CROI_RSRC_KIND_SYSTEM), UInt64(CROI_RSRC_SYSTEM_IOMMU_BASE), 1)
        var desc: UInt8 = 0
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_IOMMU_CREATE, system.arg, UInt64(CROI_IOMMU_TYPE_STUB), Sys.address(&desc), 1,
                       Sys.address(&raw)) == 0, "the stub IOMMU")
        let iommu = Handle(adopting: raw)
        check(Sys.call(CROI_SYS_BTI_CREATE, iommu.arg, 0, 0x7D, Sys.address(&raw)) == 0, "a BTI")
        let bti = Handle(adopting: raw)
        let vmo = Handle(vmo: pageSize)
        let rw = UInt64(CROI_BTI_PERM_READ | CROI_BTI_PERM_WRITE)
        func pin() -> (address: UInt64, pmt: UInt32)? {
            var address: UInt64 = 0
            var pmt: UInt32 = 0
            guard Sys.call(CROI_SYS_BTI_PIN, bti.arg | rw << 32, vmo.arg | 1 << 32, 0, pageSize, Sys.address(&address),
                           Sys.address(&pmt)) == 0 else { return nil }
            return (address, pmt)
        }
        func set(_ base: UInt64, _ size: UInt64, _ offset: UInt64) -> Int64 {
            var p = croi_bti_properties_t(address_bits: 64, memory_type: UInt32(CROI_BTI_MEMORY_COHERENT),
                                          window_base: base, window_size: size, bus_offset: offset)
            return Sys.call(CROI_SYS_BTI_SET_PROPERTIES, bti.arg, Sys.address(&p))
        }
        guard let first = pin() else {
            check(false, "a page pinned with no offset")
            return
        }
        let physical = first.address
        // A 2 MiB window around the page, its base the offset.
        let base = physical & ~UInt64(0x1F_FFFF)
        check(set(base, 0x20_0000, base) == Status.badState, "the offset doesn't change while a page is pinned")
        check(Sys.call(CROI_SYS_PMT_UNPIN, UInt64(first.pmt)) == 0, "unpinned")
        check(set(base, 0x20_0000, base + pageSize) == Status.invalidArgs, "an offset past the window's base is refused")
        check(set(0, 0, pageSize) == Status.invalidArgs, "an offset needs a window")
        check(set(base, 0x20_0000, base) == 0, "a window and its base as the offset")
        if let second = pin() {
            check(second.address == physical - base, "the page's device address is its distance into the window")
            check(Sys.call(CROI_SYS_PMT_UNPIN, UInt64(second.pmt)) == 0, "unpinned again")
        } else {
            check(false, "the page pins inside the window")
        }
        _ = consume bti
        _ = consume iommu
    }

    /// bti_pin's NO_WAIT: a page of a pager's VMO that isn't there is
    /// SHOULD_WAIT, without a request (the option's own checks; the kernel's
    /// self-test covers what is left behind).
    static func noWaitRefusesAPagersPages(_ root: borrowing Handle) {
        let system = InterruptSuite.resource(root, UInt32(CROI_RSRC_KIND_SYSTEM), UInt64(CROI_RSRC_SYSTEM_IOMMU_BASE), 1)
        var desc: UInt8 = 0
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_IOMMU_CREATE, system.arg, UInt64(CROI_IOMMU_TYPE_STUB), Sys.address(&desc), 1,
                       Sys.address(&raw)) == 0, "the stub IOMMU")
        let iommu = Handle(adopting: raw)
        check(Sys.call(CROI_SYS_BTI_CREATE, iommu.arg, 0, 0x7E, Sys.address(&raw)) == 0, "a BTI")
        let bti = Handle(adopting: raw)
        check(Sys.call(CROI_SYS_PAGER_CREATE, 0, Sys.address(&raw)) == 0, "a pager")
        let pager = Handle(adopting: raw)
        check(Sys.call(CROI_SYS_PORT_CREATE, 0, Sys.address(&raw)) == 0, "a port")
        let port = Handle(adopting: raw)
        check(Sys.call(CROI_SYS_PAGER_CREATE_VMO, pager.arg, 0, port.arg, 1, pageSize, Sys.address(&raw)) == 0,
              "a pager's VMO")
        let vmo = Handle(adopting: raw)
        var address: UInt64 = 0
        var pmt: UInt32 = 0
        let options = UInt64(CROI_BTI_PERM_READ) | UInt64(CROI_BTI_NO_WAIT)
        check(Sys.call(CROI_SYS_BTI_PIN, bti.arg | options << 32, vmo.arg | 1 << 32, 0, pageSize,
                       Sys.address(&address), Sys.address(&pmt)) == Status.shouldWait,
              "NO_WAIT refuses a page its pager would supply")
        _ = consume vmo
        _ = consume port
        _ = consume pager
        _ = consume bti
        _ = consume iommu
    }
}
