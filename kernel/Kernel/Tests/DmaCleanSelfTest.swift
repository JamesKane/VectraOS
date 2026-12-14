import CKernel
import Fmt
import PageTables
import Synchronization

/// Boot self-test for the clean a non-coherent BTI's pin does: every page of
/// a cached VMO's pinned range, and only those, is cleaned, and its contents
/// kept; a coherent BTI's pins and an uncached VMO's clean nothing; a
/// non-coherent BTI can't be made coherent again. QEMU's caches are
/// coherent, so the check is the count of pages cleaned (`Dma.pagesCleaned`);
/// what the clean does to memory only a board shows. Panics on failure.
enum DmaCleanSelfTest {
    static func run(_ console: Uart) {
        let page = KernelLayout.pageSize
        guard let iommu = Objects.allocate(IommuObject()) else { panic("dma clean self-test: memory") }
        defer { iommu.release() }
        do throws(Status) {
            let coherent = try Dma.createBti(iommu, id: 0xC1EA)
            defer { coherent.release() }
            let noncoherent = try Dma.createBti(iommu, id: 0xC1EB)
            defer { noncoherent.release() }
            var wanted = Dma.properties(noncoherent)
            wanted.memory_type = UInt32(CROI_BTI_MEMORY_NONCOHERENT)
            try Dma.setProperties(noncoherent, wanted)
            var back = wanted
            back.memory_type = UInt32(CROI_BTI_MEMORY_COHERENT)
            var widened = true
            do throws(Status) { try Dma.setProperties(noncoherent, back) } catch { widened = error != .accessDenied }
            expect(!widened, "a non-coherent BTI made coherent again")

            do throws(VmError) {
                let object = wrapped(try Vmo(anonymous: 3 * page))
                defer { object.release() }
                let vmo = VmoPointer(object: object)
                guard vmo.commit(at: page) != nil else { panic("dma clean self-test: commit") }
                try Vmo.withBorrowed(vmo) { (v: borrowing Vmo) throws(VmError) in v.writeWord(at: page, 0x5A5A_1234) }
                expect(cleaned(coherent, vmo, 0, 3 * page) == 0, "a coherent BTI's pin cleaned")
                expect(cleaned(noncoherent, vmo, 0, 3 * page) == 3, "a non-coherent BTI's pin didn't clean its 3 pages")
                expect(cleaned(noncoherent, vmo, page, 2 * page) == 2, "a part pinned cleaned other than its pages")
                var kept: UInt64?
                try Vmo.withBorrowed(vmo) { (v: borrowing Vmo) throws(VmError) in kept = v.readWord(at: page) }
                expect(kept == 0x5A5A_1234, "the clean lost the contents")

                let other = try Vmo(anonymous: 2 * page)
                try other.setCachePolicy(.uncached)
                let uncached = wrapped(other)
                defer { uncached.release() }
                expect(cleaned(noncoherent, VmoPointer(object: uncached), 0, 2 * page) == 0, "an uncached VMO cleaned")
            } catch {
                panic("dma clean self-test: vmo")
            }
        } catch {
            panic("dma clean self-test: setup")
        }
        console.write("  dma:    a non-coherent BTI's pins clean the pages they pin\n")
    }

    private static func expect(_ condition: Bool, _ what: StaticString) {
        if !condition { panic(what) }
    }

    private static func wrapped(_ vmo: borrowing Vmo) -> ObjectPointer {
        do throws(Status) {
            return try VmoObject.wrap(vmo.record)
        } catch {
            panic("dma clean self-test: wrap")
        }
    }

    /// The pages a pin of the range cleaned; it is unpinned again.
    private static func cleaned(_ bti: ObjectPointer, _ vmo: VmoPointer, _ offset: UInt64, _ size: UInt64) -> UInt64 {
        let before = Dma.pagesCleaned.load(ordering: .relaxed)
        do throws(Status) {
            let pmt = try Dma.pin(bti, vmo: vmo, offset: offset, size: size, writable: true)
            try Dma.unpin(pmt)
            Dma.handleClosed(pmt)
            pmt.release()
        } catch {
            panic("dma clean self-test: pin")
        }
        return Dma.pagesCleaned.load(ordering: .relaxed) - before
    }
}
