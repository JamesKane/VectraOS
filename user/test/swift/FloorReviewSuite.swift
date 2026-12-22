import CroiRuntime

/// The floor's review (docs/review.md, wave 5): what the floor's heap and its
/// POSIX calls promise and don't keep. Each check names the mechanism; the
/// suite ends at the first that fails, so a fix shows the next. Checks that trapped before are last.
@_extern(c, "mprotect") func c_mprotect(_ address: UnsafeMutableRawPointer?, _ length: Int, _ prot: Int32) -> Int32

/// malloc and realloc through pointers the optimizer can't see through: it knows
/// malloc, and folds a request it believes can't succeed (or a pair with a free)
/// away, so a direct call would test the compiler.
nonisolated(unsafe) var allocate: @convention(c) (Int) -> UnsafeMutableRawPointer? = unsafe malloc
nonisolated(unsafe) var reallocate: @convention(c) (UnsafeMutableRawPointer?, Int) -> UnsafeMutableRawPointer? = unsafe realloc

enum FloorReviewSuite {
    static func run() {
        sizes()
        alignedBlocks()
        traps()
        print("swift: floorreview passed")
    }

    /// size_t's top half is Swift's negative Int: a request for more than
    /// any address space holds is a failure, not a small block.
    static func sizes() {
        let all = Int(bitPattern: UInt.max)  // (size_t)-1
        if let block = unsafe allocate(all) {
            unsafe free(block)
            check(false, "malloc(SIZE_MAX) fails")
        }
        guard let kept = unsafe malloc(64) else { return check(false, "a block") }
        unsafe kept.storeBytes(of: 0x5A, as: UInt8.self)
        let grown = unsafe reallocate(kept, all)
        check(unsafe grown == nil, "realloc(p, SIZE_MAX) fails")
        check(unsafe kept.load(as: UInt8.self) == 0x5A, "and leaves the block as it was")
        unsafe free(kept)
    }

    /// A small block that asks for more than 16 bytes of alignment (a cache
    /// line, a SIMD vector) costs no mapping of its own: 32 of them don't
    /// add 32 mappings (each one a Memory, a map, and an unmap with its
    /// TLB shootdown when freed): most follow the one before.
    static func alignedBlocks() {
        var blocks = InlineArray<32, UInt>(repeating: 0)
        for i in 0..<32 {
            blocks[i] = UInt(bitPattern: unsafe aligned_alloc(64, 100))
            check(blocks[i] != 0, "an aligned block")
            check(blocks[i] % 64 == 0, "and it is aligned")
        }
        var close = 0
        for i in 1..<32 where max(blocks[i], blocks[i - 1]) - min(blocks[i], blocks[i - 1]) < 4096 { close += 1 }
        for i in 0..<32 { unsafe free(UnsafeMutableRawPointer(bitPattern: blocks[i])) }
        check(close >= 24, "small aligned blocks share mappings")
    }

    /// Sizes and lengths that trap in the floor's arithmetic, where an
    /// error is the answer. One each, last: the first to trap ends the
    /// suite.
    static func traps() {
        check(unsafe allocate(Int.max) == nil, "malloc(Int.max) fails: it is no small block")
        guard let page = unsafe aligned_alloc(4096, 4096) else { return check(false, "a page") }
        check(unsafe c_mprotect(page, -1, 1) == -1, "mprotect with a negative length fails and doesn't trap")
        var byte: UInt8 = 0
        check(unsafe getentropy(&byte, -1) == -1, "getentropy with a negative length fails and doesn't trap")
    }
}
