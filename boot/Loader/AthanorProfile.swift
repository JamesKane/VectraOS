// What the loader does for Athanor's kernel (arm64 and amd64), which runs flat and makes its own page tables. The loader
//   1. chooses the 8 MiB of RAM for the kernel's layout (its image, its handoff and the panic record) by lib/kernelplace's rule, and claims it before
//      anything else is allocated; it stops with a message if there is no such place;
//   2. reads the slot's kernel.elf, bootfs.img and cmdline (Slots.swift), and copies each segment of the kernel there: a static PIE is relocated, an
//      ET_EXEC has to be linked for that very place;
//   3. fills the handoff (kernel/kernel/include/handoff.h, 8-byte words at the layout + 0x10000) from ACPI: the console
//      (DBG2, then SPCR), the PSCI conduit (FADT), the GIC and its ITS (MADT), the cores' MPIDRs (MADT, this core first) and the SBSA
//      watchdog (GTDT);
//   4. exits boot services, writes the memory map's range table, cleans what the kernel reads to the point of coherency, arms the
//      watchdog, and enters the kernel (croi_arch_enter_flat): on arm64 with the MMU and caches off, at the level firmware used.
// The steps follow ../Athanor-workspace's boot/stub.c, the board bring-up's loader, which this replaces.
import AcpiRoot
import BootSlot
import CEFI
import CHandoff
import CLoader
import Elf
import Fmt
import KernelPlace

/// The kernel's image, from the start of its layout (handoff.h); the handoff is at 0x10000. The rest of RAM is free, the pages around the layout too.
private let athanorImageAt: UInt64 = 0x8_0000
/// Where the image must end: the panic record is there.
private let athanorImageEnd: UInt64 = 0x7f_0000
private let athanorMagic: UInt64 = 0x3152_4f4e_4854_4100  // "\0ATHNOR1"
private let athanorMaxCores = 16
/// The range table (handoff.h, words 12 and 13) sits in the handoff's 64 KiB, after its words: [0x11000, 0x7e000); the MCFG's allocations
/// (words 48 and 49) take the page after it, and the IORT's mappings (words 46 and 47) the last page.
/// The command line (word 15) sits between the handoff's words and the range table.
private let athanorCmdlineAt: UInt64 = 0x10200
private let athanorCmdlineMax: UInt64 = 0x11000 - 0x10200 - 1
private let athanorRangeTableAt: UInt64 = 0x11000
private let athanorRangeTableBytes: UInt64 = 0x7e000 - 0x11000
private let athanorMcfgAt: UInt64 = 0x7e000
private let athanorMcfgMax = 64
private let athanorIortAt: UInt64 = 0x7f000
private let athanorIortMax = 128

/// Reads `bytes` at `offset` as a little-endian integer; 0 beyond the table, so a short table reads as absent.
private func word(_ table: RawSpan, _ offset: Int, _ width: Int) -> UInt64 {
    guard offset >= 0, offset + width <= table.byteCount else { return 0 }
    var value: UInt64 = 0
    var i = width - 1
    while i >= 0 {
        value = value << 8 | UInt64(table.load(fromByteOffset: offset + i, as: UInt8.self))
        i -= 1
    }
    return value
}

/// What the handoff takes from ACPI.
private struct Platform {
    var uart: UInt64 = 0
    var smc: UInt64 = 0
    var cores = 0
    var mpidr = InlineArray<16, UInt64>(repeating: 0)
    var gicd: UInt64 = 0
    var gicr: UInt64 = 0
    var its: UInt64 = 0
    var itsId: UInt32 = 0
    var watchdogControl: UInt64 = 0
    var watchdogRefresh: UInt64 = 0
}

/// Runs `body` over the whole table at `phys`.
@unsafe private func withTable<R>(_ phys: UInt64, _ body: (RawSpan) -> R) -> R {
    let length = unsafe withPhysical(phys, size: 8) { Int(word($0, 4, 4)) }
    return unsafe withPhysical(phys, size: length, body)
}

#if arch(arm64)
/// The cores, GIC, PSCI conduit and watchdog from the MADT, FADT and GTDT. The MADT's GICC entries give the MPIDRs (masked to
/// affinity, as the kernel compares them), in table order; the boot core, `bootMpidr`, is moved to index 0.
@unsafe private func readPlatform(_ acpi: Acpi, bootMpidr: UInt64) -> Platform {
    var platform = Platform()
    if let fadt = acpi.table("FACP") {
        // ARM boot architecture flags at 129: bit 1 says HVC is the conduit, else SMC.
        unsafe platform.smc = withTable(fadt) { $0.byteCount > 130 && word($0, 129, 2) & 2 == 0 ? 1 : 0 }
    }
    if let madt = acpi.table("APIC") {
        unsafe withTable(madt) { (t: RawSpan) in
            var p = 44
            while p + 2 <= t.byteCount, word(t, p + 1, 1) != 0 {
                switch word(t, p, 1) {
                case 0x0c: platform.gicd = word(t, p + 8, 8)                      // GIC distributor
                case 0x0e: if platform.gicr == 0 { platform.gicr = word(t, p + 4, 8) }  // redistributor range (the first)
                case 0x0f: if platform.its == 0 { platform.its = word(t, p + 8, 8); platform.itsId = UInt32(word(t, p + 4, 4)) }    // GIC ITS (the first)
                case 0x0b where word(t, p + 12, 4) & 1 != 0 && platform.cores < athanorMaxCores:   // GICC, enabled
                    platform.mpidr[platform.cores] = word(t, p + 68, 8) & 0xff00_ffffff
                    platform.cores += 1
                default: break
                }
                p += Int(word(t, p + 1, 1))
            }
        }
    }
    // The boot core is index 0: the kernel numbers cores by position in this list.
    for i in 0..<platform.cores where platform.mpidr[i] == bootMpidr {
        platform.mpidr[i] = platform.mpidr[0]
        platform.mpidr[0] = bootMpidr
        break
    }
    if let gtdt = acpi.table("GTDT") {
        unsafe withTable(gtdt) { (t: RawSpan) in
            // Platform timers: the count at 88, their offset at 92; a type-1 entry is an SBSA watchdog.
            var offset = Int(word(t, 92, 4))
            for _ in 0..<Int(word(t, 88, 4)) {
                guard offset + 28 <= t.byteCount, word(t, offset + 1, 2) != 0 else { break }
                if word(t, offset, 1) == 1, platform.watchdogControl == 0 {
                    platform.watchdogRefresh = word(t, offset + 4, 8)
                    platform.watchdogControl = word(t, offset + 12, 8)
                }
                offset += Int(word(t, offset + 1, 2))
            }
        }
    }
    return platform
}

/// The IORT's root complex mappings that reach an ITS group (lib/acpi's `Iort`), as the kernel's `MessageIds` reads them (handoff.h, words
/// 46 and 47), four words each from `at`; `its` is the MADT's first ITS's id, the one the kernel drives. Nil: no IORT.
@unsafe private func readIort(_ acpi: Acpi, its: UInt32, into at: UInt64) -> (count: Int, summary: IortSummary)? {
    guard let iort = acpi.table("IORT") else { return nil }
    let out = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(at))!
    var count = 0
    let summary = unsafe withTable(iort) { (t: RawSpan) -> IortSummary in
        Iort.rootComplexMappings(t, its: its) { (m: IortMapping) -> Bool in
            guard count < athanorIortMax else { return false }
            unsafe out[count * 4] = UInt64(m.segment) | (m.single ? 1 << 32 : 0) | (m.reaches ? 1 << 33 : 0)
            unsafe out[count * 4 + 1] = UInt64(m.inputBase) | UInt64(m.last) << 32
            unsafe out[count * 4 + 2] = UInt64(m.outputBase) | UInt64(m.its) << 32
            unsafe out[count * 4 + 3] = 0
            count += 1
            return true
        }
    }
    return (count, summary)
}

#endif

/// The MCFG's allocations (PCI Firmware 3.0 §4.1.2: 16 bytes each from offset 44), as the kernel's ECAM guard reads them (handoff.h, words
/// 48 and 49): two words each from `at`, the base and segment | start bus << 16 | end bus << 24. At most `athanorMcfgMax`; how many there
/// were, and how many were copied. Nil: no MCFG.
@unsafe private func readMcfg(_ acpi: Acpi, into at: UInt64) -> (copied: Int, found: Int)? {
    guard let mcfg = acpi.table("MCFG") else { return nil }
    let out = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(at))!
    return unsafe withTable(mcfg) { (t: RawSpan) -> (copied: Int, found: Int) in
        var copied = 0, found = 0, p = 44
        let length = min(Int(word(t, 4, 4)), t.byteCount)
        while p + 16 <= length {
            let base = word(t, p, 8), segment = word(t, p + 8, 2), start = word(t, p + 10, 1), end = word(t, p + 11, 1)
            if base != 0, start <= end {
                found += 1
                if copied < athanorMcfgMax {
                    unsafe out[copied * 2] = base
                    unsafe out[copied * 2 + 1] = segment | start << 16 | end << 24
                    copied += 1
                }
            }
            p += 16
        }
        return (copied, found)
    }
}

#if arch(arm64)
/// Straight to a PL011-compatible UART, for after boot services (the firmware's console is gone).
private func rawPut(_ uart: UInt64, _ text: StaticString) {
    for i in 0..<text.utf8CodeUnitCount {
        while croi_arch_mmio_read32(uart + 0x18) & 0x20 != 0 {}
        croi_arch_mmio_write32(uart, UInt32(unsafe text.utf8Start[i]))
    }
}
#else
/// The cores from the MADT: local APICs (type 0) and x2APICs (type 9) that are enabled, by APIC id in table order, the boot core moved to
/// index 0; the local APIC's address (the MADT's, word at 36) goes in `gicd`, where the arm64 profile keeps its GIC distributor.
@unsafe private func readPlatform(_ acpi: Acpi, bootMpidr: UInt64) -> Platform {
    var platform = Platform()
    if let madt = acpi.table("APIC") {
        unsafe withTable(madt) { (t: RawSpan) in
            platform.gicd = word(t, 36, 4)
            var p = 44
            while p + 2 <= t.byteCount, word(t, p + 1, 1) != 0 {
                switch word(t, p, 1) {
                case 0x00 where word(t, p + 4, 4) & 1 != 0 && platform.cores < athanorMaxCores:
                    platform.mpidr[platform.cores] = word(t, p + 3, 1); platform.cores += 1
                case 0x09 where word(t, p + 8, 4) & 1 != 0 && platform.cores < athanorMaxCores:
                    platform.mpidr[platform.cores] = word(t, p + 4, 4); platform.cores += 1
                default: break
                }
                p += Int(word(t, p + 1, 1))
            }
        }
    }
    for i in 0..<platform.cores where platform.mpidr[i] == bootMpidr {
        platform.mpidr[i] = platform.mpidr[0]
        platform.mpidr[0] = bootMpidr
        break
    }
    return platform
}

/// COM1, for after boot services.
private func rawPut(_ port: UInt64, _ text: StaticString) {
    for i in 0..<text.utf8CodeUnitCount {
        while croi_arch_inb(UInt16(truncatingIfNeeded: port + 5)) & 0x20 == 0 {}
        croi_arch_outb(UInt16(truncatingIfNeeded: port), unsafe text.utf8Start[i])
    }
}
#endif

/// Chooses the kernel's place from the firmware's map and claims it.
private func placeKernel(_ boot: BootServices) throws(LoaderError) -> UInt64 {
#if arch(arm64)
    var place = KernelPlace(low: .arm64)
#else
    var place = KernelPlace(low: .amd64)
#endif
    let map = try MemoryMap(boot: boot)
    map.forEach { (type: UInt32, base: UInt64, size: UInt64) in
        if type == EfiConventionalMemory { place.offer(base, size) }
    }
    guard let base = place.base else { throw .unsupported("no 8 MiB of free RAM where the kernel can run", 0) }
    guard boot.claimPages(at: base, count: KernelPlace.bytes / pageSize, type: CroiMemoryType.kernel) else {
        throw .unsupported("firmware keeps the RAM it calls free", base)
    }
    return base
}

/// Loads the kernel, fills its handoff, exits boot services and jumps. Only returns by throwing.
@unsafe func athanorBoot(
    image: EFI_HANDLE?, systemTable: UnsafeMutablePointer<EFI_SYSTEM_TABLE>, console: Console
) throws(LoaderError) -> Never {
    let boot = unsafe BootServices(systemTable.pointee.BootServices)
    boot.disableWatchdog()
    guard croi_arch_unsupported() == 0 else { throw .unsupported("CPU state left by firmware", croi_arch_unsupported()) }
    // A CPU below the baseline (D51-D53) is refused, naming what it lacks, before anything runs that assumes it.
    if let missing = unsafe Baseline.missing(nil) { throw .baseline(missing) }

    // The kernel's place, first: every allocation below could otherwise land in it.
    let athanorRam = try placeKernel(boot)

    // The kernel's ELF, each segment at its place (virtual = physical).
    let volume = try unsafe BootVolume(image: image, boot: boot)
    // The boot entry, when the volume holds a request for one (D187, D192): another system's entry is made the next boot's, and the machine resets.
    if unsafe BootEntryRequest.run(image: image, systemTable: systemTable, boot: boot, volume: volume, console: console) {
        _ = consume volume
        console.write("boot entry: resetting\n")
        boot.stall(200_000)
        unsafe Variables(systemTable.pointee.RuntimeServices).resetCold()
    }
    // The slot to start (D204): A unless the ESP has a record that says otherwise.
    let slot = unsafe Slots.choose(boot: boot, volume: volume, console: console)
    guard let file = try unsafe volume.readIntoPool(Slots.kernelPath(slot)) else {
        throw .kernel("\\croi\\kernel.elf not found")
    }
    // bootfs.img, if the ESP has one, in whatever pages are free: the kernel maps it where the handoff says.
    let bootfs = try unsafe volume.readIntoPages(Slots.bootfsPath(slot), type: CroiMemoryType.bootfs)
    let bootfsAt = bootfs?.phys ?? 0, bootfsSize = bootfs?.size ?? 0
    let cmdline = try unsafe volume.readIntoPool(Slots.cmdlinePath(slot))
    _ = consume volume  // its deinit calls firmware: it closes before ExitBootServices
    // The command line, into the handoff's page after its words, NUL-terminated, white space trimmed from the end.
    let cmdlineAt = athanorRam + athanorCmdlineAt
    var cmdlineLength = 0
    if let cmdline = unsafe cmdline {
        let text = unsafe cmdline.buffer.assumingMemoryBound(to: UInt8.self)
        var length = unsafe cmdline.size
        while length > 0, unsafe text[length - 1] <= 0x20 { length -= 1 }
        guard UInt64(length) <= athanorCmdlineMax else { throw .unsupported("the kernel command line is longer than the handoff's room", UInt64(length)) }
        let destination = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(cmdlineAt))!
        for i in 0..<length { unsafe destination[i] = text[i] }
        unsafe destination[length] = 0
        cmdlineLength = length
        unsafe boot.freePool(cmdline.buffer)
    }
    let (entry, imageEnd) = try unsafe withPhysical(UInt64(UInt(bitPattern: file.buffer)), size: file.size) {
        (bytes: RawSpan) throws(LoaderError) -> (UInt64, UInt64) in
        let elf: ElfImage
        do throws(ElfImage.Error) {
            elf = try ElfImage(parsing: bytes)
        } catch {
            throw .kernel(error.reason)
        }
        // Where it is linked: its first segment is the image's start. What is added to each of its addresses is 0 for one that cannot move.
        guard elf.base >= athanorImageAt, (elf.base - athanorImageAt) % (2 << 20) == 0 else { throw .kernel("not linked for the kernel's layout (link.ld)") }
        let moved = athanorRam &- (elf.base - athanorImageAt)
        guard elf.kind == .pie || moved == 0 else { throw .kernel("it is linked for one address (ET_EXEC), and the RAM there is not free") }
        var end: UInt64 = 0
        for i in 0..<elf.segmentCount {
            let segment = elf.segments[i]
            let at = segment.vaddr &+ moved
            guard at >= athanorRam + athanorImageAt, segment.memsz <= athanorImageEnd,
                  at + segment.memsz <= athanorRam + athanorImageEnd,
                  segment.filesz <= segment.memsz, segment.offset + segment.filesz <= UInt64(bytes.byteCount)
            else { throw .kernel("a segment is outside the kernel's layout") }
            let destination = unsafe UnsafeMutableRawPointer(bitPattern: UInt(at))!
            unsafe destination.copyMemory(from: file.buffer + Int(segment.offset), byteCount: Int(segment.filesz))
            unsafe (destination + Int(segment.filesz)).initializeMemory(
                as: UInt8.self, repeating: 0, count: Int(segment.memsz - segment.filesz))
            end = max(end, at + segment.memsz)
        }
        // Nothing for one that is linked for its place; for a static PIE each target lies in the image (ElfImage checks it).
        do throws(ElfImage.Error) {
            try elf.forEachRelocation(in: bytes) { (target, addend) throws(ElfImage.Error) in
                unsafe UnsafeMutableRawPointer(bitPattern: UInt(target &+ moved))!.storeBytes(of: addend &+ moved, as: UInt64.self)
            }
        } catch {
            throw .kernel(error.reason)
        }
        return (elf.entry &+ moved, end)
    }
    unsafe boot.freePool(file.buffer)
    console.write("bootfs: ")
    console.write(decimal: UInt64(bootfsSize))
    console.write(" bytes at ")
    console.write(hex: bootfsSize > 0 ? bootfsAt : 0)
    console.write("\n")
    console.write("kernel: layout at ")
    console.write(hex: athanorRam)
    console.write(", image to ")
    console.write(hex: imageEnd)
    console.write(", entry ")
    console.write(hex: entry)
    console.write("\n")

    // The platform, from ACPI.
    guard let acpi = unsafe Acpi(systemTable: systemTable) else { throw .unsupported("no ACPI tables", 0) }
    var uart = croi_uart_t()
    if let dbg2 = acpi.dbg2Console() { uart = dbg2 } else if let spcr = acpi.spcrConsole() { uart = spcr }
#if arch(arm64)
    guard uart.kind == CROI_UART_PL011 else { throw .unsupported("the console is not a PL011 UART (DBG2, SPCR)", UInt64(uart.kind)) }
    let frequency = croi_arch_cntfrq()
    let bootMpidr = croi_arch_mpidr() & 0xff00_ffffff
#else
    uart.base = 0x3f8                                                      // COM1 (q35, and PCs generally)
    // The TSC's rate, against firmware's own stall: the lowest of ten samples, since a stall lasts at least what was asked and whatever stops
    // the processor meanwhile (SMM, a host that runs something else) only lengthens it.
    var least = UInt64.max
    for _ in 0..<10 {
        let t0 = croi_arch_counter()
        boot.stall(2_000)
        least = min(least, croi_arch_counter() &- t0)
    }
    let frequency = least * 500
    let bootMpidr = croi_arch_mpidr() & 0xff
#endif
    let platform = unsafe readPlatform(acpi, bootMpidr: bootMpidr)
    let framebuffer = unsafe findFramebuffer(boot)
    // A seed for the kernel's random generator from the firmware's RNG, if it has one (handoff.h, words 50 to 55): optional.
    var entropy: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    var entropySize: UInt64 = 0
    if let rng = try? unsafe boot.locateProtocol(.rng, as: EFI_RNG_PROTOCOL.self) {
        let status = withUnsafeMutableBytes(of: &entropy) { bytes in
            unsafe croi_efi_get_rng(rng, 32, bytes.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        if status == EFI_SUCCESS { entropySize = 32 }
    }
    console.write(entropySize == 32 ? "entropy: 32 bytes from EFI_RNG_PROTOCOL\n" : "entropy: no EFI_RNG_PROTOCOL\n")
    guard platform.cores > 0, platform.mpidr[0] == bootMpidr else { throw .unsupported("this core is not in the MADT", bootMpidr) }
    console.write("acpi: RSDP ")
    console.write(hex: acpi.rsdp)
    console.write(", cmdline ")
    console.write(decimal: UInt64(cmdlineLength))
    console.write(" bytes\n")
    console.write("platform: uart ")
    console.write(hex: uart.base)
    console.write(platform.smc != 0 ? ", psci smc, cores " : ", psci hvc, cores ")
    console.write(decimal: UInt64(platform.cores))
    console.write(", GICD ")
    console.write(hex: platform.gicd)
    console.write(" GICR ")
    console.write(hex: platform.gicr)
    console.write(" ITS ")
    console.write(hex: platform.its)
    console.write(", watchdog ")
    console.write(hex: platform.watchdogControl)
    console.write(", counter ")
    console.write(decimal: frequency)
    console.write(" Hz\n")

    // The SBSA watchdog is the only backstop once boot services are gone (firmware's own stops with them). WOR counts system
    // counter ticks, 32 bits in revision 0, 48 from 1; the reset comes at the second timeout, so 2 x WOR. The kernel refreshes
    // it by rewriting WOR (the Sky1's refresh frame doesn't work).
    var wor: UInt64 = 0
    if platform.watchdogControl != 0 {
        let revision = (UInt64(croi_arch_mmio_read32(platform.watchdogControl + 0xFCC)) >> 16) & 0xf
        let cap: UInt64 = revision != 0 ? (1 << 48) - 1 : 0xffff_ffff
        wor = min(15 * frequency, cap)
    }

    // The handoff: words at the layout + 0x10000 (handoff.h); the magic last.
    let handoff = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(athanorRam + 0x10000))!
    for i in 0..<Int((athanorCmdlineAt - 0x10000) / 8) { unsafe handoff[i] = 0 }        // every word, up to the command line
    if framebuffer.format != CROI_PIXEL_NONE {                              // words 32 to 37: the boot framebuffer (handoff.h)
        unsafe handoff[32] = framebuffer.base
        unsafe handoff[33] = framebuffer.size
        unsafe handoff[34] = UInt64(framebuffer.width) | UInt64(framebuffer.height) << 32
        unsafe handoff[35] = UInt64(framebuffer.stride) | UInt64(framebuffer.format) << 32
    }
    unsafe handoff[42] = croi_efi_unix_seconds(systemTable.pointee.RuntimeServices)     // the firmware's clock, and the counter as it was read
    unsafe handoff[43] = croi_arch_counter()
    if entropySize == 32 {                                                  // words 50 to 55: the firmware's random bytes, their count, and 1: the loader drew them
        unsafe handoff[50] = entropy.0; unsafe handoff[51] = entropy.1; unsafe handoff[52] = entropy.2; unsafe handoff[53] = entropy.3
        unsafe handoff[54] = 32; unsafe handoff[55] = 1
    }
    unsafe handoff[1] = uart.base
    unsafe handoff[2] = platform.smc
    unsafe handoff[3] = UInt64(platform.cores)
    unsafe handoff[4] = platform.watchdogControl
    unsafe handoff[5] = wor
    unsafe handoff[6] = platform.watchdogRefresh
    unsafe handoff[7] = frequency
    unsafe handoff[8] = platform.gicd
    unsafe handoff[9] = platform.gicr
    unsafe handoff[45] = platform.its
#if arch(arm64)
    // The IORT's mappings from PCI requester ids to ITS DeviceIDs (words 46 and 47; none: the kernel takes the requester id as it is).
    if let iort = unsafe readIort(acpi, its: platform.itsId, into: athanorRam + athanorIortAt) {
        console.write("iort: ")
        console.write(decimal: UInt64(iort.count))
        console.write(" mappings from ")
        console.write(decimal: UInt64(iort.summary.rootComplexes))
        console.write(" root complexes, ")
        console.write(decimal: UInt64(iort.summary.dropped))
        console.write(iort.summary.valid ? (iort.summary.full ? " dropped, more than the handoff holds\n" : " dropped\n") : " dropped, the table is malformed\n")
        if iort.count > 0 { unsafe handoff[46] = athanorRam + athanorIortAt; unsafe handoff[47] = UInt64(iort.count) }
    }
#endif
    // The MCFG's allocations (words 48 and 49): the kernel refuses a window on a bus no allocation decodes.
    if let mcfg = unsafe readMcfg(acpi, into: athanorRam + athanorMcfgAt) {
        console.write("mcfg: ")
        console.write(decimal: UInt64(mcfg.copied))
        console.write(" of ")
        console.write(decimal: UInt64(mcfg.found))
        console.write(" allocations\n")
        if mcfg.copied > 0 { unsafe handoff[48] = athanorRam + athanorMcfgAt; unsafe handoff[49] = UInt64(mcfg.copied) }
    }
    unsafe handoff[10] = bootfsSize > 0 ? bootfsAt : 0
    unsafe handoff[11] = UInt64(bootfsSize)
    unsafe handoff[14] = acpi.rsdp
    if let off = acpi.powerOff() { unsafe handoff[40] = off.port; unsafe handoff[41] = off.value }      // amd64's PM1a control register and the S5 value
    unsafe handoff[15] = cmdlineLength > 0 ? cmdlineAt : 0
    for i in 0..<platform.cores { unsafe handoff[16 + i] = platform.mpidr[i] }
    unsafe handoff[0] = athanorMagic
    console.write("athanor profile: starting kernel\n")
    var map = try MemoryMap(boot: boot)
    let tableCapacity = Int(athanorRangeTableBytes / UInt64(MemoryLayout<croi_mem_range_t>.size))
    guard map.maxCount <= tableCapacity else { throw .unsupported("the firmware memory map is larger than the handoff's range table", UInt64(map.maxCount)) }
    boot.stall(300_000)  // let the console drain
    try map.refresh(boot: boot)
    var status = unsafe boot.exitBootServices(image: image, key: map.key)
    if status == EFI_INVALID_PARAMETER {  // the map changed under us; retry once
        try map.refresh(boot: boot)
        status = unsafe boot.exitBootServices(image: image, key: map.key)
    }
    guard status == EFI_SUCCESS else { throw .firmware("ExitBootServices", status) }

    // The memory map is final: the range table the kernel reads (what is free, what is its own, where bootfs is), then everything
    // the kernel will read before it turns its caches on reaches the point of coherency.
    let ranges = unsafe UnsafeMutablePointer<croi_mem_range_t>(bitPattern: UInt(athanorRam + athanorRangeTableAt))!
    let rangeCount = unsafe buildRangeTable(from: map, into: ranges, capacity: tableCapacity)
    unsafe handoff[12] = athanorRam + athanorRangeTableAt
    unsafe handoff[13] = UInt64(rangeCount)
    croi_arch_clean_dcache(athanorRam, roundUp(imageEnd, to: pageSize) + 0x80000 - athanorRam)
    if bootfsSize > 0 { croi_arch_clean_dcache(bootfsAt, UInt64(bootfsSize)) }
    croi_arch_clean_dcache(athanorRam + athanorRangeTableAt, UInt64(rangeCount * MemoryLayout<croi_mem_range_t>.size))
    rawPut(uart.base, "[eb]")
    if wor != 0 {
        croi_arch_mmio_write32(platform.watchdogControl + 8, UInt32(truncatingIfNeeded: wor))
        if (croi_arch_mmio_read32(platform.watchdogControl + 0xFCC) >> 16) & 0xf != 0 {
            croi_arch_mmio_write32(platform.watchdogControl + 12, UInt32(truncatingIfNeeded: wor >> 32))
        }
        croi_arch_mmio_write32(platform.watchdogControl, 1)
    }
    rawPut(uart.base, "[jump]\n")
    croi_arch_enter_flat(entry)
}
