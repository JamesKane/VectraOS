// [BM] lease and windows through registers, on the host: the root lease needs the HARDWARE authority, a window is never over memory, and
// a window maps as Device memory that no frame backs.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct HardwareTests {
        nonisolated(unsafe) static var arenas: [UInt64] = [UInt64](repeating: 0, count: 32)
        nonisolated(unsafe) static var table: UInt64 = 0, dom: UInt64 = 0, rec: UInt64 = 0
        static func arena(_ k: Kind) -> UInt64 { arenas[Int(k.rawValue)] }
        static func setup(authority: UInt64, pool: UInt64? = nil) -> UInt64 {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 32)); _ = FrameTable.boot(pool: pool)
            for k in [Kind.domain, .memory, .lease, .window, .line, .stream, .trap] {
                arenas[Int(k.rawValue)] = FrameTable.alloc()!
                _ = Arena.format(at: arenas[Int(k.rawValue)], bytes: 4096, kind: k)
            }
            table = FrameTable.alloc()!
            _ = Lines.boot()
            _ = CapTable.format(at: table, bytes: 4096)
            rec = Domain.create()!
            Domain.setAuthority(rec, authority)
            let o = Arena.allocate(arena(.domain), data: rec)!
            dom = CapTable.install(table, kind: .domain, index: o.index, objectGeneration: o.generation, rights: Rights(bits: Rights.manage.bits | Rights.grant.bits))!.raw
            return dom
        }
        static func call(_ c: Call, _ a: UInt64...) -> SyscallResult {
            let p = a + [UInt64](repeating: 0, count: 6 - a.count)
            return Syscall.dispatch(table: table, arena: arena, number: UInt64(c.rawValue), p[0], p[1], p[2], p[3], p[4], p[5], domain: rec)
        }

        @Test func theRootLeaseNeedsTheHardwareAuthority() {
            _ = Self.setup(authority: Domain.authorityLog)
            #expect(Self.call(.lease, 0).status == .noRights)
            _ = Self.setup(authority: Domain.authorityHardware)
            let r = Self.call(.lease, 0)
            #expect(r.status == .ok && r.r1 != 0)
            #expect(Self.call(.lease, 7).status == .invalid)
        }

        @Test func aWindowIsInsideTheLeaseAndNeverOverMemory() {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let device: UInt64 = 0x40_0000_0000
            #expect(Self.call(.lease, 1, lease, device, 4096).status == .ok)
            #expect(Self.call(.lease, 1, lease, device + 1, 4096).status == .invalid)                 // not page aligned
            #expect(Self.call(.lease, 1, lease, device, 0).status == .invalid)
            #expect(Self.call(.lease, 1, lease, Crucible.ramBase, 4096).status == .noRights)           // RAM
            #expect(Self.call(.lease, 1, lease, Crucible.ramBase + 0x20_0000, 1 << 20).status == .noRights)
            let narrow = Self.call(.capCopy, lease, UInt64(Rights.grant.bits)).r1                      // without MANAGE
            #expect(Self.call(.lease, 1, narrow, device, 4096).status == .noRights)
            #expect(Self.call(.lease, 1, Self.dom, device, 4096).status == .badHandle)                  // a Domain is not a lease
        }

        @Test func aWindowMapsAsDeviceMemoryWithNoFrameBehindIt() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let device: UInt64 = 0x40_0000_0000
            let window = Self.call(.lease, 1, lease, device, 3 * 4096).r1
            let free = FrameTable.freeFrames
            #expect(Self.call(.vmMap, d, window, 0, 4096, 0, 4).status == .noRights)                   // never executable
            #expect(Self.call(.vmMap, d, window, 2 * 4096, 2 * 4096, 0, 3).status == .invalid)         // past the window
            let map = Self.call(.vmMap, d, window, 4096, 2 * 4096, 0, 3)
            #expect(map.status == .ok)
            #expect(Domain.fault(Self.rec, map.r1 + 4096, want: .write))
            let t = try #require(Crucible.translate(Domain.root(Self.rec), map.r1 + 4096))
            #expect(t.pa == device + 2 * 4096)
            // The kernel keeps off a device's page, there already or not yet: it is no buffer of a call.
            #expect(t.access.isDevice)
            let mine = FrameTable.alloc()!
            for at in [map.r1 + 4096, map.r1] {
                #expect(!UserMemory.read(Self.rec, at, words: 1, to: mine) && !UserMemory.readBytes(Self.rec, at, count: 3, to: mine))
                #expect(!UserMemory.write(Self.rec, at, words: 1, from: mine) && !UserMemory.copyOut(Self.rec, at, bytes: 8, to: mine))
            }
            FrameTable.free(mine)
            #expect(Self.call(.vmProtect, d, map.r1, 4096, 1).status == .ok)
            #expect(Self.call(.vmUnmap, d, map.r1, 2 * 4096).status == .ok && Domain.mappingCount(Self.rec) == 0)
            #expect(FrameTable.freeFrames + 4 >= free)                                                  // tables only: no object frames were held or freed
        }

        @Test func aWindowsTypeIsItsOwnAndNoPageHasTwo() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1, device: UInt64 = 0x40_0000_0000
            #expect(Self.call(.lease, 1, lease, device, 4096, 3).status == .invalid)                      // no such type
            let combined = Self.call(.lease, 1, lease, device, 4 * 4096, 1).r1
            #expect(Self.call(.lease, 1, lease, device + 3 * 4096, 2 * 4096, 0).status == .busy)            // one page of it, as another type
            #expect(Self.call(.lease, 1, lease, device + 4 * 4096, 4096, 0).status == .ok)                  // beside it
            #expect(Self.call(.lease, 1, lease, device, 4096, 1).status == .ok)                             // the same type
            let at = Self.call(.vmMap, d, combined, 0, 4096, 0, 3).r1
            #expect(Domain.fault(Self.rec, at, want: .write))
            #expect(try #require(Crucible.translate(Domain.root(Self.rec), at)).access == Access(bits: 3 | Access.window(type: 1).bits))
            #expect(Self.call(.vmProtect, d, at, 4096, 1).status == .ok)                                    // less access, the same type
            #expect(try #require(Crucible.translate(Domain.root(Self.rec), at)).access == Access(bits: 1 | Access.window(type: 1).bits))
            #expect(!UserMemory.read(Self.rec, at, words: 1, to: Self.table))
            #expect(Self.call(.lease, 15, combined).status == .ok && Domain.mappingCount(Self.rec) == 0)
            #expect(Self.call(.lease, 1, lease, device + 4096, 4096, 2).status == .ok)                      // its pages are free for another type
        }

        @Test func aWindowIsDividedByItsHolderAndEndsWithItsParts() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1, device: UInt64 = 0x40_0000_0000
            let whole = Self.call(.lease, 1, lease, device, 4 * 4096).r1
            let held = Self.call(.capCopy, whole, UInt64(Rights.mapRead.bits | Rights.mapWrite.bits)).r1
            #expect(Self.call(.lease, 1, held, 0, 4096, 0).status == .noRights)                             // a client's handle: no DESTROY
            #expect(Self.call(.lease, 1, whole, 3 * 4096, 2 * 4096, 2).status == .invalid)                  // past the parent
            let part = Self.call(.lease, 1, whole, 4096, 2 * 4096, 2)                                       // Cached, of a Device parent never mapped
            #expect(part.status == .ok)
            #expect(Self.call(.vmMap, d, whole, 0, 4096, 0, 3).status == .busy)                              // which is not mapped any more, any page of it
            let at = Self.call(.vmMap, d, part.r1, 4096, 4096, 0, 3).r1
            #expect(Domain.fault(Self.rec, at, want: .read))
            #expect(try #require(Crucible.translate(Domain.root(Self.rec), at)).pa == device + 2 * 4096)     // an offset into the parent
            #expect(Self.call(.lease, 1, part.r1, 0, 4096, 1).status == .busy)                              // mapped: not to be divided
            let inner = Self.call(.lease, 1, part.r1, 0, 4096, 2)
            #expect(inner.status == .ok && Self.call(.vmMap, d, inner.r1, 0, 4096, 0, 1).status == .ok)
            #expect(Self.call(.lease, 15, whole).status == .ok)
            #expect(Domain.mappingCount(Self.rec) == 0)                                                    // at any depth
            #expect(Self.call(.vmMap, d, part.r1, 0, 4096, 0, 1).status == .revoked && Self.call(.vmMap, d, inner.r1, 0, 4096, 0, 1).status == .revoked)
            #expect(Self.call(.lease, 1, lease, device, 4 * 4096, 1).status == .ok)                         // nothing of them is left
        }

        @Test func uncachedMemoryIsNeverMappedCachedNorUsedByTheKernel() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1, stream = Self.call(.lease, 5, lease, 0).r1
            #expect(Self.call(.memCreate, 2, 32, 0, 0, 0, 0).status == .badHandle && Self.call(.memCreate, 2, 32 | 4, 4, 0, stream).status == .invalid)
            Crucible.dropped = []
            let m = Self.call(.memCreate, 2, 32, 0, 0, stream)
            #expect(m.status == .ok && Crucible.dropped.count == 2)                                         // nothing of its zeroing is left in a cache
            #expect(Self.call(.capInfo, m.r1).r3 == UInt64(2) | UInt64(8) << 60)
            let at = Self.call(.vmMap, d, m.r1, 0, 2 * 4096, 0, 3).r1
            #expect(Domain.fault(Self.rec, at, want: .write))
            let t = try #require(Crucible.translate(Domain.root(Self.rec), at))
            #expect(t.access.isUncachedMemory && !t.access.isDevice && Crucible.dropped.contains(t.pa))
            #expect(!UserMemory.write(Self.rec, at, words: 1, from: Self.table) && !UserMemory.read(Self.rec, at + 4096, words: 1, to: Self.table))
            #expect(Self.call(.vmProtect, d, at, 4096, 1).status == .ok)
            #expect(try #require(Crucible.translate(Domain.root(Self.rec), at)).access == Access(bits: 1 | Access.uncached.bits))
            #expect(Self.call(.vmUnmap, d, at, 2 * 4096).status == .ok)
            Crucible.dropped = []
            guard case .entry(let e) = CapTable.find(Self.table, Handle(raw: m.r1), kind: .memory, need: Rights(bits: 0)) else { Issue.record("no memory"); return }
            MemoryObject.destroy(Self.arena(.memory), e.index, generation: e.objectGeneration)
            #expect(Crucible.dropped.count == 2)                 // nor anything read ahead, for whoever has them next
        }

        @Test func aLeasesEndTakesItsWindowsPartsToo() {
            let d = Self.setup(authority: Domain.authorityHardware)
            let root = Self.call(.lease, 0).r1, lease = Self.call(.lease, 17, root).r1, device: UInt64 = 0x40_0000_0000
            let whole = Self.call(.lease, 1, lease, device, 4096).r1
            let part = Self.call(.lease, 1, whole, 0, 4096, 1).r1
            #expect(Self.call(.vmMap, d, part, 0, 4096, 0, 3).status == .ok)
            #expect(Self.call(.lease, 9, lease, 1).status == .ok && Domain.mappingCount(Self.rec) == 0)
            #expect(Self.call(.vmMap, d, part, 0, 4096, 0, 3).status == .revoked)
            #expect(Self.call(.lease, 1, root, device, 4096, 2).status == .ok)
            // The slots are free again: their pins went with the severing.
            for _ in 0..<200 { let w = Self.call(.lease, 1, root, device + 4096, 4096).r1; #expect(Self.call(.lease, 15, w).status == .ok); _ = Self.call(.capClose, w) }
        }

        @Test func aLineIsAnInterruptThatBecomesAnEventAndIsHeldUntilAcknowledged() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let l = Self.call(.lease, 2, lease, 40, 1)
            #expect(l.status == .ok)
            #expect(Self.call(.lease, 2, lease, 40, 1).status == .busy)                          // one line to an interrupt
            #expect(Self.call(.lease, 2, lease, 5000, 0).status == .invalid)
            let key = try #require(Lines.key(forNumber: 40))
            guard case .entry(let entry) = CapTable.find(Self.table, Handle(raw: l.r1), kind: .line, need: Rights(bits: 0)) else { Issue.record("no line"); return }
            let rec = Arena.data(Self.arena(.line), entry.index)
            #expect(Signals.bits(rec) == 0)
            Crucible.hostCore = 2
            Crucible.lineMasks = []
            Lines.fire(key: key)
            Crucible.hostCore = 0
            #expect(Crucible.lineMasks.count == 1 && Crucible.lineMasks[0].number == 40 && Crucible.lineMasks[0].masked)     // masked by the time it is ended
            #expect(Signals.bits(rec) == 1)
            let info = Self.call(.lease, 4, l.r1)
            #expect(info.status == .ok && info.r2 == 1 && info.r3 == 40 | 2 << 32)                  // the number, and the core that took it
            #expect(Self.call(.lease, 3, l.r1).status == .ok && Signals.bits(rec) == 0)
            #expect(Crucible.lineMasks.count == 2 && !Crucible.lineMasks[1].masked)                     // on again only once it is acknowledged
            Arena.destroy(Self.arena(.line), entry.index, generation: entry.objectGeneration)                                         // the object ends (its domain ended)
            #expect(Lines.key(forNumber: 40) == nil)                                            // the number is free again
            Lines.fire(key: key)                                                                // a late interrupt reaches nothing
            #expect(Self.call(.lease, 2, lease, 40, 0).status == .ok)
        }

        @Test func linesAreSteeredToTheCoresInTurnAndThereAreMoreThanEight() {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            var n: UInt64 = 32
            while n < 32 + 20 {                                                                   // twenty wired lines: more than the old eight
                #expect(Self.call(.lease, 2, lease, n, 1).status == .ok)
                n += 1
            }
            let out = FrameTable.alloc()!
            let m = try! #require(Lines.message(requester: 0x18, count: 4, into: out).record)
            #expect((0..<4).map { Crucible.readWord(out + UInt64($0) * 24 + 16) } == [0, 1, 2, 3])        // each vector to the next core
            var made = 24
            var last = Lines.bind(number: n, level: true, activeLow: false)
            while last.record != nil { made += 1; n += 1; last = Lines.bind(number: n, level: true, activeLow: false) }      // (the test's arena holds fewer lines than the table)
            #expect(made == Int(Lines.slots) && last.why == .limit)                               // the table fills at its bound
            Lines.close(m)
        }

        @Test func aMessageLineHasAVectorForEachBitAndIsNeverMasked() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 14, lease, 0x18, 0, 2, 0).status == .invalid)               // MSI is one vector
            #expect(Self.call(.lease, 14, lease, 0x18, 1, 33, 0).status == .invalid)              // MSI-X at most 32
            #expect(Self.call(.lease, 14, lease, 0x18, 1, 3, 0).status == .invalid)               // nowhere to write the vectors
            let free = FrameTable.freeFrames
            let made = try #require(Lines.message(requester: 0x18, count: 3, into: FrameTable.alloc()!).record)
            let k0 = try #require(Lines.key(of: made, bit: 0)), k2 = try #require(Lines.key(of: made, bit: 2))
            #expect(k0 != k2 && k0 >= 1024 && k2 >= 1024)
            Lines.fire(key: k2)
            #expect(Signals.bits(made) == 4)
            Lines.fire(key: k0)
            #expect(Signals.bits(made) == 5)
            Lines.ack(made, bits: 4)
            #expect(Signals.bits(made) == 1)
            Lines.ack(made, bits: 0)
            #expect(Signals.bits(made) == 0)
            #expect(Lines.info(made).count == 2 && Lines.info(made).word >> 40 & 1 == 1 && Lines.info(made).word >> 48 == 3)
            Crucible.released = []
            Lines.close(made)
            #expect(Crucible.released.count == 3)                                                 // each vector's translation undone
            Lines.fire(key: k0)                                                                   // and reaches nothing
            #expect(FrameTable.freeFrames + 1 == free)                                            // the record went back (the frame for the list is the test's)
            Crucible.messages = false
            #expect(Lines.message(requester: 0x18, count: 1, into: FrameTable.alloc()!).why == .unsupported)
            Crucible.messages = true
            #expect(Lines.message(requester: 1 << 14, count: 1, into: FrameTable.alloc()!).why == .unsupported)
        }

        @Test func steerMovesALineToAnotherCoreAndNeedsDestroy() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let l = Self.call(.lease, 2, lease, 40, 1).r1
            guard case .entry(let entry) = CapTable.find(Self.table, Handle(raw: l), kind: .line, need: Rights(bits: 0)) else { Issue.record("no line"); return }
            let rec = Arena.data(Self.arena(.line), entry.index)
            Crucible.moves = []
            #expect(Self.call(.lease, 16, l, 0, 3).status == .ok)
            #expect(Crucible.moves.count == 1 && Crucible.moves[0].number == 40 && Crucible.moves[0].to == 40 && Crucible.moves[0].core == 3)
            #expect(Lines.key(forNumber: 40) == 40)                                                     // keys the same on every core: kept
            Crucible.hostCore = 3
            Lines.fire(key: 40)
            Crucible.hostCore = 0
            #expect(Signals.bits(rec) == 1 && Self.call(.lease, 4, l).r3 >> 32 & 0xff == 3)
            #expect(Self.call(.lease, 16, l, 0, UInt64(Crucible.coreCount)).status == .invalid)        // a core not started
            #expect(Self.call(.lease, 16, l, 0, 256).status == .invalid)
            #expect(Self.call(.lease, 16, l, 1, 2).status == .invalid)                                 // a wired line has bit 0 only
            let held = Self.call(.capCopy, l, UInt64(Rights.inspect.bits | Rights.waitFor.bits)).r1
            #expect(Self.call(.lease, 16, held, 0, 2).status == .noRights)                             // a watcher cannot move it
            #expect(Self.call(.lease, 16, lease, 0, 2).status == .badHandle)                           // a lease is not a line
            Crucible.moveBusy = true
            defer { Crucible.moveBusy = false }
            #expect(Self.call(.lease, 16, l, 0, 1).status == .busy && Crucible.moves.count == 1)       // in service: not moved
            let m = try #require(Lines.message(requester: 0x18, count: 2, into: FrameTable.alloc()!).record)
            let k1 = try #require(Lines.key(of: m, bit: 1))
            let moved = Lines.steer(m, bit: 1, core: 2)
            #expect(moved.status == .ok && moved.address == 0x0809_0040 && moved.data == k1 - 1024)   // the ITS moves it: what the device writes stays
            #expect(Lines.key(of: m, bit: 1) == k1 && Lines.steer(m, bit: 2, core: 2).status == .invalid)
            Lines.close(m)
        }

        @Test func whereKeysDifferByCoreAMovedVectorKeepsItsOldKeyUntilItMovesAgainOrEnds() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            Crucible.perCoreKeys = true
            defer { Crucible.perCoreKeys = false }
            let m = try #require(Lines.message(requester: 0x18, count: 1, into: FrameTable.alloc()!).record)
            let k0 = try #require(Lines.key(of: m, bit: 0))
            let first = Int(k0 >> 8), second = (first + 1) % Crucible.coreCount, third = (first + 2) % Crucible.coreCount
            let a = Lines.steer(m, bit: 0, core: second)
            let k1 = try #require(Lines.key(of: m, bit: 0))
            #expect(a.status == .ok && k1 >> 8 == UInt64(second) && a.address == 0xfee0_0000 | UInt64(second) << 12 && a.data == k1 & 0xff)
            Lines.fire(key: k1)
            Lines.fire(key: k0)                                                                         // one sent before the device was told
            #expect(Lines.info(m).count == 2)
            #expect(Lines.steer(m, bit: 0, core: third).status == .ok)
            let k2 = try #require(Lines.key(of: m, bit: 0))
            Lines.fire(key: k0)                                                                         // the first key is free again
            #expect(Lines.info(m).count == 2)
            Lines.fire(key: k1); Lines.fire(key: k2)
            #expect(Lines.info(m).count == 4)
            Lines.close(m)
            #expect(!Lines.isMapped(k0) && !Lines.isMapped(k1) && !Lines.isMapped(k2))                // nothing of the ended line is left
            let w = try #require(Lines.bind(number: 9, level: true, activeLow: false).record)                  // a wired line moves the same way
            let kw = try #require(Lines.key(forNumber: 9))
            #expect(Lines.steer(w, bit: 0, core: (Int(kw >> 8) + 1) % Crucible.coreCount).status == .ok)
            #expect(try #require(Lines.key(forNumber: 9)) >> 8 == ((kw >> 8) + 1) % UInt64(Crucible.coreCount))
            Lines.close(w)
        }

        @Test func destroyEndsOneLineWindowOrStreamAndTheNumberBindsAgain() {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let l = Self.call(.lease, 2, lease, 40, 1).r1
            #expect(Self.call(.lease, 2, lease, 40, 1).status == .busy)
            #expect(Self.call(.lease, 15, l).status == .ok)
            #expect(Self.call(.lease, 4, l).status == .revoked)
            #expect(Self.call(.lease, 2, lease, 40, 1).status == .ok)                            // bound again
            let w = Self.call(.lease, 1, lease, 0x40_0000_0000, 4096).r1
            let s = Self.call(.lease, 5, lease, 0x18).r1
            #expect(Self.call(.lease, 15, w).status == .ok && Self.call(.lease, 15, s).status == .ok)
            #expect(Self.call(.vmMap, Self.dom, w, 0, 4096, 0, 3).status == .revoked)
            #expect(Self.call(.lease, 15, lease).status == .invalid)                              // not a lease
            let narrow = Self.call(.capCopy, Self.call(.lease, 5, lease, 0x20).r1, UInt64(Rights.inspect.bits)).r1
            #expect(Self.call(.lease, 15, narrow).status == .noRights)                            // DESTROY needed
        }

        /// A second domain of the test's table (its handle, its record).
        static func secondDomain() throws -> (handle: UInt64, rec: UInt64) {
            let r = try #require(Domain.create())
            let o = try #require(Arena.allocate(arena(.domain), data: r))
            let h = try #require(CapTable.install(table, kind: .domain, index: o.index, objectGeneration: o.generation, rights: Rights(bits: Rights.manage.bits)))
            return (h.raw, r)
        }

        @Test func destroyUnmapsAWindowFromEveryDomainThatMappedIt() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let other = try Self.secondDomain()
            let lease = Self.call(.lease, 0).r1
            let device: UInt64 = 0x40_0000_0000
            let w = Self.call(.lease, 1, lease, device, 2 * 4096).r1
            let kept = Self.call(.lease, 1, lease, device + 0x10000, 4096).r1
            let a = Self.call(.vmMap, d, w, 0, 2 * 4096, 0, 3).r1, b = Self.call(.vmMap, other.handle, w, 4096, 4096, 0, 1).r1
            let c = Self.call(.vmMap, d, kept, 0, 4096, 0, 3).r1
            #expect(Self.call(.vmProtect, d, a, 4096, 1).status == .ok)                                // split in two: both pieces name the window
            #expect(Domain.fault(Self.rec, a + 4096, want: .write) && Domain.fault(other.rec, b, want: Access(bits: 1)))
            #expect(Self.call(.lease, 15, w).status == .ok)
            #expect(Domain.find(Self.rec, a) == nil && Domain.find(Self.rec, a + 4096) == nil && Domain.find(other.rec, b) == nil)
            #expect(Crucible.translate(Domain.root(Self.rec), a + 4096) == nil && Crucible.translate(Domain.root(other.rec), b) == nil)
            #expect(!Domain.fault(Self.rec, a, want: Access(bits: 1)) && !Domain.fault(other.rec, b, want: Access(bits: 1)))   // a stray touch: a page fault
            #expect(Domain.find(Self.rec, c) != nil && Domain.mappingCount(Self.rec) == 1)             // the lease's other window stays
            #expect(Self.call(.vmMap, d, w, 0, 4096, 0, 3).status == .revoked)                        // and a later map fails
        }

        /// A map of a window on one core while its holder destroys it on the other: however they interleave, the map is `revoked` (or found
        /// the handle dead) or its mapping is severed: no domain keeps one once both return.
        @Test func aMapRacingDestroyLeavesNoMapping() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            Cores.touchFreeFrames()
            let lease = Self.call(.lease, 0).r1
            var rounds = 0, kept = 0, mapped = 0
            while rounds < 300 {
                let w = Self.call(.lease, 1, lease, 0x40_0000_0000, 4096).r1
                let won = Cores.meet + 64
                Crucible.writeWord(won, 0)
                Cores.two { k in
                    if k == 0 { if Self.call(.vmMap, d, w, 0, 4096, 0, 3).status == .ok { Cores.count(won) } }
                    else { _ = Self.call(.lease, 15, w) }
                }
                mapped += Int(Cores.read(won))
                if Domain.mappingCount(Self.rec) != 0 { kept += 1; break }
                #expect(Self.call(.capClose, w).status == .ok)
                rounds += 1
            }
            #expect(kept == 0 && rounds == 300)
            _ = mapped                                                                                // a map that ran first and returned ok was severed by DESTROY
        }

        /// The object a handle names, for a test that ends or looks at it past the calls.
        static func object(_ h: UInt64, _ k: Kind) throws -> (index: UInt64, generation: UInt64) {
            guard case .entry(let e) = CapTable.find(table, Handle(raw: h), kind: k, need: Rights(bits: 0)) else { throw Missing() }
            return (e.index, e.objectGeneration)
        }
        struct Missing: Error {}

        /// A lease ended on one core while the other maps its window: the map is refused, or the end took the mapping; never one left.
        @Test func aMapRacingItsLeasesEndLeavesNoMapping() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            Cores.touchFreeFrames()
            var rounds = 0, bad = 0
            while rounds < 300, bad == 0 {
                let lease = Self.call(.lease, 0).r1, w = Self.call(.lease, 1, lease, 0x40_0000_0000, 4096).r1
                Cores.two { k in
                    if k == 0 {
                        let s = Self.call(.vmMap, d, w, 0, 4096, 0, 3).status
                        if s != .ok, s != .revoked { Cores.count(Cores.meet + 64) }
                    } else { _ = Self.call(.lease, 9, lease, 1) }
                }
                if Domain.mappingCount(Self.rec) != 0 || Self.call(.lease, 11, lease).r1 != 2 { bad += 1 }
                let l = try Self.object(lease, .lease)
                _ = Self.call(.capClose, w); _ = Self.call(.capClose, lease)
                Arena.destroy(Self.arena(.lease), l.index, generation: l.generation)
                rounds += 1
            }
            #expect(bad == 0 && rounds == 300 && Cores.read(Cores.meet + 64) == 0)
        }

        /// A map while the lease is quiescing is refused and takes nothing with it: what its holder has mapped is there to stop the device by.
        @Test func aMapWhileALeaseQuiescesIsRefusedAndTheOthersStay() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1, w = Self.call(.lease, 1, lease, 0x40_0000_0000, 4096).r1
            #expect(Self.call(.vmMap, d, w, 0, 4096, 0, 3).status == .ok)
            #expect(Self.call(.lease, 9, lease, 0).status == .busy)
            #expect(Self.call(.vmMap, d, w, 0, 4096, 0, 3).status == .revoked)
            #expect(Domain.mappingCount(Self.rec) == 1)
            #expect(Self.call(.lease, 10, lease).status == .ok && Domain.mappingCount(Self.rec) == 0)
        }

        /// A lease and one derived from it ended on two cores: whichever call returns, its lease is clear and nothing of the child is mapped.
        @Test func aLeaseAndItsChildEndedAtOnceAreBothClear() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            Cores.touchFreeFrames()
            var rounds = 0, bad = 0
            while rounds < 300, bad == 0 {
                let parent = Self.call(.lease, 0).r1, child = Self.call(.lease, 17, parent, 1).r1
                let w = Self.call(.lease, 1, child, 0x40_0000_0000, 4096).r1
                _ = Self.call(.vmMap, d, w, 0, 4096, 0, 3)
                Crucible.writeWord(Cores.meet + 64, 0)
                Cores.two { k in
                    let mine = k == 0 ? parent : child
                    let s = Self.call(.lease, 9, mine, 1).status
                    if s != .ok || Self.call(.lease, 11, mine).r1 != 2 || Domain.mappingCount(Self.rec) != 0 { Cores.count(Cores.meet + 64) }
                }
                if Self.call(.lease, 11, child).r1 != 2 || Cores.read(Cores.meet + 64) != 0 { bad += 1 }
                let p = try Self.object(parent, .lease), c = try Self.object(child, .lease)
                for h in [w, child, parent] { _ = Self.call(.capClose, h) }
                Arena.destroy(Self.arena(.lease), c.index, generation: c.generation); Arena.destroy(Self.arena(.lease), p.index, generation: p.generation)
                rounds += 1
            }
            #expect(bad == 0 && rounds == 300)
        }

        /// A stream's attach on one core while its lease ends on the other: the attach is refused, or answered and undone by the end; the pages are
        /// held by nobody after (a memory something holds can't shrink).
        @Test func anAttachRacingItsLeasesEndHoldsNothing() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let out = Self.vectorBuffer(d)
            let m = Self.call(.memCreate, 3, 4, 3).r1
            #expect(Self.call(.mem, 0, m, 3).status == .ok)
            let header = MemoryObject.header(Arena.data(Self.arena(.memory), try Self.object(m, .memory).index))
            Cores.touchFreeFrames()
            Crucible.writeWord(Cores.meet + 64, 0); Crucible.writeWord(Cores.meet + 72, 0)
            var rounds = 0, bad = 0
            while rounds < 300, bad == 0 {
                let lease = Self.call(.lease, 0).r1, stream = Self.call(.lease, 5, lease, 0x18).r1
                Cores.two { k in
                    if k == 1 { _ = Self.call(.lease, 9, lease, 1); return }
                    let s = Self.call(.lease, 6, stream, m, 0, 3 * 4096, out).status
                    if s == .ok { Cores.count(Cores.meet + 72) } else if s != .revoked { Cores.count(Cores.meet + 64) }
                }
                if MemoryObject.attachments(header) != 0 || Self.call(.lease, 6, stream, m, 0, 4096, out).status != .revoked { bad += 1 }
                let l = try Self.object(lease, .lease)
                _ = Self.call(.capClose, stream); _ = Self.call(.capClose, lease)
                Arena.destroy(Self.arena(.lease), l.index, generation: l.generation)
                rounds += 1
            }
            #expect(bad == 0 && rounds == 300 && Cores.read(Cores.meet + 64) == 0)
            #expect(Self.call(.mem, 0, m, 1).status == .ok)
        }

        @Test func aStreamPinsPagesAndListsTheirDeviceAddresses() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let stream = Self.call(.lease, 5, lease, 0x18)
            #expect(stream.status == .ok)
            #expect(Self.call(.lease, 5, lease, 1 << 16).status == .invalid)
            let m = Self.call(.memCreate, 3, 1).r1
            let at = Self.call(.vmMap, d, m, 0, 3 * 4096, 0, 3).r1
            let out = at + 2 * 4096
            let attached = Self.call(.lease, 6, stream.r1, m, 0, 2 * 4096, out)
            #expect(attached.status == .ok && attached.r1 == 2)
            let rec = Self.rec
            _ = rec
            guard case .entry(let e) = CapTable.find(Self.table, Handle(raw: m), kind: .memory, need: Rights(bits: 0)) else { Issue.record("no memory"); return }
            let header = MemoryObject.header(Arena.data(Self.arena(.memory), e.index))
            #expect(CorePages.lookup(header, 0) != 0 && CorePages.lookup(header, 1) != 0)
            #expect(Self.call(.lease, 6, stream.r1, m, 0, 4 * 4096, out).status == .invalid)            // past the object
            #expect(Self.call(.lease, 6, stream.r1, m, 100, 4096, out).status == .invalid)             // not a page
            #expect(Self.call(.lease, 7, stream.r1, m, 0, 3 * 4096).status == .invalid)                // not what was attached
            #expect(Self.call(.lease, 7, stream.r1, m, 0, 2 * 4096).status == .ok)
            let ro = Self.call(.capCopy, m, UInt64(Rights.mapRead.bits)).r1
            #expect(Self.call(.lease, 6, stream.r1, ro, 0, 4096, out).status == .noRights)          // a device writes: it needs write
        }

        /// A paged memory's hole is its pager's to fill: a stream is refused it, and the hole stays one; a page the pager has supplied attaches.
        @Test func aStreamIsRefusedAHoleOfAPagedMemory() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let stream = Self.call(.lease, 5, lease, 0x18).r1
            let made = try #require(MemoryObject.createFlagged(Self.arena(.memory), pages: 2, maxPages: 2, flags: MemoryObject.flagPaged, pager: (0, 1, 0), owner: 0))
            let paged = try #require(CapTable.install(Self.table, kind: .memory, index: made.index, objectGeneration: made.generation, rights: Rights(bits: Rights.mapRead.bits | Rights.mapWrite.bits))).raw
            let plain = Self.call(.memCreate, 1, 1).r1
            let out = Self.call(.vmMap, d, plain, 0, 4096, 0, 3).r1
            let header = MemoryObject.header(Arena.data(Self.arena(.memory), made.index))
            #expect(MemoryObject.supply(header, 0, copyOf: 0) == .filled)
            #expect(Self.call(.lease, 6, stream, paged, 0, 2 * 4096, out).status == .invalid)
            #expect(MemoryObject.present(header, 1) == 0)                                              // still a hole
            #expect(Self.call(.lease, 6, stream, paged, 0, 4096, out).status == .ok)
        }

        @Test func theEndOfALeaseQuiescesThenSeversWhatItMade() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let device: UInt64 = 0x40_0000_0000
            let window = Self.call(.lease, 1, lease, device, 2 * 4096).r1
            let line = Self.call(.lease, 2, lease, 3, 0).r1
            let stream = Self.call(.lease, 5, lease, 0x18).r1
            let va = Self.call(.vmMap, d, window, 0, 4096, 0, 3)
            #expect(va.status == .ok)
            #expect(Domain.find(Self.rec, va.r1) != nil)
            #expect(Self.call(.lease, 11, lease).r1 == 0)
            #expect(Self.call(.lease, 9, lease, 0).status == .busy)                                    // quiescing: the holders are told by STATE
            #expect(Self.call(.lease, 11, lease).r1 == 1)
            #expect(Self.call(.lease, 1, lease, device + 0x10000, 4096).status == .revoked)           // nothing new derives
            #expect(Self.call(.lease, 4, line).status == .ok && Domain.find(Self.rec, va.r1) != nil)   // all still works while quiescing
            #expect(Self.call(.lease, 10, lease).status == .ok)                                         // DONE: severed
            #expect(Self.call(.lease, 11, lease).r1 == 2)
            #expect(Domain.find(Self.rec, va.r1) == nil)                                                // no mapping: a stray access is a page fault
            #expect(!Domain.fault(Self.rec, va.r1, want: Access(bits: 1)))
            #expect(Self.call(.vmMap, d, window, 0, 4096, 0, 3).status == .revoked)
            #expect(Self.call(.lease, 4, line).status == .revoked)
            #expect(Self.call(.lease, 6, stream, window, 0, 4096, 0).status == .revoked)
        }

        @Test func aSecondEndOrGoneSeversAtOnceAndDoneNeedsAnEnd() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let a = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 10, a).status == .invalid)                                        // DONE before END
            #expect(Self.call(.lease, 9, a, 0).status == .busy)
            #expect(Self.call(.lease, 9, a, 0).status == .ok && Self.call(.lease, 11, a).r1 == 2)       // the second END is the deadline
            let b = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 9, b, 1).status == .ok && Self.call(.lease, 11, b).r1 == 2)       // GONE skips quiescing
            #expect(Self.call(.lease, 9, b, 2).status == .invalid)
            let narrow = Self.call(.capCopy, b, UInt64(Rights.grant.bits)).r1
            #expect(Self.call(.lease, 9, narrow, 0).status == .noRights)
        }

        @Test func endingOneLeaseLeavesAnothersMappings() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let one = Self.call(.lease, 0).r1, two = Self.call(.lease, 0).r1
            let w1 = Self.call(.lease, 1, one, 0x40_0000_0000, 4096).r1, w2 = Self.call(.lease, 1, two, 0x40_0001_0000, 4096).r1
            let m1 = Self.call(.vmMap, d, w1, 0, 4096, 0, 3).r1, m2 = Self.call(.vmMap, d, w2, 0, 4096, 0, 3).r1
            #expect(Self.call(.lease, 9, one, 1).status == .ok)
            #expect(Domain.find(Self.rec, m1) == nil && Domain.find(Self.rec, m2) != nil)
            #expect(Self.call(.vmMap, d, w2, 0, 4096, 0, 3).status == .ok)
        }

        /// A buffer in the test domain for MESSAGE's vector list.
        static func vectorBuffer(_ d: UInt64) -> UInt64 {
            let m = call(.memCreate, 1, 1).r1
            return call(.vmMap, d, m, 0, 4096, 0, 3).r1
        }

        @Test func aDerivedLeaseSpendsOnlyTheVectorsCarvedOutOfItsParent() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let buf = Self.vectorBuffer(d)
            let root = Self.call(.lease, 0).r1
            let s0 = Self.call(.lease, 11, root)
            #expect(s0.status == .ok && s0.r1 == 0 && s0.r2 == Lines.slots && s0.r3 == Lines.slots)           // the root lease: every vector
            #expect(Self.call(.lease, 17, root, Lines.slots + 1).status == .invalid)                         // more than the machine has
            let child = Self.call(.lease, 17, root, 3)
            #expect(child.status == .ok)
            #expect(Self.call(.lease, 11, root).r2 == Lines.slots - 3)
            let c = Self.call(.lease, 11, child.r1)
            #expect(c.r1 == 0 && c.r2 == 3 && c.r3 == 3)
            #expect(Self.call(.lease, 14, child.r1, 0x18, 1, 2, buf).status == .ok)                         // two vectors
            #expect(Self.call(.lease, 2, child.r1, 40, 1).status == .ok)                                    // and a wired line: three
            #expect(Self.call(.lease, 11, child.r1).r2 == 0)
            #expect(Self.call(.lease, 2, child.r1, 41, 1).status == .limit)                                 // spent
            #expect(Self.call(.lease, 14, child.r1, 0x20, 0, 1, buf).status == .limit)
            #expect(Self.call(.lease, 17, child.r1, 1).status == .limit)                                    // nothing left to carve
            #expect(Lines.key(forNumber: 41) == nil)                                                         // a refused bind binds nothing
            let none = Self.call(.lease, 17, child.r1)                                                       // the count left out: none
            #expect(none.status == .ok && Self.call(.lease, 11, none.r1).r3 == 0)
            #expect(Self.call(.lease, 2, none.r1, 42, 1).status == .limit)
            #expect(Self.call(.lease, 1, child.r1, 0x40_0000_0000, 4096).status == .ok)                     // its parent's pages
            let narrow = Self.call(.capCopy, root, UInt64(Rights.grant.bits | Rights.inspect.bits)).r1
            #expect(Self.call(.lease, 17, narrow, 1).status == .noRights)                                    // carving needs MANAGE
            #expect(Self.call(.lease, 2, root, 41, 1).status == .ok)                                         // the root spends its own
        }

        @Test func aChildCannotTakeMoreThanItsParentCanSpend() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let root = Self.call(.lease, 0).r1
            let big = Self.call(.lease, 17, root, Lines.slots - 2).r1
            #expect(Self.call(.lease, 17, root, 3).status == .limit)                                         // two left
            #expect(Self.call(.lease, 17, root, 2).status == .ok && Self.call(.lease, 11, root).r2 == 0)
            #expect(Self.call(.lease, 2, root, 40, 1).status == .limit)
            #expect(Self.call(.lease, 17, big, Lines.slots - 1).status == .invalid)                         // more than the child was given
            #expect(Self.call(.lease, 2, big, 40, 1).status == .ok && Self.call(.lease, 17, big, Lines.slots - 2).status == .limit)    // more than it has left
            let grand = Self.call(.lease, 17, big, 5).r1
            #expect(Self.call(.lease, 11, big).r2 == Lines.slots - 8 && Self.call(.lease, 11, grand).r2 == 5)
        }

        @Test func vectorsComeBackWhenALineIsDestroyedAndAChildsWholeBudgetWhenItEnds() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let buf = Self.vectorBuffer(d)
            let root = Self.call(.lease, 0).r1
            let child = Self.call(.lease, 17, root, 4).r1
            let msg = Self.call(.lease, 14, child, 0x18, 1, 3, buf).r1
            #expect(Self.call(.lease, 11, child).r2 == 1)
            #expect(Self.call(.lease, 15, msg).status == .ok)                                               // DESTROY: its vectors back
            #expect(Self.call(.lease, 11, child).r2 == 4)
            let grand = Self.call(.lease, 17, child, 2).r1
            #expect(Self.call(.lease, 2, grand, 40, 1).status == .ok && Self.call(.lease, 2, child, 41, 1).status == .ok)
            #expect(Self.call(.lease, 11, child).r2 == 1)
            #expect(Self.call(.lease, 9, grand, 1).status == .ok)                                            // the grandchild ends: its 2 back
            #expect(Self.call(.lease, 11, child).r2 == 3 && Lines.key(forNumber: 40) == nil)
            #expect(Self.call(.lease, 11, root).r2 == Lines.slots - 4)
            let grand2 = Self.call(.lease, 17, child, 1).r1
            let wired = Self.call(.lease, 2, grand2, 42, 1).r1
            #expect(Self.call(.lease, 9, child, 0).status == .busy)                                          // quiescing: its children go on
            #expect(Self.call(.lease, 11, grand2).r1 == 0 && Self.call(.lease, 4, wired).status == .ok)
            #expect(Self.call(.lease, 10, child).status == .ok)                                              // severed, and with it its child
            #expect(Self.call(.lease, 11, grand2).r1 == 2 && Self.call(.lease, 4, wired).status == .revoked)
            #expect(Lines.key(forNumber: 41) == nil && Lines.key(forNumber: 42) == nil)
            let back = Self.call(.lease, 11, root)
            #expect(back.r2 == Lines.slots && back.r3 == Lines.slots)                                        // the root unchanged at the end
            #expect(Self.call(.lease, 17, grand2, 0).status == .revoked)
        }

        @Test func aDerivedLeaseEndsWithTheDomainThatMadeIt() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let root = Self.call(.lease, 0).r1
            let child = Self.call(.lease, 17, root, 6).r1
            guard case .entry(let e) = CapTable.find(Self.table, Handle(raw: child), kind: .lease, need: Rights(bits: 0)) else { Issue.record("no lease"); return }
            #expect(Self.call(.lease, 11, root).r2 == Lines.slots - 6)
            Hardware.endHeld(.lease, Self.arena, e.index, generation: e.objectGeneration)                    // its maker's reap
            #expect(Self.call(.lease, 11, root).r2 == Lines.slots)
        }

        @Test func aTrapIsAClosedSetOfFirmwareCallsFixedAtMintAndRevokedWithItsLease() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 12, lease, 0).status == .invalid)                                // no function
            #expect(Self.call(.lease, 12, lease, 1 << Hardware.trapFunctions).status == .invalid)       // a function the set has not
            let narrow = Self.call(.capCopy, lease, UInt64(Rights.grant.bits)).r1
            #expect(Self.call(.lease, 12, narrow, 1).status == .noRights)                              // minting needs MANAGE
            let probe = Self.call(.lease, 12, lease, 1)                                                // PROBE only
            #expect(probe.status == .ok)
            let seen = Crucible.firmwareCalls.count
            let version = Self.call(.lease, 13, probe.r1, 0)
            #expect(version.status == .ok && version.r1 == 0x1_0001 && Crucible.firmwareCalls.count == seen + 1)
            #expect(Self.call(.lease, 13, probe.r1, 1).status == .noRights)                            // reset is not in its mask
            #expect(Self.call(.lease, 13, probe.r1, Hardware.trapFunctions).status == .invalid)
            #expect(Crucible.firmwareCalls.count == seen + 1)                                          // and the machine never saw it
            let noInvoke = Self.call(.capCopy, probe.r1, UInt64(Rights.grant.bits)).r1
            #expect(Self.call(.lease, 13, noInvoke, 0).status == .noRights)
            #expect(Self.call(.lease, 9, lease, 0).status == .busy)                                    // quiescing already stops it
            #expect(Self.call(.lease, 13, probe.r1, 0).status == .revoked)
            #expect(Self.call(.lease, 12, lease, 1).status == .revoked)
            #expect(Self.call(.lease, 10, lease).status == .ok)
            #expect(Self.call(.lease, 13, probe.r1, 0).status == .revoked)                             // the handle itself is gone after severing
        }

        /// SET_UTC: by its Trap alone, absolute, either way; the words change together, and a domain made later has them as they were set.
        @Test func theClockIsSetByItsTrapAlone() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let page = try #require(FrameTable.alloc())
            unsafe SupportPage.frame = page
            defer { unsafe SupportPage.frame = 0 }
            let lease = Self.call(.lease, 0).r1, now = Crucible.counter()
            let set = Self.call(.lease, 12, lease, 1 << 5).r1, other = Self.call(.lease, 12, lease, 0b11111).r1
            func words() -> [UInt64] { [32, 40, 48].map { Crucible.readWord(page + $0) } }
            #expect(Self.call(.lease, 13, set, 5, 1_700_000_000, now).status == .ok && words() == [1_700_000_000, now, 2])
            #expect(Self.call(.lease, 13, set, 5, 0, now).status == .invalid)
            #expect(Self.call(.lease, 13, set, 5, 1, now + 1).status == .invalid)
            #expect(Self.call(.lease, 13, other, 5, 1, now).status == .noRights && words() == [1_700_000_000, now, 2])
            #expect(Self.call(.lease, 13, set, 5, 1_600_000_000, now - 5).status == .ok && words() == [1_600_000_000, now - 5, 4])
            let d = try #require(Domain.create())
            #expect(words() == [1_600_000_000, now - 5, 4] && Crucible.translate(Domain.root(d), SupportPage.address)?.pa == page)
        }

        /// Two cores set the clock as a program reads it by the page's rule: the two words it gets are always of one setting.
        @Test func aReaderOfTheClockNeverMixesTwoSettings() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let page = try #require(FrameTable.alloc())
            unsafe SupportPage.frame = page
            defer { unsafe SupportPage.frame = 0 }
            _ = SupportPage.setUTC(seconds: 1, counter: 1)
            let mixed = Cores.meet + 80, read = Cores.meet + 88
            Crucible.writeWord(mixed, 0); Crucible.writeWord(read, 0)
            Cores.two { k in
                for n in 1...3000 as ClosedRange<UInt64> {
                    if k == 0 { let v = n % 900 + 1; _ = SupportPage.setUTC(seconds: v, counter: v); continue }
                    let s = Cores.read(page + 48), a = Cores.read(page + 32), b = Cores.read(page + 40)
                    if s & 1 == 0, Cores.read(page + 48) == s { Cores.count(read); if a != b { Cores.count(mixed) } }
                }
            }
            #expect(Cores.read(mixed) == 0 && Cores.read(read) > 0 && Crucible.readWord(page + 48) & 1 == 0)
        }

        /// The Sky1's MCFG: four allocations at one base, buses 48-79, 96-127, 144-175 and 192-255.
        static let sky1: [(base: UInt64, start: UInt64, end: UInt64)] = [(0x2000_0000, 192, 255), (0x2000_0000, 144, 175), (0x2000_0000, 96, 127), (0x2000_0000, 48, 79)]
        static func refuses(_ table: [(base: UInt64, start: UInt64, end: UInt64)], _ base: UInt64, _ length: UInt64) -> Bool {
            Ecam.refuses(base, length, count: UInt64(table.count)) { table[Int($0)] }
        }

        @Test func aWindowOnABusTheEcamDoesNotDecodeIsRefused() {
            let e: UInt64 = 0x2000_0000
            #expect(Self.refuses(Self.sky1, e, 4096))                                                   // bus 0: the read that stalled the board
            #expect(Self.refuses(Self.sky1, e + (47 << 20), 1 << 20))                                   // just below the first allocation
            #expect(!Self.refuses(Self.sky1, e + (48 << 20), 32 << 20))                                 // buses 48-79, whole
            #expect(Self.refuses(Self.sky1, e + (48 << 20), 33 << 20))                                  // and one past
            #expect(!Self.refuses(Self.sky1, e + (193 << 20) + (1 << 15), 4096))                        // inside a decoded bus, an empty slot
            #expect(!Self.refuses(Self.sky1, e + (255 << 20), 1 << 20))                                 // the last bus
            #expect(!Self.refuses(Self.sky1, e + (256 << 20), 4096))                                    // past the configuration space
            #expect(Self.refuses(Self.sky1, e - 4096, 8192))                                            // a window that runs into bus 0
            #expect(!Self.refuses(Self.sky1, e - 4096, 4096))                                           // one that stops short of it
            #expect(Self.refuses(Self.sky1, 0, 1 << 40))                                                // the whole machine
            // A PC's 64-bus ECAM: what follows it (the I/O APIC, the flash) is not configuration space.
            let pc: [(base: UInt64, start: UInt64, end: UInt64)] = [(0xf800_0000, 0, 63)]
            #expect(!Self.refuses(pc, 0xfec0_0000, 4096) && !Self.refuses(pc, 0xf800_0000, 64 << 20))
            // Two bases: each guards its own space; an allocation that decodes nothing (start past end) guards nothing.
            let two: [(base: UInt64, start: UInt64, end: UInt64)] = [(0x1_0000_0000, 0, 0), (0x2_0000_0000, 4, 7), (0x3_0000_0000, 9, 2)]
            #expect(Self.refuses(two, 0x2_0000_0000, 4096) && !Self.refuses(two, 0x2_0000_0000 + (4 << 20), 4 << 20))
            #expect(!Self.refuses(two, 0x1_0000_0000, 1 << 20) && !Self.refuses(two, 0x3_0000_0000, 4096))
            #expect(!Self.refuses([], 0, 1 << 40))
        }

        @Test func theLeaseRefusesAWindowOnAnUndecodedBusWithNoRights() {
            _ = Self.setup(authority: Domain.authorityHardware)
            let table = FrameTableTests.ram + 0x7e000
            for (i, a) in Self.sky1.enumerated() {
                Crucible.write(table + UInt64(i) * 16, a.base); Crucible.write(table + UInt64(i) * 16 + 8, a.start << 16 | a.end << 24)
            }
            Crucible.write(Handoff.base + 48 * 8, table); Crucible.write(Handoff.base + 49 * 8, UInt64(Self.sky1.count))
            let lease = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 1, lease, 0x2000_0000, 4096).status == .noRights)
            #expect(Self.call(.lease, 1, lease, 0x2000_0000 + (193 << 20), 1 << 20).status == .ok)
            Crucible.write(Handoff.base + 49 * 8, 0)                                                     // no MCFG: nothing guarded
            #expect(Self.call(.lease, 1, lease, 0x2000_0000, 4096).status == .ok)
        }

        @Test func deriveReservesARangeAndBuildsOnlyTheWholeOne() {
            _ = Self.setup(authority: Domain.authorityHardware)
            let root = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 17, root, 0, 0, 0).status == .ok)
            #expect(Self.call(.lease, 17, root, 0, 0x40_0000_0000, 4096).status == .invalid)
            #expect(Self.call(.lease, 17, root, 0, 0, 4096).status == .invalid)
            #expect(Self.call(.lease, 17, root, 0, 4096, 0).status == .invalid)
            #expect(Self.call(.lease, 11, root).r2 == Lines.slots)                                       // a refused derive carved nothing
        }
    }
}
