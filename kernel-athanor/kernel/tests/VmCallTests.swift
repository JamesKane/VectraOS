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
            #expect(Self.call(.memCreate, 1, 2).status == .invalid)
            #expect(Self.call(.memCreate, 0, 0).status == .noMemory)
        }
    }
}
