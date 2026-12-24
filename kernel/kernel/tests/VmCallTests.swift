// [BM] mem_create, vm_map, vm_unmap and vm_protect through registers, on the host: a handle's rights decide what a mapping may allow.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct VmCallTests {
        nonisolated(unsafe) static var memArena: UInt64 = 0, domArena: UInt64 = 0, table: UInt64 = 0
        static func arena(_ k: Kind) -> UInt64 { k == .domain ? domArena : memArena }
        static func setup() -> UInt64 {            // the calling domain's handle to its own Domain
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 32)); _ = FrameTable.boot()
            memArena = FrameTable.alloc()!; domArena = FrameTable.alloc()!; table = FrameTable.alloc()!
            _ = Arena.format(at: memArena, bytes: 4096, kind: .memory); _ = Arena.format(at: domArena, bytes: 4096, kind: .domain)
            _ = CapTable.format(at: table, bytes: 4096)
            let rec = Domain.create()!
            let o = Arena.allocate(domArena, data: rec)!
            return CapTable.install(table, kind: .domain, index: o.index, objectGeneration: o.generation, rights: Rights(bits: Rights.manage.bits | Rights.grant.bits))!.raw
        }
        static func call(_ c: Call, _ a: UInt64...) -> SyscallResult {
            let p = a + [UInt64](repeating: 0, count: 6 - a.count)
            return Syscall.dispatch(table: table, arena: arena, number: UInt64(c.rawValue), p[0], p[1], p[2], p[3], p[4], p[5])
        }

        @Test func createMapProtectUnmap() throws {
            let d = Self.setup()
            let m = Self.call(.memCreate, 4, 0)
            #expect(m.status == .ok && m.r1 != 0)
            let map = Self.call(.vmMap, d, m.r1, 0, 4 * 4096, 0, 3)
            #expect(map.status == .ok && map.r1 == Crucible.userBase)
            let rec = Arena.data(Self.domArena, Handle(raw: d).slot)
            #expect(Domain.fault(rec, map.r1, want: .write))
            #expect(Self.call(.vmProtect, d, map.r1, 4096, 1).status == .ok)
            #expect(try #require(Crucible.translate(Domain.root(rec), map.r1)).access == .read)
            #expect(Self.call(.vmUnmap, d, map.r1, 4 * 4096).status == .ok && Domain.mappingCount(rec) == 0)
        }

        /// The support page is in every domain's tables and in no list: nothing maps over it, and what is asked of a range with it in leaves it there, the
        /// kernel's frame, read-only. A mapping over it would be given that frame by the first write.
        @Test func nothingMapsOverTheSupportPage() throws {
            let d = Self.setup(), page = SupportPage.address
            let frame = try #require(FrameTable.alloc())
            unsafe SupportPage.frame = frame
            defer { unsafe SupportPage.frame = 0 }
            let record = Crucible.readWord(FrameTable.recordAddress(frame))
            let one = try #require(Domain.create()), two = try #require(Domain.create())
            let o = try #require(Arena.allocate(Self.domArena, data: one))
            let h = try #require(CapTable.install(Self.table, kind: .domain, index: o.index, objectGeneration: o.generation, rights: Rights(bits: Rights.manage.bits))).raw
            func untouched() -> Bool {
                [one, two].allSatisfy { let t = Crucible.translate(Domain.root($0), page); return t?.pa == frame && t?.access == .read }
                    && Crucible.readWord(FrameTable.recordAddress(frame)) == record && FrameTable.state(of: frame) == .allocated
            }
            #expect(d != 0 && untouched())
            let m = Self.call(.memCreate, 4, 0).r1
            let hints: [(UInt64, UInt64)] = [(page, 1), (page - 4096, 2), (page - 4096, 3), (page, 2)]                 // exactly there, up to its end, across it, from it on
            for (hint, pages) in hints {
                #expect(Self.call(.vmMap, h, m, 0, pages * 4096, hint, 3).status == .invalid)
                #expect(Domain.mapDevice(one, firstPage: 1 << 30, objectPages: 4, offset: 0, pages: pages, hint: hint, access: Access(bits: 3), ceiling: Access(bits: 3)).0 == .invalid)
                #expect(!Domain.fault(one, page, want: .write) && untouched())
                #expect(Self.call(.vmProtect, h, hint, pages * 4096, 3).status == .invalid && untouched())
                #expect(Self.call(.vmUnmap, h, hint, pages * 4096).status == .ok && untouched())                        // a hole is no error
            }
            // Its neighbours are the program's, and an unmap across all three leaves it.
            #expect(Self.call(.vmMap, h, m, 0, 4096, page - 4096, 3).status == .ok && Self.call(.vmMap, h, m, 4096, 4096, page + 4096, 3).status == .ok)
            #expect(Domain.fault(one, page - 4096, want: .write) && Domain.fault(one, page + 4096, want: .write) && untouched())
            #expect(Self.call(.vmProtect, h, page - 4096, 3 * 4096, 1).status == .invalid && untouched())
            #expect(Self.call(.vmUnmap, h, page - 4096, 3 * 4096).status == .ok && Domain.mappingCount(one) == 0 && untouched())
            // The search for a free run: all below it taken but two pages, it gives those and then says there is none, whatever is free above.
            let below = (page - Crucible.userBase) / 4096 - 2
            #expect(Domain.mapDevice(one, firstPage: 1, objectPages: below, offset: 0, pages: below, hint: Crucible.userBase, access: .read, ceiling: .read).0 == .ok)
            #expect(Self.call(.vmMap, h, m, 0, 3 * 4096, 0, 3).status == .noMemory && untouched())
            #expect(Self.call(.vmMap, h, m, 0, 2 * 4096, 0, 3).r1 == page - 2 * 4096)
            #expect(Self.call(.vmMap, h, m, 0, 4096, 0, 3).status == .noMemory && untouched())
            // Domains end, and the frame is as it was.
            Domain.destroy(one)
            #expect(Crucible.translate(Domain.root(two), page)?.pa == frame && Crucible.readWord(FrameTable.recordAddress(frame)) == record && FrameTable.state(of: frame) == .allocated)
        }

        @Test func aMemoryHandleNeverAllowsExecuteAndWXIsRefused() {
            let d = Self.setup()
            let m = Self.call(.memCreate, 1, 0).r1
            #expect(Self.call(.vmMap, d, m, 0, 4096, 0, 4).status == .noRights)              // exec: the handle has no MAP_EXEC
            #expect(Self.call(.vmMap, d, m, 0, 4096, 0, 6).status == .noRights)              // write + exec
            #expect(Self.call(.vmMap, d, m, 0, 4096, 0, 8).status == .invalid)               // a protection bit that does not exist
            #expect(Self.call(.vmMap, d, m, 0, 4096, 0, 0).status == .invalid)
            #expect(Self.call(.vmMap, d, m, 0, 100, 0, 1).status == .invalid)                // not page-sized
            #expect(Self.call(.vmMap, d, m, 4096, 4096, 0, 1).status == .invalid)            // past the object
        }

        @Test func rightsOfTheHandlesDecide() {
            let d = Self.setup()
            let m = Self.call(.memCreate, 1, 0).r1
            let ro = Self.call(.capCopy, m, UInt64(Rights.mapRead.bits)).r1                  // a read-only handle
            #expect(Self.call(.vmMap, d, ro, 0, 4096, 0, 3).status == .noRights)
            #expect(Self.call(.vmMap, d, ro, 0, 4096, 0, 1).status == .ok)
            let noManage = Self.call(.capCopy, d, UInt64(Rights.grant.bits)).r1
            #expect(Self.call(.vmMap, noManage, m, 0, 4096, 0, 1).status == .noRights)       // a Domain handle without MANAGE
            #expect(Self.call(.vmMap, m, m, 0, 4096, 0, 1).status == .badHandle)             // a Memory handle is not a Domain
            #expect(Self.call(.memCreate, 1, 4).status == .invalid)
            #expect(Self.call(.memCreate, 0, 0).status == .invalid)
        }
    }
}
