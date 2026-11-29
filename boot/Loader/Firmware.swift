import CEFI

/// Memory types the loader allocates with, from the OS-defined range
/// (0x80000000+), so they can be told apart in the final memory map.
enum CroiMemoryType {
    /// The kernel image.
    static let kernel: EFI_MEMORY_TYPE = 0x8000_0001
    /// Handoff block, memory range table, boot page tables.
    static let handoff: EFI_MEMORY_TYPE = 0x8000_0002
    /// The boot filesystem image.
    static let bootfs: EFI_MEMORY_TYPE = 0x8000_0003
    /// The crash-log region (D191): the last panic, kept across a reset.
    static let crashlog: EFI_MEMORY_TYPE = 0x8000_0004
    /// The kernel's ELF as read, kept for a warm boot after a panic (D191).
    static let kernelFile: EFI_MEMORY_TYPE = 0x8000_0005
}

let pageSize: UInt64 = 0x1000

extension EFI_GUID {
    static var loadedImage: EFI_GUID {
        EFI_GUID(Data1: 0x5B1B_31A1, Data2: 0x9562, Data3: 0x11D2,
                 Data4: (0x8E, 0x3F, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B))
    }
    static var simpleFileSystem: EFI_GUID {
        EFI_GUID(Data1: 0x964E_5B22, Data2: 0x6459, Data3: 0x11D2,
                 Data4: (0x8E, 0x39, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B))
    }
    static var acpi20Table: EFI_GUID {
        EFI_GUID(Data1: 0x8868_E871, Data2: 0xE4F1, Data3: 0x11D3,
                 Data4: (0xBC, 0x22, 0x00, 0x80, 0xC7, 0x3C, 0x88, 0x81))
    }

    static var smbios3Table: EFI_GUID {
        EFI_GUID(Data1: 0xF2FD_1544, Data2: 0x9794, Data3: 0x4A2C,
                 Data4: (0x99, 0x2E, 0xE5, 0xBB, 0xCF, 0x20, 0xE3, 0x94))
    }
    static var smbiosTable: EFI_GUID {
        EFI_GUID(Data1: 0xEB9D_2D31, Data2: 0x2D88, Data3: 0x11D3,
                 Data4: (0x9A, 0x16, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D))
    }

    static var graphicsOutput: EFI_GUID {
        EFI_GUID(Data1: 0x9042_A9DE, Data2: 0x23DC, Data3: 0x4A38,
                 Data4: (0x96, 0xFB, 0x7A, 0xDE, 0xD0, 0x80, 0x51, 0x6A))
    }
    static var rng: EFI_GUID {
        EFI_GUID(Data1: 0x3152_BCA5, Data2: 0xEADE, Data3: 0x433D,
                 Data4: (0x86, 0x2E, 0xC0, 0x1C, 0xDC, 0x29, 0x1F, 0x44))
    }
    /// EFI_DEVICE_PATH_PROTOCOL_GUID.
    static var devicePath: EFI_GUID {
        EFI_GUID(Data1: 0x0957_6E91, Data2: 0x6D3F, Data3: 0x11D2,
                 Data4: (0x8E, 0x39, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B))
    }
    /// EFI_GLOBAL_VARIABLE: BootOrder and Boot####.
    static var globalVariable: EFI_GUID {
        EFI_GUID(Data1: 0x8BE4_DF61, Data2: 0x93CA, Data3: 0x11D2,
                 Data4: (0xAA, 0x0D, 0x00, 0xE0, 0x98, 0x03, 0x2B, 0x8C))
    }
    static var riscvBoot: EFI_GUID {
        EFI_GUID(Data1: 0xCCD1_5FEC, Data2: 0x6F73, Data3: 0x4EEC,
                 Data4: (0x83, 0x95, 0x3E, 0x69, 0xE4, 0xB9, 0x40, 0xBF))
    }
    /// EFI_DTB_TABLE_GUID: the devicetree blob firmware passes (U-Boot, edk2).
    static var devicetree: EFI_GUID {
        EFI_GUID(Data1: 0xB1B6_21D5, Data2: 0xF19C, Data3: 0x41A5,
                 Data4: (0x83, 0x0B, 0xD9, 0x15, 0x2C, 0x69, 0xAA, 0xE0))
    }

    func matches(_ other: EFI_GUID) -> Bool {
        unsafe Data1 == other.Data1 && Data2 == other.Data2 && Data3 == other.Data3
            && unsafeBitCast(Data4, to: UInt64.self) == unsafeBitCast(other.Data4, to: UInt64.self)
    }
}

/// The physical address of the UEFI configuration table entry `guid`.
@unsafe func configurationTable(_ systemTable: UnsafeMutablePointer<EFI_SYSTEM_TABLE>, _ guid: EFI_GUID) -> UInt64? {
    guard let tables = unsafe systemTable.pointee.ConfigurationTable else { return nil }
    let count = unsafe Int(systemTable.pointee.NumberOfTableEntries)
    for i in 0..<count {
        let entry = unsafe tables[i]
        if unsafe entry.VendorGuid.matches(guid) { return unsafe UInt64(UInt(bitPattern: entry.VendorTable)) }
    }
    return nil
}

/// The UEFI variable services (the runtime services' GetVariable and
/// SetVariable), called before ExitBootServices.
@safe struct Variables {
    /// NON_VOLATILE | BOOTSERVICE_ACCESS | RUNTIME_ACCESS: what the boot
    /// variables carry.
    static let bootAttributes: UInt32 = 7

    private let rt: UnsafeMutablePointer<EFI_RUNTIME_SERVICES>

    @unsafe init(_ rt: UnsafeMutablePointer<EFI_RUNTIME_SERVICES>) {
        unsafe self.rt = rt
    }

    /// Reads variable `name` of the global variable GUID into `buffer`
    /// (`capacity` bytes). The status is EFI_SUCCESS (`size` bytes read),
    /// EFI_BUFFER_TOO_SMALL (`size` is what it needs) or EFI_NOT_FOUND.
    @unsafe func get(
        _ name: UnsafeMutablePointer<CHAR16>, into buffer: UnsafeMutableRawPointer, capacity: Int, size: inout Int
    ) -> EFI_STATUS {
        var guid = EFI_GUID.globalVariable
        var attributes: UInt32 = 0
        var count = UInt(capacity)
        let status = unsafe croi_efi_get_variable(rt, name, &guid, &attributes, &count, buffer)
        size = Int(count)
        return status
    }

    /// Writes variable `name` of the global variable GUID: `size` bytes
    /// at `data`, with the boot variables' attributes.
    @unsafe func set(
        _ name: UnsafeMutablePointer<CHAR16>, from data: UnsafeMutableRawPointer, size: Int
    ) -> EFI_STATUS {
        var guid = EFI_GUID.globalVariable
        return unsafe croi_efi_set_variable(rt, name, &guid, Self.bootAttributes, UInt(size), data)
    }

    /// Resets the machine (a cold reset, as a power cycle does). It
    /// doesn't return; firmware boots what BootNext and BootOrder say.
    func resetCold() -> Never {
        unsafe croi_efi_reset_cold(rt)
    }
}

/// The UEFI boot services the loader uses. Invalid after ExitBootServices.
@safe struct BootServices {
    private let bs: UnsafeMutablePointer<EFI_BOOT_SERVICES>

    @unsafe init(_ bs: UnsafeMutablePointer<EFI_BOOT_SERVICES>) {
        unsafe self.bs = bs
    }

    /// Allocates zeroed, page-aligned physical memory.
    func allocatePages(_ count: UInt64, type: EFI_MEMORY_TYPE) throws(LoaderError) -> UInt64 {
        var address: EFI_PHYSICAL_ADDRESS = 0
        let status = unsafe croi_efi_allocate_pages(bs, type, UInt(count), &address)
        guard status == EFI_SUCCESS else { throw .firmware("AllocatePages", status) }
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))!
            .initializeMemory(as: UInt8.self, repeating: 0, count: Int(count * pageSize))
        return address
    }

    /// Takes the pages at `address` as `type` if firmware has them free, and
    /// leaves their contents alone: a crash-log region holds what the last
    /// boot wrote there.
    func claimPages(at address: UInt64, count: UInt64, type: EFI_MEMORY_TYPE) -> Bool {
        unsafe croi_efi_allocate_pages_at(bs, type, UInt(count), address) == EFI_SUCCESS
    }

    /// Allocates loader-private pool memory (not passed to the kernel).
    func allocatePool(_ size: Int) throws(LoaderError) -> UnsafeMutableRawPointer {
        var buffer: UnsafeMutableRawPointer? = nil
        let status = unsafe croi_efi_allocate_pool(bs, UInt(size), &buffer)
        guard status == EFI_SUCCESS, let buffer = unsafe buffer else {
            throw .firmware("AllocatePool", status)
        }
        return unsafe buffer
    }

    @unsafe func freePool(_ buffer: UnsafeMutableRawPointer) {
        _ = unsafe croi_efi_free_pool(bs, buffer)
    }

    /// Waits `microseconds` (firmware's Stall).
    func stall(_ microseconds: UInt) {
        _ = unsafe croi_efi_stall(bs, microseconds)
    }

    /// Boot applications get a 5-minute watchdog by default.
    func disableWatchdog() {
        _ = unsafe croi_efi_disable_watchdog(bs)
    }

    func handleProtocol<T>(
        _ guid: EFI_GUID, on handle: EFI_HANDLE, as _: T.Type
    ) throws(LoaderError) -> UnsafeMutablePointer<T> {
        var guid = guid
        var interface: UnsafeMutableRawPointer? = nil
        let status = unsafe croi_efi_handle_protocol(bs, handle, &guid, &interface)
        guard status == EFI_SUCCESS, let interface = unsafe interface else {
            throw .firmware("HandleProtocol", status)
        }
        return unsafe interface.assumingMemoryBound(to: T.self)
    }

    /// Fills `buffer` with the memory map. On success returns the map size
    /// and key; on EFI_BUFFER_TOO_SMALL `size` holds the size needed.
    @unsafe func getMemoryMap(
        _ buffer: UnsafeMutableRawPointer?, size: inout UInt, key: inout UInt, descriptorSize: inout UInt
    ) -> EFI_STATUS {
        unsafe croi_efi_get_memory_map(bs, &size, buffer, &key, &descriptorSize)
    }

    func locateProtocol<T>(_ guid: EFI_GUID, as _: T.Type) throws(LoaderError) -> UnsafeMutablePointer<T> {
        var guid = guid
        var interface: UnsafeMutableRawPointer? = nil
        let status = unsafe croi_efi_locate_protocol(bs, &guid, &interface)
        guard status == EFI_SUCCESS, let interface = unsafe interface else {
            throw .firmware("LocateProtocol", status)
        }
        return unsafe interface.assumingMemoryBound(to: T.self)
    }

    /// Every handle that has the protocol `guid`, in a pool block (`count`
    /// handles) the caller frees with `freePool`.
    @unsafe func handles(with guid: EFI_GUID) throws(LoaderError) -> (list: UnsafeMutablePointer<EFI_HANDLE?>, count: Int) {
        var guid = guid
        var count: UInt = 0
        var list: UnsafeMutablePointer<EFI_HANDLE?>? = nil
        let status = unsafe croi_efi_locate_handles(bs, &guid, &count, &list)
        guard status == EFI_SUCCESS, let list = unsafe list else { throw .firmware("LocateHandleBuffer", status) }
        return unsafe (list, Int(count))
    }

    func exitBootServices(image: EFI_HANDLE?, key: UInt) -> EFI_STATUS {
        unsafe croi_efi_exit_boot_services(bs, image, key)
    }
}
