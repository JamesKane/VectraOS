import CroiRuntime

/// VMOs: executable replacement and the content size (ContentSize.swift),
/// moved here from usertest.c when V1 cut FIFOs, sockets and streams
/// (D21). Streams were the content size's main user; it stays as a VMO
/// property, the length Taisce's mapped files keep. Sizes and mappings
/// came from usertest.c's mode 0 when V1 cut vmo_map (D28); what a fault
/// reports and the copy race when it cut vmo_read and vmo_write (D37).
enum VmoSuite {
    static func run() {
        sizesAndMappings()
        executable()
        contentSize()
        referencesAndSlices()
        throughSlices()
        unbounded()
        sizeLock()
        faultStatuses()
        copyRace()
        vmarBatches()
        ceilings()
        kernelWritesCleanPage()
        zeroRace()
        allowFaults()
        viewFaults()
        print("swift: vmo passed")
    }

    /// From usertest.c's 740-744 (D21): a reader racing ZEROs. Each round
    /// ZERO makes page 0 a zero interval and a writeback hands it back to
    /// the pager. A read that saw the gap just before a ZERO used to wait
    /// for a supply that never comes (it skips zero intervals): 300 s. The
    /// rounds go on, past 3000, until the reader has finished 100 reads:
    /// how many reads fit in a fixed number of rounds is how much CPU the
    /// reader got, and a loaded host's stall once left it short. Only a
    /// read in progress, or no read finishing, for a second ends it early.
    struct ZeroRace {
        var vmo: UInt32
        var pager: UInt32
        var port: UInt32
        var stopReader: UInt64 = 0
        var stopPager: UInt64 = 0
        var reads: UInt64 = 0
        var slowest: UInt64 = 0
        var error: Int64 = 0
        var readStart: UInt64 = 0  // a read's start, 0 between reads
    }

    /// vmar_map refuses a VMO a program can fault on (CROI_VM_ALLOW_FAULTS):
    /// resizable, discardable, pager-backed (or reading through to a pager),
    /// or mapped past its end, and what is made of them (a reference, a
    /// slice, a snapshot). The flag lets each through. A plain VMO needs none.
    static func allowFaults() {
        let rw = UInt32(CROI_VM_PERM_READ | CROI_VM_PERM_WRITE)
        let faults = UInt32(CROI_VM_ALLOW_FAULTS)
        func map(_ vmo: borrowing Handle, _ size: UInt64, _ options: UInt32, offset: UInt64 = 0) -> Int64 {
            var at: UInt64 = 0
            let status = unsafe croi_vmar_map(td_runtime_vmar_root, options, 0, vmo.raw, offset, size, &at)
            if status == 0 { _ = croi_vmar_unmap(td_runtime_vmar_root, at, size) }
            return Int64(status)
        }
        func refused(_ vmo: borrowing Handle, _ size: UInt64, _ what: StaticString, offset: UInt64 = 0) {
            check(map(vmo, size, rw, offset: offset), is: Status.notSupported, what)
            check(map(vmo, size, rw | faults, offset: offset), is: 0, what)
        }
        let plain = Handle(vmo: 2 * pageSize)
        check(map(plain, 2 * pageSize, rw), is: 0, "a plain VMO maps without the flag")
        check(map(plain, 2 * pageSize, rw | faults), is: 0, "and with it")
        refused(plain, 3 * pageSize, "a mapping past a VMO's end")
        refused(plain, 2 * pageSize, "a mapping past its end from an offset", offset: pageSize)
        let resizable = Handle(vmo: 2 * pageSize, options: UInt64(CROI_VMO_CREATE_RESIZABLE))
        refused(resizable, 2 * pageSize, "a resizable VMO")
        let reference = child(resizable, UInt32(CROI_VMO_CHILD_REFERENCE), 0, 0)
        refused(reference, 2 * pageSize, "a reference to a resizable VMO")
        let discardable = Handle(vmo: 2 * pageSize, options: 1 << 2)
        refused(discardable, 2 * pageSize, "a discardable VMO")
        var made: UInt32 = 0
        check(Sys.call(CROI_SYS_VMO_CREATE_CHILD, discardable.arg, UInt64(CROI_VMO_CHILD_SLICE), 0, pageSize,
                       Sys.address(&made)) == Status.notSupported, "no children of a discardable VMO")
        let window = child(plain, UInt32(CROI_VMO_CHILD_SLICE), 0, pageSize)
        check(map(window, pageSize, rw), is: 0, "a slice of a plain VMO needs no flag")
        check(map(window, 2 * pageSize, rw), is: Status.invalidArgs, "a range past a slice is invalid, as ever")
        check(map(window, 2 * pageSize, rw | faults), is: Status.invalidArgs, "flag or none")
        let pager = Handle(creating: CROI_SYS_PAGER_CREATE)
        let port = Port()
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_PAGER_CREATE_VMO, pager.arg, 0, port.handle.arg, 5, 2 * pageSize, Sys.address(&raw)) == 0,
              "a pager VMO")
        let paged = Handle(adopting: raw)
        refused(paged, 2 * pageSize, "a pager-backed VMO")
        let snapshot = child(paged, UInt32(CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE), 0, 2 * pageSize)
        refused(snapshot, 2 * pageSize, "a snapshot reading through to a pager")
        let copy = child(plain, UInt32(CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE), 0, 2 * pageSize)
        check(map(copy, 2 * pageSize, rw), is: 0, "a snapshot of a plain VMO needs no flag")
        let old = rw | UInt32(CROI_VM_REQUIRE_NON_RESIZABLE)
        check(map(resizable, 2 * pageSize, old), is: Status.notSupported, "REQUIRE_NON_RESIZABLE still refuses")
        check(map(plain, 2 * pageSize, old), is: 0, "and lets a fixed VMO by")
    }

    /// vmar_map_view refuses the same VMOs as vmar_map without
    /// CROI_VM_ALLOW_FAULTS, in the options word beside the permissions; a
    /// refused view leaves the one that was there.
    static func viewFaults() {
        let r = UInt32(CROI_VM_PERM_READ)
        let rw = r | UInt32(CROI_VM_PERM_WRITE)
        let faults = UInt32(CROI_VM_ALLOW_FAULTS)
        check((rw | UInt32(CROI_VM_PERM_EXECUTE) | UInt32(CROI_VM_PERM_GUARDED)) & faults == 0,
              "ALLOW_FAULTS is no permission bit")
        var raw: UInt32 = 0
        var base: UInt64 = 0
        let options = UInt32(CROI_VM_CAN_MAP_READ) | UInt32(CROI_VM_CAN_MAP_WRITE) | UInt32(CROI_VM_RESERVATION)
        check(Sys.call(CROI_SYS_VMAR_ALLOCATE, UInt64(td_runtime_vmar_root) | UInt64(options) << 32, 0, 4 * pageSize,
                       Sys.address(&raw), Sys.address(&base)) == 0, "a reservation for views")
        let views = Handle(adopting: raw)
        func view(_ vmo: borrowing Handle, _ size: UInt64, _ options: UInt32, offset: UInt64 = 0) -> Int64 {
            Sys.call(CROI_SYS_VMAR_MAP_VIEW, views.arg | UInt64(options) << 32, 0, vmo.arg, offset, size)
        }
        func refused(_ vmo: borrowing Handle, _ size: UInt64, _ what: StaticString, offset: UInt64 = 0) {
            check(view(vmo, size, rw, offset: offset), is: Status.notSupported, what)
            check(view(vmo, size, rw | faults, offset: offset), is: 0, what)
        }
        let plain = Handle(vmo: 2 * pageSize)
        check(view(plain, 2 * pageSize, rw), is: 0, "a view of a plain VMO needs no flag")
        check(view(plain, 2 * pageSize, rw | faults), is: 0, "and takes it")
        refused(plain, 3 * pageSize, "a view past a VMO's end")
        refused(plain, 2 * pageSize, "a view past its end from an offset", offset: pageSize)
        let resizable = Handle(vmo: 2 * pageSize, options: UInt64(CROI_VMO_CREATE_RESIZABLE))
        check(view(plain, pageSize, rw), is: 0, "a view to keep")
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(base))!.pointee = 0x5649_4557
        check(view(resizable, pageSize, rw), is: Status.notSupported, "a view of a resizable VMO")
        check(unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(base))!.pointee == 0x5649_4557,
              "a refused view leaves the one that was there")
        refused(resizable, 2 * pageSize, "a resizable VMO's view")
        let discardable = Handle(vmo: 2 * pageSize, options: 1 << 2)
        refused(discardable, 2 * pageSize, "a discardable VMO's view")
        let pager = Handle(creating: CROI_SYS_PAGER_CREATE)
        let port = Port()
        var made: UInt32 = 0
        check(Sys.call(CROI_SYS_PAGER_CREATE_VMO, pager.arg, 0, port.handle.arg, 6, 2 * pageSize,
                       Sys.address(&made)) == 0, "a pager VMO")
        let paged = Handle(adopting: made)
        refused(paged, 2 * pageSize, "a pager-backed VMO's view")
        let snapshot = child(paged, UInt32(CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE), 0, 2 * pageSize)
        refused(snapshot, 2 * pageSize, "a view reading through to a pager")
        check(Sys.call(CROI_SYS_VMAR_DESTROY, views.arg), is: 0, "the reservation destroyed")
    }

    static func zeroRace() {
        let pager = Handle(creating: CROI_SYS_PAGER_CREATE)
        let port = Port()
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_PAGER_CREATE_VMO, pager.arg, 0, port.handle.arg, 3, pageSize, Sys.address(&raw)) == 0,
              "a pager VMO for the ZERO race")
        let paged = Handle(adopting: raw)
        let race = UnsafeMutablePointer<ZeroRace>.allocate(capacity: 1)
        unsafe race.initialize(to: ZeroRace(vmo: paged.raw, pager: pager.raw, port: port.handle.raw))
        let address = UInt64(UInt(bitPattern: race))
        let server = Thread(racePager, address)
        let reader = Thread(raceReader, address)
        let second: UInt64 = 1_000_000_000
        var rounds = 0
        var stuck = false, starved = false
        var lastReads: UInt64 = 0
        var lastProgress = Sys.now()
        while !stuck, !starved, rounds < 3000 || (unsafe race.pointee.reads) <= 100 {
            _ = Sys.call(CROI_SYS_VMO_OP_RANGE, paged.arg, UInt64(CROI_VMO_OP_ZERO), 0, pageSize)
            _ = Sys.call(CROI_SYS_PAGER_OP_RANGE, pager.arg, UInt64(CROI_PAGER_OP_WRITEBACK_BEGIN), paged.arg, 0, pageSize)
            _ = Sys.call(CROI_SYS_PAGER_OP_RANGE, pager.arg, UInt64(CROI_PAGER_OP_WRITEBACK_END), paged.arg, 0, pageSize)
            rounds += 1
            let now = Sys.now()
            let since = unsafe race.pointee.readStart
            if since != 0, now > since, now - since > second { stuck = true }
            let reads = unsafe race.pointee.reads
            if reads != lastReads {
                lastReads = reads
                lastProgress = now
            } else if now > lastProgress, now - lastProgress > second {
                starved = true
            }
        }
        for _ in 0..<100 where !stuck {  // the last read, if any, finishes
            let since = unsafe race.pointee.readStart
            if since == 0 { break }
            let now = Sys.now()
            if now > since, now - since > second { stuck = true }
            Sys.sleep(20_000_000)
        }
        unsafe race.pointee.stopReader = 1
        unsafe race.pointee.stopPager = 1
        // Frees a stuck reader.
        _ = Sys.call(CROI_SYS_PAGER_OP_RANGE, pager.arg, UInt64(CROI_PAGER_OP_FAIL), paged.arg, 0, pageSize,
                     UInt64(bitPattern: -40))
        reader.join()
        server.join()
        let result = unsafe race.pointee
        check(!stuck, "no read waits for a supply that never comes")
        check(!starved && result.reads > 100, "the reader reads on, past 100 reads")
        check(result.slowest < second, "every read finishes promptly")
        check(result.error == 0, "every read maps the page and sees its contents or zeros")
        unsafe race.deallocate()
    }

    /// Supplies every page requested, filled with 'P', until told to stop.
    static let racePager: @convention(c) (UInt64) -> Void = { argument in
        let race = unsafe UnsafeMutablePointer<ZeroRace>(bitPattern: UInt(argument))!
        var packet = croi_port_packet_t()
        while unsafe race.pointee.stopPager == 0 {
            guard unsafe croi_port_wait(race.pointee.port, Sys.now() + 50_000_000, &packet, 0) == 0,
                  packet.type == UInt32(CROI_PKT_TYPE_PAGE_REQUEST),
                  UInt16(truncatingIfNeeded: packet.payload.0) == UInt16(CROI_PAGER_VMO_READ)
            else { continue }
            let aux = Handle(vmo: packet.payload.2)
            let fill = Mapping(aux, length: packet.payload.2)
            for i in 0..<packet.payload.2 { fill[i] = UInt8(ascii: "P") }
            _ = unsafe Sys.call(CROI_SYS_PAGER_SUPPLY_PAGES, UInt64(race.pointee.pager), UInt64(race.pointee.vmo),
                                packet.payload.1, packet.payload.2, aux.arg, 0)
        }
        Thread.exit()
    }

    /// Reads page 0 through a mapping until told to stop, keeping the
    /// slowest read and the first failure.
    static let raceReader: @convention(c) (UInt64) -> Void = { argument in
        let race = unsafe UnsafeMutablePointer<ZeroRace>(bitPattern: UInt(argument))!
        let own = td_runtime_vmar_root
        while unsafe race.pointee.stopReader == 0 {
            let start = Sys.now()
            unsafe race.pointee.readStart = start
            var at: UInt64 = 0
            let status = unsafe croi_vmar_map(own, UInt32(CROI_VM_PERM_READ | CROI_VM_ALLOW_FAULTS), 0, race.pointee.vmo, 0, pageSize, &at)
            var byte: UInt8 = 0
            if status == 0 {
                byte = unsafe UnsafePointer<UInt8>(bitPattern: UInt(at))!.pointee
                _ = croi_vmar_unmap(own, at, pageSize)
            }
            unsafe race.pointee.readStart = 0
            let took = Sys.now() - start
            if took > (unsafe race.pointee.slowest) { unsafe race.pointee.slowest = took }
            if unsafe race.pointee.error == 0 {
                if status != 0 {
                    unsafe race.pointee.error = status
                } else if byte != UInt8(ascii: "P"), byte != 0 {
                    unsafe race.pointee.error = 1
                }
            }
            unsafe race.pointee.reads += 1        }
        Thread.exit()
    }

    /// A syscall's output written into a pager VMO's clean page that user
    /// space has only read (mapped read only until a write dirties it):
    /// the kernel's write faults and the fault makes it writable, as a
    /// user write's does (review, wave 4: on arm64 every permission fault
    /// in the ldtr/sttr accessors was taken for a PAN refusal, since PAN
    /// is set on every entry, and went to recovery: INVALID_ARGS).
    static func kernelWritesCleanPage() {
        let pager = Handle(creating: CROI_SYS_PAGER_CREATE)
        let port = Port()
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_PAGER_CREATE_VMO, pager.arg, 0, port.handle.arg, 9, pageSize, Sys.address(&raw)) == 0,
              "a pager VMO")
        let paged = Handle(adopting: raw)
        let aux = Handle(vmo: pageSize)
        check(Sys.call(CROI_SYS_PAGER_SUPPLY_PAGES, pager.arg, paged.arg, 0, pageSize, aux.arg, 0) == 0,
              "its page supplied, clean")
        let mapping = Mapping(paged, length: pageSize)
        check(mapping[8] == 0, "user space reads it (mapped read only)")
        let other = Handle(vmo: 2 * pageSize)
        let status = Sys.call(CROI_SYS_OBJECT_GET_PROPERTY, other.arg, UInt64(CROI_PROP_VMO_CONTENT_SIZE),
                              mapping.address + 8, 8)
        check(status, is: 0, "a syscall writes its output into the clean page")
        var want: UInt64 = 0
        check(Sys.call(CROI_SYS_OBJECT_GET_PROPERTY, other.arg, UInt64(CROI_PROP_VMO_CONTENT_SIZE), Sys.address(&want), 8)
                  == 0, "the same output into a local")
        var same = true
        for i in UInt64(0)..<8 where mapping[8 + i] != UInt8(truncatingIfNeeded: want >> (8 * i)) { same = false }
        check(same, "what it wrote is there")
    }

    /// vmar_protect can't give what the handle doesn't: not write to a
    /// mapping of a read-only handle, nor to the vDSO.
    static func ceilings() {
        let vmo = Handle(vmo: pageSize)
        let readOnly = Handle(duplicating: vmo, rights: CROI_RIGHT_READ | CROI_RIGHT_MAP)
        let r = UInt32(CROI_VM_PERM_READ)
        let rw = r | UInt32(CROI_VM_PERM_WRITE)
        let mapping = Mapping(readOnly, length: pageSize, permissions: r)
        check(Int64(croi_vmar_protect(td_runtime_vmar_root, rw, mapping.address, pageSize)), is: Status.accessDenied,
              "no write to a mapping of a handle without it")
        check(Int64(croi_vmar_protect(td_runtime_vmar_root, r, mapping.address, pageSize)), is: 0, "read it keeps")
        check(Int64(croi_vmar_protect(td_runtime_vmar_root, rw, td_runtime_vdso_base, pageSize)), is: Status.accessDenied,
              "the vDSO is never writable")
        check(Int64(croi_vmar_protect(td_runtime_vmar_root, r | UInt32(CROI_VM_PERM_EXECUTE), td_runtime_vdso_base,
                                      pageSize)), is: 0, "and stays executable")
    }

    static var read: UInt32 { 1 << 2 }
    static var getProperty: UInt32 { 1 << 6 }
    static var setProperty: UInt32 { 1 << 7 }

    /// Sizes round up to a page, as Zircon's do, and no further than the
    /// address space allows. Two mappings of one VMO share its pages,
    /// across a page boundary too.
    static func sizesAndMappings() {
        let odd = Handle(vmo: 3584)
        var size: UInt64 = 0
        check(unsafe croi_vmo_size(odd.raw, &size) == 0 && size == pageSize,
              "a VMO's size rounds up to a page")
        var out: UInt32 = 0
        check(Sys.call(CROI_SYS_VMO_CREATE, ~0, 0, Sys.address(&out)) == Status.outOfRange,
              "a size that can't round up is out of range")
        let vmo = Handle(vmo: 2 * pageSize)
        let writer = Mapping(vmo, length: 2 * pageSize)
        let reader = Mapping(vmo, length: 2 * pageSize, permissions: UInt32(CROI_VM_PERM_READ))
        check(writer.address != reader.address, "two mappings")
        let start = pageSize - 32
        for i in UInt64(0)..<64 { writer[start + i] = UInt8(truncatingIfNeeded: i) &+ 0x41 }
        var same = true
        for i in UInt64(0)..<64 where reader[start + i] != UInt8(truncatingIfNeeded: i) &+ 0x41 { same = false }
        check(same, "one mapping reads what another wrote, across a page boundary")
    }

    /// An anonymous VMO isn't executable until replaced with a VMEX
    /// resource (the root resource here); the call consumes the handle,
    /// even when it refuses.
    static func executable() {
        let resource = Handle(adopting: td_startup_take(croi_pa_hnd(UInt32(CROI_PA_RESOURCE), 0)))
        let rx = UInt32(CROI_VM_PERM_READ) | UInt32(CROI_VM_PERM_EXECUTE)
        var vmo: UInt32 = 0, other: UInt32 = 0, exec: UInt32 = 0
        var at: UInt64 = 0
        check(Sys.call(CROI_SYS_VMO_CREATE, pageSize, 0, Sys.address(&vmo)) == 0, "a VMO")
        check(unsafe croi_vmar_map(td_runtime_vmar_root, rx, 0, vmo, 0, pageSize, &at) == Status.accessDenied,
              "an anonymous VMO isn't executable")
        check(Sys.duplicate(UInt64(vmo), UInt64(CROI_RIGHT_SAME_RIGHTS), &other) == 0, "a duplicate")
        check(Sys.call(CROI_SYS_VMO_REPLACE_AS_EXECUTABLE, UInt64(other), UInt64(vmo), Sys.address(&exec))
                  == Status.wrongType, "the resource must be a resource")
        check(croi_handle_close(other) == Status.badHandle, "a refusal still consumes the VMO")
        check(Sys.call(CROI_SYS_VMO_REPLACE_AS_EXECUTABLE, UInt64(vmo), resource.arg, Sys.address(&exec)) == 0,
              "replaced as executable")
        let executable = Handle(adopting: exec)
        check(croi_handle_close(vmo) == Status.badHandle, "the old handle is gone")
        _ = Mapping(executable, length: pageSize,
                    permissions: UInt32(CROI_VM_PERM_READ) | UInt32(CROI_VM_PERM_EXECUTE))
    }

    /// The content size reads as the size asked for, at most the VMO's;
    /// cutting it zeroes what was past it.
    static func contentSize() {
        let odd = Handle(vmo: 2 * pageSize + 100)
        var size: UInt64 = 0
        check(unsafe croi_vmo_size(odd.raw, &size) == 0 && size == 3 * pageSize
                  && odd.contentSize == 2 * pageSize + 100, "an unaligned VMO: whole pages, the content size asked for")
        let vmo = Handle(vmo: 2 * pageSize)
        check(vmo.contentSize == 2 * pageSize, "the content size reads as the size until set")
        check(vmo.setContentSize(2 * pageSize + 1) == Status.outOfRange, "not past the VMO")
        let map = Mapping(vmo, length: 2 * pageSize)
        map[3] = UInt8(ascii: "h")
        map[20] = UInt8(ascii: "w")
        map[pageSize + 1] = UInt8(ascii: "p")
        check(vmo.setContentSize(4) == 0 && vmo.contentSize == 4, "set")
        check(map[3] == UInt8(ascii: "h") && map[20] == 0 && map[pageSize + 1] == 0, "cutting zeroes past it")
        check(vmo.setContentSize(2 * pageSize) == 0 && map[20] == 0, "growing it zeroes nothing back")
        let weak = Handle(duplicating: vmo, rights: read | getProperty | setProperty)
        check(weak.setContentSize(8) == Status.accessDenied && weak.contentSize == 2 * pageSize,
              "setting it needs WRITE")
    }

    /// A reference shares its root's content size; a slice has its own,
    /// over its parent's pages.
    static func referencesAndSlices() {
        let grow = Handle(vmo: 2 * pageSize, options: UInt64(CROI_VMO_CREATE_RESIZABLE))
        let ref = child(grow, UInt32(CROI_VMO_CHILD_REFERENCE), 0, 0)
        check(grow.setContentSize(100) == 0 && ref.contentSize == 100, "a reference sees its root's")
        check(ref.setContentSize(50) == 0 && grow.contentSize == 50, "and sets it")
        let big = Handle(vmo: 2 * pageSize)
        let window = child(big, UInt32(CROI_VMO_CHILD_SLICE), pageSize, pageSize)
        let map = Mapping(big, length: 2 * pageSize)
        map[pageSize + 4] = UInt8(ascii: "o")
        map[pageSize + 9] = UInt8(ascii: "x")
        check(window.contentSize == pageSize && window.setContentSize(5) == 0 && window.contentSize == 5
                  && big.contentSize == 2 * pageSize, "a slice has its own")
        check(map[pageSize + 4] == UInt8(ascii: "o") && map[pageSize + 9] == 0, "cutting a slice's zeroes its parent's pages")
        var out: UInt32 = 0
        check(Sys.call(CROI_SYS_VMO_CREATE_CHILD, grow.arg, UInt64(CROI_VMO_CHILD_SLICE), pageSize, pageSize,
                       Sys.address(&out)) == Status.notSupported, "no slices of a resizable VMO")
    }

    /// Through a slice of an anonymous VMO (moved from usertest.c's 656,
    /// D21): an at-least-on-write child reads the parent's pages within the
    /// slice's window and zeros past it, and its writes are its own (a
    /// bootfs file's segments). Every other snapshot and a reference are
    /// refused, a window past the parent or an unaligned one is invalid,
    /// and the parent's cache policy is fixed while the slice lives.
    static func throughSlices() {
        let big = Handle(vmo: 4 * pageSize)
        let parent = Mapping(big, length: 4 * pageSize)
        parent[pageSize + 3] = UInt8(ascii: "S")
        parent[3 * pageSize] = UInt8(ascii: "X")  // past the slice
        let slice = child(big, UInt32(CROI_VMO_CHILD_SLICE), pageSize, 2 * pageSize)
        let copy = child(slice, UInt32(CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE), 0, 3 * pageSize)
        let mine = Mapping(copy, length: 3 * pageSize)
        check(mine[3] == UInt8(ascii: "S"), "an at-least-on-write child through a slice reads its window")
        check(mine[2 * pageSize] == 0, "and zeros past the slice, not the parent's next page")
        mine[4] = UInt8(ascii: "m")
        check(parent[pageSize + 4] == 0 && mine[4] == UInt8(ascii: "m"), "its writes are its own")
        var out: UInt32 = 0
        let create = UInt64(CROI_SYS_VMO_CREATE_CHILD)
        check(Sys.call(create, slice.arg, UInt64(CROI_VMO_CHILD_SNAPSHOT), 0, pageSize, Sys.address(&out))
                  == Status.notSupported
                  && Sys.call(create, slice.arg, UInt64(CROI_VMO_CHILD_SNAPSHOT_MODIFIED), 0, pageSize,
                              Sys.address(&out)) == Status.notSupported
                  && Sys.call(create, slice.arg, UInt64(CROI_VMO_CHILD_REFERENCE), 0, 0, Sys.address(&out))
                  == Status.notSupported,
              "other snapshots and a reference through a slice are refused")
        check(Sys.call(create, slice.arg, UInt64(CROI_VMO_CHILD_SLICE), pageSize, 2 * pageSize, Sys.address(&out))
                  == Status.invalidArgs, "a slice past its parent is invalid")
        check(Sys.call(CROI_SYS_VMO_CREATE_CHILD, big.arg, UInt64(CROI_VMO_CHILD_SLICE), 100, pageSize,
                       Sys.address(&out)) == Status.invalidArgs, "an unaligned slice is invalid")
        check(Sys.call(CROI_SYS_VMO_SET_CACHE_POLICY, big.arg, UInt64(CROI_CACHE_POLICY_UNCACHED)) == Status.badState,
              "a sliced VMO's cache policy is fixed")
    }

    static func child(_ parent: borrowing Handle, _ options: UInt32, _ offset: UInt64, _ length: UInt64) -> Handle {
        var out: UInt32 = 0
        check(Sys.call(CROI_SYS_VMO_CREATE_CHILD, parent.arg, UInt64(options), offset, length, Sys.address(&out)) == 0,
              "a child VMO")
        return Handle(adopting: out)
    }

    /// An UNBOUNDED VMO's content size is the size asked for; cutting it
    /// zeroes far out, at the cost of what is committed.
    static func unbounded() {
        let far: UInt64 = 1 << 60
        let vmo = Handle(vmo: 3 * pageSize, options: UInt64(CROI_VMO_CREATE_UNBOUNDED))
        check(vmo.contentSize == 3 * pageSize, "UNBOUNDED: the size asked for")
        let map = Mapping(vmo, offset: far, length: pageSize)
        map[4] = UInt8(ascii: "U")
        check(vmo.setContentSize(10) == 0 && vmo.contentSize == 10 && map[4] == 0, "cut: zero far out")
    }

    /// One VMO's size lock: a content size change waiting for its pager
    /// holds it, so vmo_set_size of that VMO waits, while another VMO's
    /// change goes ahead (review 2: one global lock stalled it).
    struct SizeWork {
        var vmo: UInt32
        var resize: Bool
        var value: UInt64
        var result: Int64 = 1
    }

    static func sizeLock() {
        let pager = Handle(creating: CROI_SYS_PAGER_CREATE)
        let port = Port()
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_PAGER_CREATE_VMO, pager.arg, UInt64(CROI_VMO_RESIZABLE), port.handle.arg, 5,
                       4 * pageSize, Sys.address(&raw)) == 0, "a pager VMO")
        let paged = Handle(adopting: raw)
        let anon = Handle(vmo: 4 * pageSize)
        let work = UnsafeMutablePointer<SizeWork>.allocate(capacity: 3)
        unsafe work.initialize(to: SizeWork(vmo: paged.raw, resize: false, value: 10))  // needs page 0
        unsafe (work + 1).initialize(to: SizeWork(vmo: anon.raw, resize: false, value: 100))
        unsafe (work + 2).initialize(to: SizeWork(vmo: paged.raw, resize: true, value: 2 * pageSize))
        let entry: @convention(c) (UInt64) -> Void = { argument in
            let work = unsafe UnsafeMutablePointer<SizeWork>(bitPattern: UInt(argument))!
            let vmo = unsafe UInt64(work.pointee.vmo)
            var value = unsafe work.pointee.value
            unsafe work.pointee.result = work.pointee.resize
                ? Sys.call(CROI_SYS_VMO_SET_SIZE, vmo, value)
                : Sys.call(CROI_SYS_OBJECT_SET_PROPERTY, vmo, UInt64(CROI_PROP_VMO_CONTENT_SIZE), Sys.address(&value), 8)
            Thread.exit()
        }
        let address = UInt64(UInt(bitPattern: work))
        let blocked = Thread(entry, address)
        guard let request = port.next(deadline: Sys.now() + 5_000_000_000) else {
            return check(false, "the pager is asked for page 0")
        }
        check(request.type == UInt32(CROI_PKT_TYPE_PAGE_REQUEST), "a page request")
        Sys.sleep(20_000_000)
        let other = Thread(entry, address + UInt64(MemoryLayout<SizeWork>.stride))
        let resizer = Thread(entry, address + 2 * UInt64(MemoryLayout<SizeWork>.stride))
        let otherEnded = other.ended(by: Sys.now() + 1_000_000_000)
        let otherResult = unsafe (work + 1).pointee.result
        check(otherEnded && otherResult == 0, "another VMO's size changes meanwhile")
        other.join()
        check(!resizer.ended(by: Sys.now() + 50_000_000), "vmo_set_size of the same VMO waits")
        let aux = Handle(vmo: 4 * pageSize)
        check(Sys.call(CROI_SYS_PAGER_SUPPLY_PAGES, pager.arg, paged.arg, 0, 4 * pageSize, aux.arg, 0) == 0,
              "the pager answers")
        blocked.join()
        resizer.join()
        var size: UInt64 = 0
        let results = unsafe (work.pointee.result, (work + 2).pointee.result)
        check(results == (0, 0), "both land once supplied")
        check(unsafe croi_vmo_size(paged.raw, &size) == 0 && size == 2 * pageSize
                  && paged.contentSize == 2 * pageSize, "the resize came second")
        unsafe work.deallocate()
    }

    /// What a fault reports (D37): with vmo_read cut, a reader learns why
    /// a page couldn't be had from its fault's exception, whose synth_code
    /// is the status, as in Zircon: the pager's FAIL status, BAD_STATE
    /// once the pager detached, OUT_OF_RANGE past a shrunk end, NOT_FOUND
    /// for a discarded VMO, ACCESS_DENIED for a write the mapping doesn't
    /// allow. The faults come to this process's exception channel.
    static func faultStatuses() {
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, UInt64(td_runtime_process_self), 0, Sys.address(&raw)) == 0,
              "this process's exception channel")
        let channel = Handle(adopting: raw)
        let pager = Handle(creating: CROI_SYS_PAGER_CREATE)
        let port = Port()
        check(Sys.call(CROI_SYS_PAGER_CREATE_VMO, pager.arg, 0, port.handle.arg, 7, 2 * pageSize, Sys.address(&raw)) == 0,
              "a pager VMO")
        let paged = Handle(adopting: raw)
        let map = Mapping(paged, length: 2 * pageSize, permissions: UInt32(CROI_VM_PERM_READ))
        let reader = Thread(touch, map.address)
        let request = port.next(deadline: Sys.now() + 5_000_000_000)
        check(request?.type == UInt32(CROI_PKT_TYPE_PAGE_REQUEST), "a fault asks the pager")
        check(Sys.call(CROI_SYS_PAGER_OP_RANGE, pager.arg, UInt64(CROI_PAGER_OP_FAIL), paged.arg, 0, pageSize,
                       UInt64(bitPattern: -40)) == 0, "the pager fails it")
        check(faultStatus(channel, reader) == -40, "the fault carries the pager's status (IO)")
        check(Sys.call(CROI_SYS_PAGER_DETACH_VMO, pager.arg, paged.arg) == 0, "the pager detached")
        check(faultStatus(channel, Thread(touch, map.address + pageSize)) == Status.badState, "then BAD_STATE")

        let resizable = Handle(vmo: 2 * pageSize, options: UInt64(CROI_VMO_CREATE_RESIZABLE))
        let whole = Mapping(resizable, length: 2 * pageSize)
        check(Sys.call(CROI_SYS_VMO_SET_SIZE, resizable.arg, pageSize) == 0, "a VMO shrunk under its mapping")
        check(faultStatus(channel, Thread(touch, whole.address + pageSize)) == Status.outOfRange, "OUT_OF_RANGE past its end")

        let discardable = Handle(vmo: pageSize, options: UInt64(CROI_VMO_CREATE_DISCARDABLE))
        var state = croi_vmo_lock_state_t()
        check(Sys.call(CROI_SYS_VMO_OP_RANGE, discardable.arg, UInt64(CROI_VMO_OP_LOCK), 0, pageSize, Sys.address(&state),
                       UInt64(MemoryLayout<croi_vmo_lock_state_t>.size)) == 0, "a discardable VMO locked")
        let kept = Mapping(discardable, length: pageSize)
        kept[0] = 1
        check(Sys.call(CROI_SYS_VMO_OP_RANGE, discardable.arg, UInt64(CROI_VMO_OP_UNLOCK), 0, pageSize) == 0
                  && MemorySuite.hook(6, 6) == 0 && MemorySuite.hook(7, 100, 6) >= 1, "unlocked, aged and discarded")
        check(faultStatus(channel, Thread(touch, kept.address)) == Status.notFound, "NOT_FOUND once discarded")

        let readOnly = Mapping(Handle(vmo: pageSize), length: pageSize, permissions: UInt32(CROI_VM_PERM_READ))
        check(faultStatus(channel, Thread(touch, readOnly.address | 1)) == Status.accessDenied,
              "ACCESS_DENIED for a write the mapping doesn't allow")
    }

    /// Reads the byte at `argument`, or writes it if bit 0 is set, then exits.
    static let touch: @convention(c) (UInt64) -> Void = { argument in
        let byte = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(argument & ~1))!
        if argument & 1 != 0 {
            unsafe byte.pointee = 1
        } else {
            _ = Sys.call(CROI_SYS_NULL, UInt64(unsafe byte.pointee))  // used, so it is read
        }
        Thread.exit()
    }

    /// The status `thread`'s page fault reported on `channel`; the thread
    /// is ended. nil if no page fault came.
    static func faultStatus(_ channel: borrowing Handle, _ thread: consuming Thread) -> Int64? {
        var info = croi_exception_info_t()
        guard let exception = ObjectSuite.exception(on: channel, &info) else {
            thread.join()
            return nil
        }
        var report = croi_exception_report_t()
        let reported = Sys.call(CROI_SYS_OBJECT_GET_INFO, thread.handle.arg, UInt64(CROI_INFO_THREAD_EXCEPTION_REPORT),
                                Sys.address(&report), UInt64(MemoryLayout<croi_exception_report_t>.size), 0, 0)
        var ending = UInt32(CROI_EXCEPTION_STATE_THREAD_EXIT)
        check(Sys.call(CROI_SYS_OBJECT_SET_PROPERTY, exception.arg, UInt64(CROI_PROP_EXCEPTION_STATE),
                       Sys.address(&ending), 4) == 0, "the faulting thread ended")
        _ = consume exception
        thread.join()
        guard reported == 0, info.type == UInt32(CROI_EXCP_FATAL_PAGE_FAULT) else { return nil }
        return Int64(Int32(bitPattern: report.context.synth_code))
    }

    /// K14h, from usertest.c's copy_race when V1 cut vmo_read (D37): the
    /// kernel copies a VMO's page under its VMO's lock, which
    /// process_read_memory still does. A writer fills a page with 'V' and
    /// decommits it, over and over; a polluter does the same with 'J' in a
    /// VMO of its own, so a freed page soon holds 'J'. A reader copying a
    /// page after it was freed would see a 'J'.
    struct Race {
        var vmo: UInt32
        var byte: UInt8
        var stop: UInt32 = 0
    }

    static func copyRace() {
        let shared = Handle(vmo: pageSize)
        let polluted = Handle(vmo: pageSize)
        let work = UnsafeMutablePointer<Race>.allocate(capacity: 2)
        unsafe work.initialize(to: Race(vmo: shared.raw, byte: UInt8(ascii: "V")))
        unsafe (work + 1).initialize(to: Race(vmo: polluted.raw, byte: UInt8(ascii: "J")))
        let address = UInt64(UInt(bitPattern: work))
        let writer = Thread(filler, address)
        let polluter = Thread(filler, address + UInt64(MemoryLayout<Race>.stride))
        let view = Mapping(shared, length: pageSize, permissions: UInt32(CROI_VM_PERM_READ))
        let viewed = view.address
        var page = InlineArray<4096, UInt8>(repeating: 0)
        let end = Sys.now() + 300_000_000
        var clean = true
        var reads = 0
        while Sys.now() < end && clean {
            var actual: UInt64 = 0
            var span = page.mutableSpan
            let status = span.withUnsafeMutableBytes { bytes in
                unsafe Sys.call(CROI_SYS_PROCESS_READ_MEMORY, UInt64(td_runtime_process_self), viewed,
                                UInt64(UInt(bitPattern: bytes.baseAddress)), pageSize, Sys.address(&actual))
            }
            guard status == 0 else { break }
            reads += 1
            for i in 0..<4096 where page[i] == UInt8(ascii: "J") { clean = false }
        }
        unsafe work.pointee.stop = 1
        unsafe (work + 1).pointee.stop = 1
        writer.join()
        polluter.join()
        check(clean, "no read sees a freed page's new contents")
        check(reads > 0, "process_read_memory reads the page")
        unsafe work.deallocate()
    }

    /// Fills its VMO's page with its byte through a mapping and decommits
    /// it, over and over until told to stop.
    static let filler: @convention(c) (UInt64) -> Void = { argument in
        let race = unsafe UnsafeMutablePointer<Race>(bitPattern: UInt(argument))!
        let vmo = unsafe UInt64(race.pointee.vmo)
        let byte = unsafe race.pointee.byte
        let own = td_runtime_vmar_root
        var at: UInt64 = 0
        check(unsafe croi_vmar_map(own, UInt32(CROI_VM_PERM_READ | CROI_VM_PERM_WRITE), 0,
                                   UInt32(truncatingIfNeeded: vmo), 0, pageSize, &at) == 0, "a filler's mapping")
        let page = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(at))!
        while unsafe race.pointee.stop == 0 {
            for i in 0..<Int(pageSize) { unsafe page[i] = byte }
            _ = Sys.call(CROI_SYS_VMO_OP_RANGE, vmo, UInt64(CROI_VMO_OP_DECOMMIT), 0, pageSize)
        }
        _ = croi_vmar_unmap(own, at, pageSize)
        Thread.exit()
    }

    /// vmar_map, vmar_unmap and vmar_protect take arrays (D42): a map
    /// stops at its first failure, leaving what it mapped; an unmap or a
    /// protect goes on past a range that fails.
    static func vmarBatches() {
        let vmo = Handle(vmo: 4 * pageSize)
        let own = td_runtime_vmar_root
        let rw = UInt32(CROI_VM_PERM_READ | CROI_VM_PERM_WRITE)
        var maps = InlineArray<4, croi_vmar_map_item_t>(
            repeating: croi_vmar_map_item_t(vmo: vmo.raw, options: rw, vmar_offset: 0, vmo_offset: 0, len: pageSize,
                                            addr: 0, status: 1, reserved: 0))
        maps[1].vmo_offset = pageSize
        maps[2].vmo = 0  // no handle
        maps[3].vmo_offset = 3 * pageSize
        check(Sys.call(CROI_SYS_VMAR_MAP, UInt64(own), Sys.address(&maps), 4) == 2, "two of four mapped")
        check(maps[0].status == 0 && maps[1].status == 0 && Int64(maps[2].status) == Status.badHandle
                  && maps[3].status == 1 && maps[3].addr == 0, "the third failed, and the fourth was never tried")
        let first = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(maps[0].addr))!
        let second = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(maps[1].addr))!
        unsafe first.pointee = 0x5A
        unsafe second.pointee = 0xA5
        check(unsafe first.pointee == 0x5A && maps[0].addr != maps[1].addr, "each its own page")

        let range = croi_vmar_range_t(addr: maps[0].addr, len: pageSize, options: UInt32(CROI_VM_PERM_READ), status: 1)
        var ranges = InlineArray<3, croi_vmar_range_t>(repeating: range)
        ranges[1].addr = 0  // outside the VMAR
        ranges[2].addr = maps[1].addr
        check(Sys.call(CROI_SYS_VMAR_PROTECT, UInt64(own), Sys.address(&ranges), 3) == 2
                  && ranges[0].status == 0 && Int64(ranges[1].status) == Status.invalidArgs && ranges[2].status == 0,
              "a protect goes on past a range that fails")
        check(unsafe first.pointee == 0x5A && second.pointee == 0xA5, "still readable")
        for i in 0..<3 { ranges[i].options = 0 }
        ranges[1].options = 1  // unmap takes none
        check(Sys.call(CROI_SYS_VMAR_UNMAP, UInt64(own), Sys.address(&ranges), 3) == 2
                  && ranges[0].status == 0 && Int64(ranges[1].status) == Status.invalidArgs && ranges[2].status == 0,
              "an unmap too")
        check(Sys.call(CROI_SYS_VMAR_MAP, UInt64(own), Sys.address(&maps), 0) == Status.invalidArgs
                  && Sys.call(CROI_SYS_VMAR_UNMAP, UInt64(own), Sys.address(&ranges), 65) == Status.invalidArgs,
              "a count of 0 or over 64 is refused")
    }
}
