import CEFI
import CHandoff
import CLoader
import Elf
import Fmt
import PageTables

private var archName: StaticString {
    #if arch(x86_64)
    "amd64"
    #elseif arch(arm64)
    "arm64"
    #elseif arch(riscv64)
    "rv64"
    #else
    #error("unsupported architecture")
    #endif
}

/// Loader body, declared in loader.h and called from `efi_main` (entry.c).
/// Only returns if loading fails; the firmware then moves on.
@c @implementation
func croi_loader_main(
    _ image: EFI_HANDLE?,
    _ systemTable: UnsafeMutablePointer<EFI_SYSTEM_TABLE>
) -> EFI_STATUS {
    loaderCounter = croi_arch_counter()
    let console = unsafe Console(systemTable.pointee.ConOut)
    console.write("croi loader (")
    console.write(archName)
    console.write(")\n")
    do {
        #if ATHANOR
        try unsafe athanorBoot(image: image, systemTable: systemTable, console: console)
        #else
        try unsafe bootKernel(image: image, systemTable: systemTable, console: console)
        #endif
    } catch {
        error.report(to: console)
    }
    return EFI_LOAD_ERROR
}

/// The counter as the loader started: firmware's time, for the kernel's
/// boot.firmware and boot.loader.
nonisolated(unsafe) private var loaderCounter: UInt64 = 0

/// Loads the kernel, prepares the handoff, exits boot services and jumps.
@unsafe private func bootKernel(
    image: EFI_HANDLE?, systemTable: UnsafeMutablePointer<EFI_SYSTEM_TABLE>, console: Console
) throws(LoaderError) -> Never {
    let boot = unsafe BootServices(systemTable.pointee.BootServices)
    boot.disableWatchdog()

    // The crash-log region (D191), before anything else is allocated so that
    // the same place is free on every boot of this machine.
    let (crashlog, crashlogSize) = unsafe claimCrashLog(boot)

    let unsupported = croi_arch_unsupported()
    guard unsupported == 0 else { throw .unsupported("CPU state left by firmware", unsupported) }

    // Kernel image, loaded at a random base (KASLR) unless the command
    // line says croi.kaslr=off, then at its link address.
    let volume = try unsafe BootVolume(image: image, boot: boot)
    // The boot entry, when the volume holds a request for one (D187).
    if unsafe BootEntryRequest.run(image: image, systemTable: systemTable, boot: boot, volume: volume, console: console) {
        // The request made another system's entry the next boot's (D192): the volume closed, the
        // machine resets into it.
        _ = consume volume
        console.write("boot entry: resetting\n")
        boot.stall(200_000)
        unsafe Variables(systemTable.pointee.RuntimeServices).resetCold()
    }
    // The slot to start (D204): A, where the installer put the files, unless the ESP has a record that says otherwise.
    let slot = unsafe Slots.choose(boot: boot, volume: volume, console: console)
    let cmdline = try unsafe volume.readIntoPool(Slots.cmdlinePath(slot))
    let kaslr = unsafe !(cmdline.map { unsafe commandLine($0.buffer, $0.size, has: "croi.kaslr=off") } ?? false)
    guard let file = try unsafe volume.readIntoPool(Slots.kernelPath(slot)) else {
        throw .kernel("the slot's kernel.elf not found")
    }
    var kaslrSource: StaticString = "off"
    let (elf, kernelPhys, kernelBase) = try unsafe withPhysical(UInt64(UInt(bitPattern: file.buffer)), size: file.size) {
        (bytes: RawSpan) throws(LoaderError) -> (ElfImage, UInt64, UInt64) in
        let elf: ElfImage
        do throws(ElfImage.Error) {
            elf = try ElfImage(parsing: bytes)
        } catch {
            throw .kernel(error.reason)
        }
        guard elf.kind == .pie else { throw .kernel("not a static PIE (ET_DYN)") }
        var base = elf.base
        if kaslr {
            let (random, source) = unsafe kaslrEntropy(boot)
            kaslrSource = source
            let slots = (CROI_KASLR_SIZE - roundUp(elf.size, to: CROI_KASLR_ALIGN)) / CROI_KASLR_ALIGN + 1
            base = CROI_KASLR_BASE + random % slots * CROI_KASLR_ALIGN
        }
        let phys = try boot.allocatePages(elf.size / pageSize, type: CroiMemoryType.kernel)
        try unsafe withPhysicalMutable(phys, size: Int(elf.size)) { (dest: inout MutableRawSpan) throws(LoaderError) in
            do throws(ElfImage.Error) {
                try elf.load(from: bytes, into: &dest, runningAt: base)
            } catch {
                throw .kernel(error.reason)
            }
        }
        return (elf, phys, base)
    }
    // croi.panic=warmboot (D191): the ELF as read stays, for the kernel to warm boot
    // into after a panic; the pages are the kernel's to leave alone.
    var kernelFile: UInt64 = 0
    var kernelFileSize: UInt64 = 0
    if unsafe cmdline.map({ unsafe commandLine($0.buffer, $0.size, has: "croi.panic=warmboot") }) ?? false {
        if let at = try? unsafe boot.allocatePages(roundUp(UInt64(file.size), to: pageSize) / pageSize, type: CroiMemoryType.kernelFile) {
            unsafe UnsafeMutableRawPointer(bitPattern: UInt(at))!.copyMemory(from: file.buffer, byteCount: file.size)
            kernelFile = at
            kernelFileSize = UInt64(unsafe file.size)
        }
    }
    unsafe boot.freePool(file.buffer)
    console.write("kernel: ")
    console.write(decimal: elf.size / 1024)
    console.write(" KiB at ")
    console.write(hex: kernelPhys)
    console.write(", base ")
    console.write(hex: kernelBase)
    console.write(" (kaslr: ")
    console.write(kaslrSource)
    console.write(")\n")
    let entry = kernelBase + (elf.entry - elf.base)

    // Optional: the boot filesystem image and the kernel command line.
    let bootfs = try volume.readIntoPages(Slots.bootfsPath(slot), type: CroiMemoryType.bootfs)
    #if arch(riscv64)
    // A machine firmware gives only a devicetree: ours from the ESP, else
    // firmware's (D154), chosen while the volume is open.
    let chosenTree = try unsafe Acpi.chooseDevicetree(systemTable, boot, volume, console: console)
    #endif
    // Close the volume now. Its deinit calls firmware, and bootKernel never
    // returns, so left alone it could run after ExitBootServices.
    _ = consume volume
    console.write("bootfs: ")
    console.write(decimal: UInt64(bootfs?.size ?? 0))
    console.write(" bytes, cmdline: ")
    console.write(decimal: UInt64(unsafe cmdline?.size ?? 0))
    console.write(" bytes\n")

    // ACPI and the console UART: SPCR, then DBG2 (then COM1 on PCs).
    // `loader.console=dbg2` on the command line tries DBG2 first.
    var acpi = unsafe Acpi(systemTable: systemTable)
    // The devicetree the tables were made from, passed on for devmgr
    // (D154); none when firmware gave ACPI tables.
    #if arch(riscv64)
    var devicetree: (phys: UInt64, size: Int)? = nil
    // RISC-V firmware with only a devicetree: tables made from it (D51).
    if acpi == nil, let chosenTree, let made = try unsafe Acpi.fromDevicetree(chosenTree, boot, console: console) {
        acpi = made
        devicetree = (chosenTree.phys, chosenTree.size)
    }
    #else
    let devicetree: (phys: UInt64, size: Int)? = nil
    #endif
    if let missing = unsafe Baseline.missing(acpi) { throw .baseline(missing) }
    let preferDbg2 = unsafe cmdline.map { unsafe commandLine($0.buffer, $0.size, has: "loader.console=dbg2") } ?? false
    var uart = croi_uart_t()
    var uartSource: StaticString = "none"
    for useDbg2 in preferDbg2 ? [true, false] as InlineArray<2, Bool> : [false, true] where uart.kind == CROI_UART_NONE {
        if useDbg2, let dbg2 = acpi?.dbg2Console() {
            uart = dbg2
            uartSource = "DBG2"
        } else if !useDbg2, let spcr = acpi?.spcrConsole() {
            uart = spcr
            uartSource = "SPCR"
        }
    }
    #if arch(x86_64)
    if uart.kind == CROI_UART_NONE {  // PCs without SPCR or DBG2: assume COM1.
        uart.kind = CROI_UART_NS16550_PIO
        uart.base = 0x3F8
        uartSource = "COM1 default"
    }
    #endif
    // SMBIOS for user space (the kernel passes it on as a ZBI item).
    let smbios = unsafe configurationTable(systemTable, .smbios3Table) ?? configurationTable(systemTable, .smbiosTable) ?? 0
    console.write("acpi: RSDP ")
    console.write(hex: acpi?.rsdp ?? 0)
    console.write(", smbios ")
    console.write(hex: smbios)
    console.write(", uart kind ")
    console.write(decimal: UInt64(uart.kind))
    console.write(" at ")
    console.write(hex: uart.base)
    console.write(" (")
    console.write(uartSource)
    console.write(")\n")

    // The GOP framebuffer, if there is a linear one.
    let framebuffer = unsafe findFramebuffer(boot)
    console.write("framebuffer: ")
    console.write(decimal: UInt64(framebuffer.width))
    console.write("x")
    console.write(decimal: UInt64(framebuffer.height))
    console.write(" at ")
    console.write(hex: framebuffer.base)
    console.write("\n")

    // A CPRNG seed from the firmware, if it has an RNG (edk2 with a
    // virtio-rng device, most real firmware): optional.
    var entropy: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    var entropySize: UInt64 = 0
    if let rng = try? unsafe boot.locateProtocol(.rng, as: EFI_RNG_PROTOCOL.self) {
        let status = withUnsafeMutableBytes(of: &entropy) { bytes in
            unsafe croi_efi_get_rng(rng, 32, bytes.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        if status == EFI_SUCCESS { entropySize = 32 }
    }
    console.write(entropySize == 32 ? "entropy: 32 bytes from EFI_RNG_PROTOCOL\n" : "entropy: no EFI_RNG_PROTOCOL\n")

    // RISC-V S-mode can't read its own hart ID; firmware knows it.
    var bootHartId: UInt64 = 0
    #if arch(riscv64)
    let riscvBoot = try unsafe boot.locateProtocol(.riscvBoot, as: RISCV_EFI_BOOT_PROTOCOL.self)
    var hartId: UInt = 0
    let hartStatus = unsafe croi_efi_boot_hart_id(riscvBoot, &hartId)
    guard hartStatus == EFI_SUCCESS else { throw .firmware("GetBootHartId", hartStatus) }
    bootHartId = UInt64(hartId)
    #endif

    // Handoff block, range table (sized for the largest possible map, plus
    // two for the framebuffer overlay), the command line and the
    // devicetree.
    var map = try MemoryMap(boot: boot)
    let rangeCapacity = map.maxCount + 2
    let rangesOffset = MemoryLayout<croi_handoff_t>.size
    let cmdlineOffset = rangesOffset + rangeCapacity * MemoryLayout<croi_mem_range_t>.size
    let cmdlineSize = unsafe cmdline?.size ?? 0
    let devicetreeOffset = (cmdlineOffset + cmdlineSize + 7) & ~7
    let devicetreeSize = devicetree?.size ?? 0
    let handoffBytes = UInt64(devicetreeOffset + devicetreeSize)
    let handoffPhys = try boot.allocatePages(roundUp(handoffBytes, to: pageSize) / pageSize, type: CroiMemoryType.handoff)
    let rangesPhys = handoffPhys + UInt64(rangesOffset)
    let cmdlinePhys = handoffPhys + UInt64(cmdlineOffset)
    if let cmdline = unsafe cmdline {
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(cmdlinePhys))!
            .copyMemory(from: cmdline.buffer, byteCount: cmdline.size)
        unsafe boot.freePool(cmdline.buffer)
    }
    let devicetreePhys = handoffPhys + UInt64(devicetreeOffset)
    if let devicetree {
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(devicetreePhys))!
            .copyMemory(from: UnsafeRawPointer(bitPattern: UInt(devicetree.phys))!, byteCount: devicetree.size)
    }

    // Boot page tables. Mapping all RAM up front covers everything allocated
    // later too, since allocations only change the type of RAM ranges.
    var tables: BootPageTables
    do throws(MapError) {
        tables = try BootPageTables(memory: FirmwarePages(boot: boot))
    } catch {
        throw LoaderError(error)
    }
    try map.refresh(boot: boot)
    var runStart: UInt64 = 0
    var runEnd: UInt64 = 0
    try map.forEach { (type: UInt32, base: UInt64, size: UInt64) throws(LoaderError) in
        guard MemoryMap.isRam(type), base < PageTableFormat.identityLimit else { return }
        let end = min(base + size, PageTableFormat.identityLimit)
        if base == runEnd {
            runEnd = end
            return
        }
        if runEnd > runStart {
            try mapping(&tables, virt: runStart, phys: runStart, size: runEnd - runStart, .identityRam)
        }
        runStart = base
        runEnd = end
    }
    if runEnd > runStart {
        try mapping(&tables, virt: runStart, phys: runStart, size: runEnd - runStart, .identityRam)
    }
    for i in 0..<elf.segmentCount {
        let segment = elf.segments[i]
        try mapping(&tables, 
            virt: kernelBase + (segment.vaddr - elf.base), phys: kernelPhys + (segment.vaddr - elf.base),
            size: roundUp(segment.memsz, to: pageSize),
            MapAttributes(writable: segment.writable, executable: segment.executable, global: true))
    }
    if uart.kind == CROI_UART_NS16550_MMIO || uart.kind == CROI_UART_PL011 {
        let page = uart.base & ~(pageSize - 1)
        try mapping(&tables, virt: page, phys: page, size: pageSize, .identityDevice)
    }

    // Point of no return. Only the console write and the final map refresh
    // may still fail; after ExitBootServices nothing can be reported.
    console.write("croi loader: starting kernel\n")
    try map.refresh(boot: boot)
    var status = unsafe boot.exitBootServices(image: image, key: map.key)
    if status == EFI_INVALID_PARAMETER {  // the map changed under us; retry once
        try map.refresh(boot: boot)
        status = unsafe boot.exitBootServices(image: image, key: map.key)
    }
    guard status == EFI_SUCCESS else { throw .firmware("ExitBootServices", status) }

    let ranges = unsafe UnsafeMutablePointer<croi_mem_range_t>(bitPattern: UInt(rangesPhys))!
    var rangeCount = unsafe buildRangeTable(from: map, into: ranges, capacity: rangeCapacity)
    if framebuffer.format != CROI_PIXEL_NONE {
        // Never cached, never allocated: whatever memory it sits in.
        let base = framebuffer.base & ~(pageSize - 1)
        unsafe rangeCount = overlayRange(ranges, count: rangeCount, capacity: rangeCapacity, base: base,
                                         size: roundUp(framebuffer.base + framebuffer.size, to: pageSize) - base,
                                         type: CROI_MEM_FRAMEBUFFER)
    }
    let handoff = unsafe UnsafeMutablePointer<croi_handoff_t>(bitPattern: UInt(handoffPhys))!
    unsafe handoff.pointee = croi_handoff_t(
        magic: CROI_HANDOFF_MAGIC,
        version: CROI_HANDOFF_VERSION,
        size: UInt32(MemoryLayout<croi_handoff_t>.size),
        kernel_phys: kernelPhys,
        kernel_virt: kernelBase,
        kernel_size: elf.size,
        acpi_rsdp: acpi?.rsdp ?? 0,
        efi_system_table: UInt64(UInt(bitPattern: systemTable)),
        memory_map: rangesPhys,
        memory_map_count: UInt64(rangeCount),
        uart: uart,
        boot_hart_id: bootHartId,
        bootfs: bootfs?.phys ?? 0,
        bootfs_size: UInt64(bootfs?.size ?? 0),
        cmdline: cmdlineSize > 0 ? cmdlinePhys : 0,
        cmdline_size: UInt64(cmdlineSize),
        framebuffer: framebuffer,
        smbios: smbios,
        entropy: entropy,
        entropy_size: entropySize,
        loader_counter: loaderCounter,
        devicetree: devicetreeSize > 0 ? devicetreePhys : 0,
        devicetree_size: UInt64(devicetreeSize),
        crashlog: crashlog,
        crashlog_size: crashlogSize,
        kernel_file: kernelFile,
        kernel_file_size: kernelFileSize)

    // Everything the kernel reads early must be visible with the MMU off.
    for i in 0..<rangeCount {
        let range = unsafe ranges[i]
        if range.type == CROI_MEM_KERNEL || range.type == CROI_MEM_HANDOFF {
            croi_arch_clean_dcache(range.base, range.size)
        }
    }
    croi_arch_enter_kernel(tables.rootLow, tables.rootHigh, entry, handoffPhys)
}

/// 64 random bits for KASLR and where they came from: the firmware's
/// EFI_RNG_PROTOCOL, else the CPU's random number instruction, else the
/// counter (weak: the boot's timing is fairly repeatable; said so).
@unsafe private func kaslrEntropy(_ boot: BootServices) -> (UInt64, StaticString) {
    var value: UInt64 = 0
    if let rng = try? unsafe boot.locateProtocol(.rng, as: EFI_RNG_PROTOCOL.self) {
        let status = withUnsafeMutableBytes(of: &value) { bytes in
            unsafe croi_efi_get_rng(rng, 8, bytes.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        if status == EFI_SUCCESS { return (value, "EFI_RNG_PROTOCOL") }
    }
    var strong: UInt64 = 0
    value = unsafe croi_arch_entropy(&strong)
    if strong != 0 { return (value, "CPU RNG") }
    // splitmix64 of the counter, so its low bits spread over the slots.
    var mixed = croi_arch_counter() &+ 0x9E37_79B9_7F4A_7C15
    mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
    mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
    return (mixed ^ (mixed >> 31), "counter only, WEAK")
}

/// Adds a boot mapping, reporting failure as a LoaderError.
private func mapping(
    _ tables: inout BootPageTables, virt: UInt64, phys: UInt64, size: UInt64, _ attributes: MapAttributes
) throws(LoaderError) {
    do throws(MapError) {
        try tables.map(virt: virt, phys: phys, size: size, attributes)
    } catch {
        throw LoaderError(error)
    }
}

/// The GOP's current mode as a croi framebuffer; format CROI_PIXEL_NONE if
/// there's no GOP or it has no linear framebuffer (Blt only).
@unsafe private func findFramebuffer(_ boot: BootServices) -> croi_framebuffer_t {
    var framebuffer = croi_framebuffer_t()
    guard let gop = try? unsafe boot.locateProtocol(.graphicsOutput, as: EFI_GRAPHICS_OUTPUT_PROTOCOL.self),
          let mode = unsafe gop.pointee.Mode, let info = unsafe mode.pointee.Info
    else { return framebuffer }
    let format: UInt32 = switch unsafe info.pointee.PixelFormat {
    case PixelRedGreenBlueReserved8BitPerColor: CROI_PIXEL_RGBX8888
    case PixelBlueGreenRedReserved8BitPerColor: CROI_PIXEL_BGRX8888
    case PixelBitMask: CROI_PIXEL_BITMASK
    default: CROI_PIXEL_NONE
    }
    guard format != CROI_PIXEL_NONE, unsafe mode.pointee.FrameBufferBase != 0 else { return framebuffer }
    unsafe framebuffer.base = mode.pointee.FrameBufferBase
    unsafe framebuffer.size = UInt64(mode.pointee.FrameBufferSize)
    unsafe framebuffer.width = info.pointee.HorizontalResolution
    unsafe framebuffer.height = info.pointee.VerticalResolution
    unsafe framebuffer.stride = info.pointee.PixelsPerScanLine
    framebuffer.format = format
    let masks = unsafe info.pointee.PixelInformation
    framebuffer.red_mask = masks.RedMask
    framebuffer.green_mask = masks.GreenMask
    framebuffer.blue_mask = masks.BlueMask
    framebuffer.reserved_mask = masks.ReservedMask
    return framebuffer
}

/// Whether the command line (ASCII, space separated) contains `word`.
@unsafe private func commandLine(_ buffer: UnsafeMutableRawPointer, _ size: Int, has word: StaticString) -> Bool {
    let text = unsafe UnsafeRawPointer(buffer).assumingMemoryBound(to: UInt8.self)
    let wanted = unsafe word.utf8Start
    let length = word.utf8CodeUnitCount
    var start = 0
    while start < size {
        var end = start
        while end < size, unsafe text[end] != UInt8(ascii: " "), unsafe text[end] != UInt8(ascii: "\n") { end += 1 }
        if end - start == length {
            var same = true
            for i in 0..<length where unsafe text[start + i] != wanted[i] { same = false }
            if same { return true }
        }
        start = end + 1
    }
    return false
}

/// Reserves the crash-log region: 128 KiB of RAM at a place derived from
/// where this machine's memory starts, so the next boot finds the last
/// panic where the kernel left it. Tries a few places in case firmware
/// holds the first; (0, 0) if none is free. The pages keep their
/// contents (the kernel checks them) and are typed for the kernel to
/// leave alone.
@unsafe private func claimCrashLog(_ boot: BootServices) -> (UInt64, UInt64) {
    guard let map = try? MemoryMap(boot: boot) else { return (0, 0) }
    let start = map.lowestRam()
    let size: UInt64 = 128 << 10
    for megabytes: UInt64 in [128, 64, 32, 16] {
        for step: UInt64 in 0..<8 {
            let address = start + (megabytes + 2 * step) << 20
            if boot.claimPages(at: address, count: size / pageSize, type: CroiMemoryType.crashlog) {
                return (address, size)
            }
        }
    }
    return (0, 0)
}
