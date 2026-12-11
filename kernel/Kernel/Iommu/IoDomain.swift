import CKernel
import PageTables

/// What the IOMMU drivers share (K12): a claimed device's translation
/// domain, its I/O virtual address allocator and its page tables, whose
/// formats differ only in their bits (VT-d second-level tables, AMD-Vi
/// host page tables, SMMU stage-1 VMSA tables, RISC-V Sv39/Sv48 first-
/// stage tables; all 512 entries of 64 bits and 4 KiB pages; addresses in
/// bits 51:12, RISC-V's as a PPN in bits 53:10). The unit-specific parts
/// (making a table write visible, invalidating the IOTLB) dispatch on
/// `kind`; each arch compiles its own drivers.
enum IommuKind: UInt8 {
    case vtd
    case amd
    case smmu
    case smmuV2  // its tables are SMMUv3's (VMSA stage 1)
    case riscv   // Sv39/Sv48
}

struct IoDomain: ~Copyable {
    let kind: IommuKind
    /// The unit's record (its kind's).
    let unit: UInt64
    let domainId: UInt16
    /// The device: bus << 8 | device << 3 | function.
    let deviceId: UInt16
    let root: UInt64  // physical
    let levels: Int
    /// Bits of I/O address translated (at most 12 + 9 x levels; SMMUv2
    /// units may take fewer, such as the Q8B's 36).
    let inputBits: UInt64
    /// Driver data (SMMUv3: the context descriptor's page; SMMUv2: the
    /// bank and stream match entries).
    var extra: UInt64 = 0
    /// SMMUv3: the named component claimed (its IORT node's offset; 0 for
    /// a PCI device, `deviceId`), D146.
    var named: UInt32 = 0
    /// Guards `used`, `tables` and the tables' entries. A Mutex (D221's):
    /// only syscalls take it (bti_create, bti_pin, pmt_unpin,
    /// bti_release_quarantine, a supply's ending), with interrupts on, so a
    /// pin's long unmap is a long syscall, not a CPU masked. Never under a
    /// unit's lock, which a fault interrupt takes: domain -> unit.
    let lock: Mutex
    /// Allocated IOVA ranges, sorted by base.
    var used = UniqueArray<IovaRange>()
    /// Table pages (freed with the domain).
    var tables = UniqueArray<UInt64>()
}

struct IovaRange {
    var base: UInt64
    var size: UInt64
}

typealias IoDomainPointer = Record<IoDomain>

enum IoDomains {
    /// RISC-V: every IOMMU so far has Svpbmt (uncached BTIs map NC).
    nonisolated(unsafe) static var riscvPageBasedMemoryTypes = false

    /// A domain record with an empty root table, or nil.
    static func make(_ kind: IommuKind, unit: UInt64, id: UInt16, deviceId: UInt16, levels: Int,
                     inputBits: UInt64? = nil) -> IoDomainPointer? {
        guard let root = zeroedPage() else { return nil }
        guard let lock = Mutex(fallible: ()) else {
            pmm.free(root)
            return nil
        }
        guard let record = Iommus.allocateRecord(IoDomain(
            kind: kind, unit: unit, domainId: id, deviceId: deviceId, root: root, levels: levels,
            inputBits: inputBits ?? UInt64(12 + 9 * levels), lock: lock)) else {
            pmm.free(root)
            return nil
        }
        let domain = IoDomainPointer(address: record)
        domain.pointee.tables.append(root)
        wrote(domain, root, KernelLayout.pageSize)
        return domain
    }

    /// Frees the tables and the record (no device points at them; the
    /// driver frees the id).
    static func free(_ domain: IoDomainPointer) {
        for i in 0..<domain.pointee.tables.count { pmm.free(domain.pointee.tables[i]) }
        let raw = unsafe UnsafeMutablePointer<IoDomain>(bitPattern: UInt(domain.address))!
        unsafe raw.deinitialize(count: 1)
        unsafe heap.free(UnsafeMutableRawPointer(raw))
    }

    /// A zeroed page for tables (PMM, state mmu), or nil.
    static func zeroedPage() -> UInt64? {
        guard let phys = pmm.allocatePage(.mmu) else { return nil }
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(KernelLayout.physmap(phys)))!
            .initializeMemory(as: UInt8.self, repeating: 0, count: Int(KernelLayout.pageSize))
        return phys
    }

    // MARK: IOVAs

    /// `size` bytes of I/O virtual addresses inside [low, high), first fit
    /// from 1 MiB (address 0 stays unmapped), or at `fixed`: NO_MEMORY if
    /// there is no room, ALREADY_BOUND if `fixed` overlaps a reserved
    /// range, INVALID_ARGS for no bytes.
    static func reserve(_ domain: IoDomainPointer, at fixed: UInt64? = nil, size: UInt64,
                        low: UInt64 = 0, high: UInt64 = .max) throws(Status) -> UInt64 {
        guard size > 0 else { throw .invalidArgs }
        let limit = min(high, 1 << domain.pointee.inputBits)
        return try domain.pointee.lock.withLock { () throws(Status) -> UInt64 in
            var candidate = fixed ?? max(low, 0x10_0000)
            var index = 0
            while index < domain.pointee.used.count {
                // A reserved range ends inside the domain's width: no overflow.
                let r = domain.pointee.used[index]
                if r.base + r.size <= candidate { index += 1; continue }
                let (end, over) = candidate.addingReportingOverflow(size)
                if !over, end <= r.base { break }
                guard fixed == nil else { throw .alreadyBound }
                candidate = r.base + r.size
                index += 1
            }
            let (end, over) = candidate.addingReportingOverflow(size)
            guard !over, end <= limit else { throw .noMemory }
            domain.pointee.used.insert(IovaRange(base: candidate, size: size), at: index)
            return candidate
        }
    }

    static func release(_ domain: IoDomainPointer, iova: UInt64) {
        domain.pointee.lock.withLock {
            for i in 0..<domain.pointee.used.count where domain.pointee.used[i].base == iova {
                _ = domain.pointee.used.remove(at: i)
                return
            }
        }
    }

    /// Whether [base, base + size) is pages inside `bits` of address, not
    /// wrapping: what an identity range must be (iommu_create's descriptors
    /// are checked with the unit's width; zero bytes are refused there).
    static func fits(_ base: UInt64, _ size: UInt64, bits: UInt64) -> Bool {
        let (end, over) = base.addingReportingOverflow(size)
        return !over && end <= 1 << bits && base % KernelLayout.pageSize == 0 && size % KernelLayout.pageSize == 0
    }

    /// Memory the device may still be using at its own address (VT-d
    /// RMRRs, AMD-Vi unity ranges, IORT RMRs, the MSI doorbells), reserved
    /// and mapped writable, at a claim, before any pin: every range already
    /// reserved then is such a range, so where this one overlaps them only
    /// the gaps are added (firmware's ranges overlap: an AMD-Vi range for
    /// every device and one for this one). No bytes: nothing. INVALID_ARGS
    /// for a range that isn't pages inside the domain's width.
    static func identityMap(_ domain: IoDomainPointer, _ base: UInt64, _ size: UInt64) throws(Status) {
        guard size > 0 else { return }
        guard fits(base, size, bits: domain.pointee.inputBits) else { throw .invalidArgs }
        let end = base + size
        var at = base
        while at < end {
            // The first reserved range ending past `at`, if it starts before `end`.
            let next = domain.pointee.lock.withLock { () -> IovaRange? in
                for i in 0..<domain.pointee.used.count {
                    let r = domain.pointee.used[i]
                    if r.base + r.size > at { return r.base < end ? r : nil }
                }
                return nil
            }
            if let r = next, r.base <= at {
                at = min(end, r.base + r.size)
                continue
            }
            let gapEnd = next?.base ?? end
            _ = try reserve(domain, at: at, size: gapEnd - at)
            while at < gapEnd {
                try map(domain, iova: at, phys: at, write: true)
                at += KernelLayout.pageSize
            }
        }
    }

    // MARK: Page tables

    private static var addressMask: UInt64 { 0x000F_FFFF_FFFF_F000 }

    private static func present(_ kind: IommuKind, _ entry: UInt64) -> Bool {
        kind == .vtd ? entry & 3 != 0 : entry & 1 != 0
    }

    /// The next table's physical address in a directory entry.
    private static func next(_ kind: IommuKind, _ entry: UInt64) -> UInt64 {
        kind == .riscv ? ((entry >> 10) & ((1 << 44) - 1)) << 12 : entry & addressMask
    }

    /// RISC-V leaves: V, R, U (the IOMMU's requests are unprivileged), A;
    /// W and D to write (A and D preset: no hardware updates needed).
    private static var riscvPage: UInt64 { 1 | 1 << 1 | 1 << 4 | 1 << 6 }

    /// SMMU stage-1 leaf attributes: AF, not global (ASID-tagged), inner
    /// shareable, AP[1] set (the SMMU's transactions are unprivileged),
    /// AP[2] for read only; MAIR index 0 (normal write-back) or, uncached,
    /// 1 (normal non-cacheable), as the drivers program MAIR.
    private static var smmuPage: UInt64 { 3 | 1 << 10 | 1 << 11 | 3 << 8 | 1 << 6 }

    /// A table entry pointing at the next level's table (`level` is the
    /// level of the table holding it); permissions are the leaves'.
    private static func directory(_ kind: IommuKind, _ next: UInt64, level: Int) -> UInt64 {
        switch kind {
        case .vtd: return next | 3                                            // read, write
        case .amd: return next | 1 | UInt64(level - 1) << 9 | 1 << 61 | 1 << 62  // PR, next level, IR, IW
        case .smmu, .smmuV2: return next | 3                                       // a table
        case .riscv: return (next >> 12) << 10 | 1                                   // V only: a pointer
        }
    }

    private static func leaf(_ kind: IommuKind, _ phys: UInt64, write: Bool, cached: Bool) -> UInt64 {
        switch kind {
        case .vtd: return phys | 1 | (write ? 2 : 0)
        case .amd: return phys | 1 | 1 << 61 | (write ? 1 << 62 : 0)  // next level 0: a page
        case .smmu, .smmuV2: return phys | smmuPage | (write ? 0 : 1 << 7) | (cached ? 0 : 1 << 2)
        case .riscv:
            // Svpbmt NC for an uncached BTI where the IOMMU has it.
            let pbmt: UInt64 = !cached && IoDomains.riscvPageBasedMemoryTypes ? 1 << 61 : 0
            return (phys >> 12) << 10 | riscvPage | (write ? 1 << 2 | 1 << 7 : 0) | pbmt
        }
    }

    /// Where `iova`'s leaf entry is (the domain's lock held): its physical
    /// address, or, where a directory entry is missing (and not made, or
    /// can't be), the bytes of I/O address that entry would cover.
    private enum Leaf {
        case entry(UInt64)
        case absent(span: UInt64)
    }

    private static func leafEntry(_ domain: IoDomainPointer, _ iova: UInt64, making: Bool) -> Leaf {
        let kind = domain.pointee.kind
        var table = domain.pointee.root
        for level in stride(from: domain.pointee.levels, to: 1, by: -1) {
            let shift = UInt64(12 + 9 * (level - 1))
            let at = table + ((iova >> shift) & 0x1FF) * 8
            let slot = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(at)))!
            if unsafe !present(kind, slot.pointee) {
                guard making, let new = zeroedPage() else { return .absent(span: 1 << shift) }
                domain.pointee.tables.append(new)
                wrote(domain, new, KernelLayout.pageSize)
                unsafe slot.pointee = directory(kind, new, level: level)
                wrote(domain, at, 8)
            }
            table = unsafe next(kind, slot.pointee)
        }
        return .entry(table + ((iova >> 12) & 0x1FF) * 8)
    }

    private static func set(_ domain: IoDomainPointer, entry: UInt64, to value: UInt64) {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(entry)))!.pointee = value
        wrote(domain, entry, 8)
    }

    /// Maps one page (read, and write if asked). `cached` false gives the
    /// device's accesses normal non-cacheable attributes where the format
    /// carries them (SMMU: a non-coherent device's BTI).
    static func map(_ domain: IoDomainPointer, iova: UInt64, phys: UInt64, write: Bool,
                    cached: Bool = true) throws(Status) {
        let kind = domain.pointee.kind
        try domain.pointee.lock.withLock { () throws(Status) in
            guard case .entry(let entry) = leafEntry(domain, iova, making: true) else { throw .noMemory }
            set(domain, entry: entry, to: leaf(kind, phys, write: write, cached: cached))
        }
        #if arch(x86_64)
        // VT-d's caching mode and AMD-Vi's NpCache: the unit caches
        // not-present entries too (an emulated one, which shadows the
        // tables, learns of a map only so); one left stale faults the
        // device, and exposes nothing.
        if kind == .vtd ? VtdUnitPointer(address: domain.pointee.unit).pointee.cachingMode
                        : kind == .amd && AmdviUnitPointer(address: domain.pointee.unit).pointee.cachesNotPresent {
            _ = invalidate(domain)
        }
        #endif
    }

    /// Unmaps [iova, iova+size) and invalidates the domain's IOTLB: when it
    /// returns, the device can't reach those pages. Walks only the tables
    /// that exist: a missing directory entry's span is skipped whole.
    static func unmap(_ domain: IoDomainPointer, iova: UInt64, size: UInt64) -> Bool {
        domain.pointee.lock.withLock {
            let (end, over) = iova.addingReportingOverflow(size)
            let last = over ? UInt64.max : end
            var at = iova
            while at < last {
                switch leafEntry(domain, at, making: false) {
                case .entry(let entry):
                    set(domain, entry: entry, to: 0)
                    at += KernelLayout.pageSize
                case .absent(let span):
                    let (next, past) = (at & ~(span - 1)).addingReportingOverflow(span)
                    if past { return }
                    at = next
                }
            }
        }
        return invalidate(domain)
    }

    /// The physical page `iova` is mapped to, or nil (self-tests).
    static func lookup(_ domain: IoDomainPointer, _ iova: UInt64) -> UInt64? {
        let kind = domain.pointee.kind
        return domain.pointee.lock.withLock { () -> UInt64? in
            guard case .entry(let at) = leafEntry(domain, iova, making: false) else { return nil }
            let entry = unsafe UnsafePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(at)))!.pointee
            return present(kind, entry) ? next(kind, entry) : nil
        }
    }

    /// Aborts the domain (D169): its root table is zeroed, so nothing is
    /// translated and every access the device makes faults in the IOMMU (the
    /// unit logs it), and the cached translations go. When it returns the
    /// device can't reach a page it could before. The domain stays attached
    /// (`Iommus.detach` blocks it for good, and frees it, at the BTI's end);
    /// the IOVA ranges stay allocated, the tables stay for `unmap` to find
    /// them empty. Every unit's tables are 512 entries a page with no
    /// translation where an entry is zero (VT-d, AMD-Vi, SMMU, RISC-V), so
    /// one routine serves them all.
    static func abort(_ domain: IoDomainPointer) -> Bool {
        domain.pointee.lock.withLock {
            unsafe UnsafeMutableRawPointer(bitPattern: UInt(KernelLayout.physmap(domain.pointee.root)))!
                .initializeMemory(as: UInt8.self, repeating: 0, count: Int(KernelLayout.pageSize))
            wrote(domain, domain.pointee.root, KernelLayout.pageSize)
        }
        return invalidate(domain)
    }

    // MARK: Unit-specific

    /// The CPU wrote [phys, phys+size) of a table.
    private static func wrote(_ domain: IoDomainPointer, _ phys: UInt64, _ size: UInt64) {
        #if arch(x86_64)
        if domain.pointee.kind == .vtd { VtdUnitPointer(address: domain.pointee.unit).flushTables(phys, size) }
        // AMD-Vi page walks snoop the CPU's caches.
        #elseif arch(arm64)
        if domain.pointee.kind == .smmuV2 {
            SmmuV2UnitPointer(address: domain.pointee.unit).flushTables(phys, size)
        } else {
            SmmuUnitPointer(address: domain.pointee.unit).flushTables(phys, size)
        }
        #endif
        // RISC-V IOMMUs' walks are coherent (no capability says otherwise).
    }

    /// The domain's cached translations go: false if the unit didn't say
    /// they had.
    static func invalidate(_ domain: IoDomainPointer) -> Bool {
        #if arch(x86_64)
        switch domain.pointee.kind {
        case .vtd:
            let unit = VtdUnitPointer(address: domain.pointee.unit)
            return unit.pointee.lock.withLock {
                Iommus.completed { () throws(Status) in
                    try unit.invalidateIotlbLocked(domain: domain.pointee.domainId)
                }
            }
        case .amd:
            return AmdviUnitPointer(address: domain.pointee.unit).invalidatePages(domain: domain.pointee.domainId)
        case .smmu, .smmuV2, .riscv:
            return false  // no such domain here
        }
        #elseif arch(arm64)
        if domain.pointee.kind == .smmuV2 {
            return SmmuV2UnitPointer(address: domain.pointee.unit).invalidateBank(Int(domain.pointee.domainId))
        }
        return SmmuUnitPointer(address: domain.pointee.unit).invalidateAsid(domain.pointee.domainId)
        #elseif arch(riscv64)
        return RiscvIommuUnitPointer(address: domain.pointee.unit).invalidateDomain(domain.pointee.domainId)
        #endif
    }
}

/// What Dma.swift calls: claiming and releasing devices, whatever the unit.
enum Iommus {
    /// `id` is bti_create's: a PCI requester id (bus << 8 | device << 3 |
    /// function; an SMMUv3 maps it to a stream id through the IORT), on an
    /// SMMUv3 with bit 32 set a named component by its IORT node's offset
    /// (D146), or on an SMMUv2 stream match pairs (SmmuV2.attach).
    static func attach(_ kind: IommuKind, unit: UInt64, id: UInt64) throws(Status) -> IoDomainPointer {
        #if arch(x86_64)
        guard id <= 0xFFFF else { throw .outOfRange }
        switch kind {
        case .vtd: return try Vtd.attach(VtdUnitPointer(address: unit), bdf: UInt16(id))
        case .amd: return try Amdvi.attach(AmdviUnitPointer(address: unit), deviceId: UInt16(id))
        case .smmu, .smmuV2, .riscv: throw .notSupported
        }
        #elseif arch(arm64)
        if kind == .smmuV2 { return try SmmuV2.attach(SmmuV2UnitPointer(address: unit), streams: id) }
        if id >> 32 == 1 { return try SmmuV3.attach(SmmuUnitPointer(address: unit), named: UInt32(truncatingIfNeeded: id)) }
        guard id <= 0xFFFF else { throw .outOfRange }
        return try SmmuV3.attach(SmmuUnitPointer(address: unit), requesterId: UInt16(id))
        #elseif arch(riscv64)
        guard id <= 0xFFFF else { throw .outOfRange }
        return try RiscvIommus.attach(RiscvIommuUnitPointer(address: unit), requesterId: UInt16(id))
        #endif
    }

    /// Blocks the device and frees its domain. False if the unit didn't
    /// confirm the block: the domain, its tables and its id are kept, as
    /// the unit may still walk them.
    static func detach(_ domain: IoDomainPointer) -> Bool {
        #if arch(x86_64)
        switch domain.pointee.kind {
        case .vtd: return Vtd.detach(domain)
        case .amd: return Amdvi.detach(domain)
        case .smmu, .smmuV2, .riscv: return false  // no such domain here
        }
        #elseif arch(arm64)
        if domain.pointee.kind == .smmuV2 { return SmmuV2.detach(domain) }
        return SmmuV3.detach(domain)
        #elseif arch(riscv64)
        return RiscvIommus.detach(domain)
        #endif
    }

    /// A claim that failed after its entry was written, which the driver
    /// put back as it was: `confirmed` if the unit said it had dropped what
    /// it cached of the claim. Then the domain goes as a detach frees it;
    /// if not, the unit may still walk its tables, so the domain, its
    /// tables, id and driver pages are kept for good, and that is said.
    static func undoClaim(_ domain: IoDomainPointer, confirmed: Bool) {
        guard confirmed else {
            keptClaims.wrappingAdd(1, ordering: .relaxed)
            if let console = panicConsole {
                console.write("iommu: a failed claim of device ")
                console.write(hex: UInt64(domain.pointee.deviceId))
                console.write(" wasn't confirmed undone: its domain is kept\n")
            }
            return
        }
        #if arch(x86_64)
        switch domain.pointee.kind {
        case .vtd: Vtd.free(domain)
        case .amd: Amdvi.free(domain)
        case .smmu, .smmuV2, .riscv: break
        }
        #elseif arch(arm64)
        if domain.pointee.kind == .smmu { SmmuV3.free(domain) }
        #elseif arch(riscv64)
        RiscvIommus.free(domain)
        #endif
    }

    static func unbind(_ kind: IommuKind, unit: UInt64) {
        #if arch(x86_64)
        switch kind {
        case .vtd: Vtd.unbind(unit)
        case .amd: Amdvi.unbind(unit)
        case .smmu, .smmuV2, .riscv: break
        }
        #elseif arch(arm64)
        if kind == .smmuV2 { SmmuV2.unbind(unit) } else { SmmuV3.unbind(unit) }
        #elseif arch(riscv64)
        RiscvIommus.unbind(unit)
        #endif
    }

    /// Faults every unit has recorded (self-test).
    static func faultsCounted() -> UInt64 {
        #if arch(x86_64)
        return Vtd.faultsCounted() + Amdvi.faultsCounted()
        #elseif arch(arm64)
        return SmmuV3.faultsCounted() + SmmuV2.faultsCounted()
        #elseif arch(riscv64)
        return RiscvIommus.faultsCounted()
        #endif
    }

    /// The first unit the firmware describes, for the self-test's user
    /// side (a driver reads the ACPI tables itself): its type and registers.
    static func firstUnit() -> (type: UInt32, base: UInt64)? {
        #if arch(x86_64)
        if Dmar.count > 0 { return (UInt32(CROI_IOMMU_TYPE_INTEL), Dmar.units[0].registerBase) }
        if Ivrs.count > 0 { return (UInt32(CROI_IOMMU_TYPE_AMD), Ivrs.units[0].registerBase) }
        #elseif arch(arm64)
        if Iort.smmuCount > 0 { return (UInt32(CROI_IOMMU_TYPE_ARM_SMMU), Iort.smmus[0].registerBase) }
        #elseif arch(riscv64)
        if Rimt.count > 0, let base = Rimt.registerBase(0) { return (UInt32(CROI_IOMMU_TYPE_RISCV), base) }
        #endif
        return nil
    }

    /// The name the self-test prints.
    static var firstUnitName: StaticString {
        #if arch(x86_64)
        return Dmar.count > 0 ? "VT-d" : "AMD-Vi"
        #elseif arch(arm64)
        return "SMMUv3"
        #else
        return "RISC-V IOMMU"
        #endif
    }
}
