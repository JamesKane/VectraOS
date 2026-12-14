import CKernel
import Fmt
import PageTables
import Synchronization

/// Boot self-test for bti_pin's NO_WAIT: a range with a page its user pager
/// would have to supply (the pager's own VMO, or a child that reads from
/// it) is SHOULD_WAIT at once, nothing asked of the pager and nothing left
/// pinned; the same range pins once supplied, and anonymous memory pins as
/// without the option. Through a BTI with no IOMMU. Panics on failure.
enum DmaNoWaitSelfTest {
    static func run(_ console: Uart) {
        let page = KernelLayout.pageSize
        guard let iommu = Objects.allocate(IommuObject()) else { panic("dma nowait self-test: memory") }
        defer { iommu.release() }
        do throws(Status) {
            let bti = try Dma.createBti(iommu, id: 0x40A1)
            defer { bti.release() }
            let table = HandleTable.forTest()  // the pager needs a handle
            let handle = try table.add(try Pagers.create(), rights: .inspect)
            let pager = try table.get(handle)
            let port = try Ports.create()
            defer { port.release() }
            let object = try Pagers.createVmo(pager.object, port: port, key: 1, size: 4 * page, vmoSize: 4 * page,
                                              trapDirty: false)
            let vmo = VmoPointer(object: object)

            expect(refused(bti, vmo, 0, 4 * page), "an absent pager page pinned, or refused with another status")
            expect(PortPointer(object: port).pointee.queued == 0, "the pager was asked")
            expect(nothingPinned(bti, vmo), "a refused pin left something pinned")

            supply(vmo, at: 0, pages: 2)
            expect(refused(bti, vmo, 0, 4 * page), "a partly supplied range pinned")
            expect(nothingPinned(bti, vmo), "a partly refused pin left something pinned")
            expect(pins(bti, vmo, 0, 2 * page), "the supplied pages don't pin")

            let child: ObjectPointer
            do throws(VmError) {
                child = wrapped(try Vmo.snapshot(of: vmo, .atLeastOnWrite, offset: 0, size: 4 * page))
            } catch {
                panic("dma nowait self-test: snapshot")
            }
            let record = VmoPointer(object: child)
            expect(refused(bti, record, 0, 4 * page), "a child's pages still owed by the pager pinned")
            expect(nothingPinned(bti, record), "a child's refused pin left something pinned")

            supply(vmo, at: 2 * page, pages: 2)
            expect(pins(bti, record, 0, 4 * page), "a child of a supplied pager VMO doesn't pin")
            expect(pins(bti, vmo, 0, 4 * page), "a supplied pager VMO doesn't pin")
            expect(PortPointer(object: port).pointee.queued == 0, "the pager was asked by a pin that succeeded")
            child.release()
            object.release()
            try? table.close(handle)

            do throws(VmError) {
                let anonymous = wrapped(try Vmo(anonymous: 2 * page))
                expect(pins(bti, VmoPointer(object: anonymous), 0, 2 * page), "anonymous memory doesn't pin")
                anonymous.release()
            } catch {
                panic("dma nowait self-test: vmo")
            }
        } catch {
            panic("dma nowait self-test: setup")
        }
        console.write("  dma:    NO_WAIT pins refuse a pager's absent pages without asking for them\n")
    }

    private static func expect(_ condition: Bool, _ what: StaticString) {
        if !condition { panic(what) }
    }

    private static func wrapped(_ vmo: borrowing Vmo) -> ObjectPointer {
        do throws(Status) {
            return try VmoObject.wrap(vmo.record)
        } catch {
            panic("dma nowait self-test: wrap")
        }
    }

    private static func supply(_ vmo: VmoPointer, at offset: UInt64, pages count: Int) {
        var pages = PageArray<UInt64>()
        for _ in 0..<count { _ = pages.append(0) }  // fresh zero pages
        do throws(Status) {
            try Pagers.supply(vmo, offset: offset, pages: pages)
        } catch {
            panic("dma nowait self-test: supply")
        }
    }

    private static func refused(_ bti: ObjectPointer, _ vmo: VmoPointer, _ offset: UInt64, _ size: UInt64) -> Bool {
        do throws(Status) {
            let pmt = try Dma.pin(bti, vmo: vmo, offset: offset, size: size, writable: true, wait: false)
            Dma.abandon(pmt)
            pmt.release()
            return false
        } catch {
            return error == .shouldWait
        }
    }

    private static func pins(_ bti: ObjectPointer, _ vmo: VmoPointer, _ offset: UInt64, _ size: UInt64) -> Bool {
        do throws(Status) {
            let pmt = try Dma.pin(bti, vmo: vmo, offset: offset, size: size, writable: true, wait: false)
            try Dma.unpin(pmt)
            Dma.handleClosed(pmt)
            pmt.release()
            return true
        } catch {
            return false
        }
    }

    private static func nothingPinned(_ bti: ObjectPointer, _ vmo: VmoPointer) -> Bool {
        let record = BtiPointer(object: bti)
        let held = bti.header.lock.withLock { record.pointee.livePins + record.pointee.pendingPins }
        return held == 0 && vmo.pointee.lock.withLock({ vmo.pointee.pins.count }) == 0
    }
}
