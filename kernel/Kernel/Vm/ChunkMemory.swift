import CKernel

/// The kernel's memory for a ChunkedArray (lib/chunked): a small leaf from
/// the heap's slabs, a page from the PMM, one page at a time, so a list a
/// program grows never needs a run of free pages. Each allocation is a
/// heap allocation to HeapFaults, which a self-test fails on demand.
enum KernelChunks: ChunkMemory {
    static func allocate(bytes: Int) -> UnsafeMutableRawPointer? {
        guard bytes >= ChunkedArrays.pageSize else { return unsafe heap.allocate(size: bytes) }
        if HeapFaults.fails() { return nil }
        guard let phys = pmm.allocatePage(.alloc) else { return nil }
        return unsafe UnsafeMutableRawPointer(bitPattern: UInt(KernelLayout.physmap(phys)))
    }

    static func free(_ block: UnsafeMutableRawPointer, bytes: Int) {
        guard bytes >= ChunkedArrays.pageSize else {
            unsafe heap.free(block)
            return
        }
        pmm.free(UInt64(UInt(bitPattern: block)) - KernelLayout.physmapBase)
    }
}

/// A grown list in the kernel: single pages, failing with NO_MEMORY.
typealias PageArray<Element: BitwiseCopyable> = ChunkedArray<Element, KernelChunks>
