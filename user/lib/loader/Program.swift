// SPDX-License-Identifier: BSD-3-Clause

import Sys

/// A PIE loaded into a new domain by the process that starts it (D124):
/// the program and each DT_NEEDED name, breadth first, `lib/NAME` of the
/// bootfs image it is in, each linked in this process (system/ld's LinkSet) and
/// mapped at a random place in the new domain (`Image`): its code and its
/// read-only data are every process's (`SharedCode`), the rest its own copy.
/// Every symbol is bound before the program runs. A
/// program that needs no library is a set of one, its relocations its own
/// addresses. Then a stack as its PT_GNU_STACK asks, with the first
/// thread's block and TLS at its top, and, for a program with libraries, a
/// record of the set above them (croi_link_map_t, processargs.h,
/// linkmap(6)) for its runtime: the TLS blocks to lay out, the
/// initializers to run and the objects dl_iterate_phdr reports.
///
/// The libraries promise no ABI from one build to the next (D124: no
/// library evolution), so an object linked against a library notes that
/// library's GNU build ID (vx library-note, a note of owner "croi"), and a
/// library whose build ID differs is refused before anything is bound.
///
/// The program itself may instead be a file this process holds in a Memory
/// of its own (`load(copy:)`): one of a volume. Its libraries are still
/// bootfs's. Unlike the boot image's programs it can be of another build
/// than the kernel, so the stamp it carries must be this program's own.
///
/// A fixed-address program (ET_EXEC) is Sys's `Spawn.load`'s.
public enum Program {
    static var pageSize: UInt64 { ElfImage.pageSize }

    /// Whether `file` is a program this loads: an ELF file of type ET_DYN.
    public static func isPIE(_ file: RawSpan) -> Bool {
        (try? file.elfRead(UInt16.self, at: 16, else: ElfImage.Error("type"))) == ElfImage.Kind.pie.rawValue
    }

    /// Loads the program `name` of `bootfs`, the image `shared` is of, into a
    /// new domain that holds `authority`; its stack is `stackPages`, or what the program asks for
    /// if that is more. It can be told (`give`) and started like any other
    /// `Spawned`.
    public static func load(_ bootfs: Bootfs, _ name: String, shared: SharedCode, me: UInt64, sched: UInt64, authority: UInt64,
                            stackPages: UInt64) throws(LoadFailure) -> Spawned {
        guard let found = bootfs.find(name) else { throw LoadFailure("\(name): not in bootfs") }
        return try load(name, at: bootfs.base + found.offset, length: found.length, offset: found.offset, code: shared,
                        bootfs, shared: shared, me: me, sched: sched, authority: authority, stackPages: stackPages)
    }

    /// The same for a program whose file is the first `length` bytes of
    /// `copy`, a Memory this process made and filled and which nothing
    /// writes from now on (its handle stays the caller's, and may be closed
    /// after). Its code is this process's alone.
    public static func load(copy: borrowing Handle, length: UInt64, _ name: String, _ bootfs: Bootfs, shared: SharedCode, me: UInt64,
                            sched: UInt64, authority: UInt64, stackPages: UInt64) throws(LoadFailure) -> Spawned {
        let own: SharedCode, mapping: Mapping
        do throws(Status) {
            own = try SharedCode(image: copy.raw)
            mapping = try Mapping(copy, length: length, writable: false)
        } catch { throw LoadFailure("\(name): can't map its file", error) }
        try checkInterface(name, unsafe RawSpan(_unsafeStart: UnsafeRawPointer(bitPattern: UInt(mapping.base))!, byteCount: Int(length)))
        let made = try load(name, at: mapping.base, length: length, offset: 0, code: own,
                        bootfs, shared: shared, me: me, sched: sched, authority: authority, stackPages: stackPages)
        _ = consume mapping
        return made
    }

    /// The program `name`, its file `length` bytes mapped at `base` and
    /// `offset` bytes into the image of `code`, and its libraries, `bootfs`'s,
    /// whose code `shared` has.
    static func load(_ name: String, at base: UInt64, length: UInt64, offset: UInt64, code: SharedCode, _ bootfs: Bootfs, shared: SharedCode,
                     me: UInt64, sched: UInt64, authority: UInt64, stackPages: UInt64) throws(LoadFailure) -> Spawned {
        var place = try firstPlace()
        var set = LinkSet(machine: ElfImage.machine)
        var images: [Image] = []
        var builds: [Notes] = []
        defer { for i in images { i.done() } }
        var next: String? = name
        while let who = next {
            var at = base, size = length, start = offset
            if !images.isEmpty {
                guard let found = bootfs.find("lib/" + who) else {
                    throw LoadFailure("\(name): needs \(who), which bootfs's lib/ doesn't have")
                }
                (at, size, start) = (bootfs.base + found.offset, found.length, found.offset)
            }
            let file = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(bitPattern: UInt(at))!, byteCount: Int(size))
            let elf: ElfImage
            do throws(ElfImage.Error) { elf = try ElfImage(parsing: file) } catch { throw LoadFailure("\(who): \(error.reason)") }
            guard elf.kind == .pie, let dynamic = elf.dynamic else { throw LoadFailure("\(who): not position independent") }
            builds.append(notes(file))
            let image = try Image(who, elf, bytes: file, file: start, build: builds[builds.count - 1].buildID, runs: place,
                                  shared: images.isEmpty ? code : shared)
            images.append(image)
            place = try nextPlace(after: place + elf.size)
            let bias = UInt(image.delta)
            var object: DynamicObject
            do throws(LinkError) {
                object = try DynamicObject(bias: bias, view: UInt(image.viewDelta), dynamicAt: UInt(dynamic), machine: ElfImage.machine)
            } catch { throw LoadFailure("\(who): \(describe(error))") }
            object.writable = image.writableView
            var tls: LinkSet.TLS? = nil
            if let t = elf.tlsSegment {
                tls = LinkSet.TLS(image: bias &+ UInt(t.vaddr), fileSize: Int(t.fileSize), size: Int(t.size), align: Int(t.align))
            }
            set.add(who, object, tls: tls)
            next = set.nextNeeded()
        }
        // Each library from the build each object was linked against.
        for k in builds.indices {
            for (soname, id) in builds[k].linked {
                guard let i = set.index(of: soname), builds[i].buildID != id else { continue }
                throw stale(set.members[k].nameBytes, set.members[i].nameBytes)
            }
        }
        set.layOutTLS()
        do throws(LinkSet.BindError) { try set.bind() } catch { throw LoadFailure("\(error.object): \(describe(error.error))") }

        let made = sys(Call.domainCreate, authority)
        guard made.status == 0 else { throw LoadFailure("\(name): can't make its domain", Status(raw: made.status)) }
        let domain = made.r1
        do throws(LoadFailure) {
            for i in images { try i.map(into: domain) }
            shared.counts.processes += 1
            let record = images.count > 1 ? handover(set, images) : []
            let pages = max(stackPages, ((images[0].elf.stackSize ?? 0) + pageSize - 1) / pageSize)
            let stack = try makeStack(name, in: domain, pages: pages, record: record, threadArea: set.threadArea)
            var spawned = Spawned(domain: domain, entry: images[0].elf.entry &+ images[0].delta, me: me, sched: sched,
                                  stackTop: stack.top, tls: stack.tls, linkMap: stack.record)
            spawned.path = ProgramCall.bytes(name)
            for k in images.indices { spawned.code += images[k].loaded(k == 0 ? name : "lib/" + images[k].name) }
            return spawned
        } catch {
            _ = sys(Call.domainKill, domain, 0)
            close(raw: domain)
            throw error
        }
    }

    /// A random word of the kernel's.
    static func random() throws(LoadFailure) -> UInt64 {
        let r = sys(Call.random)
        guard r.status == 0 else { throw LoadFailure("no random place to load at", Status(raw: r.status)) }
        return r.r1
    }

    /// Where the first object goes: one of 2^22 pages (16 GiB) above
    /// 0x28_0000_0000, past the stack and whatever the program maps itself.
    static func firstPlace() throws(LoadFailure) -> UInt64 { 0x28_0000_0000 + (try random() & 0x3F_FFFF) * pageSize }

    /// Where the next object goes: up to 2^16 pages past `end`, and at
    /// least one, which nothing maps.
    static func nextPlace(after end: UInt64) throws(LoadFailure) -> UInt64 { end + (1 + (try random() & 0xFFFF)) * pageSize }

    /// A stack of `pages` pages in `domain`, and at its top, for the first
    /// thread: `record`, then the thread's block and TLS around the thread
    /// pointer it is to start with (`threadArea`, as system/sys/floor's
    /// Thread.swift lays them out: the block's 64 bytes from the pointer on
    /// amd64, below it on arm64). Only the block's first word is written
    /// here, its own address, by which the floor finds it.
    static func makeStack(_ name: String, in domain: UInt64, pages: UInt64, record: [UInt8],
                          threadArea: (align: Int, below: Int, above: Int)) throws(LoadFailure)
        -> (top: UInt64, tls: UInt64, record: UInt64) {
        let length = pages * pageSize, base = Spawned.stackBase
        let recordAt = (base + length - UInt64(record.count)) & ~15
        let align = UInt64(max(threadArea.align, 16)), blockSize: UInt64 = 64
        #if arch(x86_64)
            let tls = (recordAt - blockSize) & ~(align - 1)
            let block = tls, top = (tls - UInt64(threadArea.below)) & ~15
        #else
            let tls = (recordAt - UInt64(threadArea.above)) & ~(align - 1)
            let block = tls - blockSize, top = block & ~15
        #endif
        guard base + length - top + 4096 <= length else { throw LoadFailure("\(name): its stack is too small for its objects and TLS") }
        let memory = sys(Call.memCreate, pages, 0)
        guard memory.status == 0 else { throw LoadFailure("\(name): no memory for its stack", Status(raw: memory.status)) }
        defer { close(raw: memory.r1) }
        let view = sys(Call.vmMap, Process.own, memory.r1, 0, length, 0, Prot.read | Prot.write)
        guard view.status == 0 else { throw LoadFailure("\(name): can't fill its stack", Status(raw: view.status)) }
        store64(view.r1 + (block - base), block)
        if !record.isEmpty {
            var placed = record
            rebase(&placed, to: UInt(recordAt))
            for i in 0..<placed.count { store8(view.r1 + (recordAt - base) + UInt64(i), UInt64(placed[i])) }
        }
        _ = sys(Call.vmUnmap, Process.own, view.r1, length)
        let mapped = sys(Call.vmMap, domain, memory.r1, 0, length, base, Prot.read | Prot.write)
        guard mapped.status == 0 else { throw LoadFailure("\(name): can't map its stack", Status(raw: mapped.status)) }
        return (top, tls, record.isEmpty ? 0 : recordAt)
    }
}
