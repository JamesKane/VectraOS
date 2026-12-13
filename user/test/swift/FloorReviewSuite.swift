import CroiRuntime
import TDNative

/// The floor's review (docs/review.md, wave 5): what the floor's heap, its
/// POSIX calls and its descriptor table promise and don't keep. Each check
/// names the mechanism; the suite ends at the first that fails, so a fix
/// shows the next. Checks that trapped before are last.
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
        entropy()
        closedDescriptors()
        callingThread()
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

    /// The process's mappings (PROCESS_MAPS's `avail`).
    static func mappings() -> UInt64 {
        var actual: UInt64 = 0, avail: UInt64 = 0
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(td_runtime_process_self), UInt64(CROI_INFO_PROCESS_MAPS), 0, 0,
                       Sys.address(&actual), Sys.address(&avail)) == 0, "the maps")
        return avail
    }

    /// A small block that asks for more than 16 bytes of alignment (a cache
    /// line, a SIMD vector) costs no mapping of its own: 32 of them don't
    /// add 32 mappings (each one a VMO, a map, and an unmap with its TLB
    /// shootdown when freed).
    static func alignedBlocks() {
        var blocks = InlineArray<32, UInt>(repeating: 0)
        let before = mappings()
        for i in 0..<32 {
            blocks[i] = UInt(bitPattern: unsafe aligned_alloc(64, 100))
            check(blocks[i] != 0, "an aligned block")
            check(blocks[i] % 64 == 0, "and it is aligned")
        }
        let after = mappings()
        for i in 0..<32 { unsafe free(UnsafeMutableRawPointer(bitPattern: blocks[i])) }
        check(after - before < 8, "small aligned blocks share mappings")
    }

    /// getentropy says why it gave nothing.
    static func entropy() {
        // Not mapped: the kernel refuses the draw; the call must say so.
        check(unsafe getentropy(UnsafeMutableRawPointer(bitPattern: 0x10), 16) == -1,
              "getentropy into an unmapped buffer fails")
    }

    /// A descriptor that was closed is no descriptor: -1 is not the number
    /// of the entry a closed pipe end left.
    static func closedDescriptors() {
        check(unsafe td_stdio_pipe(40, 41), "a pipe")
        td_stdio_close_fd(41)
        td_stdio_close_fd(40)
        let has = unsafe td_stdio_has(-1, nil)
        check(!has, "a closed pipe end is no descriptor")

        // A full ring has no room for an end mark: closing the write end must not
        // wait for a reader that is this very thread. 16 small writes fill its 16 slots.
        check(unsafe td_stdio_pipe(40, 41), "a second pipe")
        var byte: UInt8 = 0x41
        for _ in 0..<16 { check(unsafe td_stdio_write_fd(41, &byte, 1), "a write") }
        td_stdio_close_fd(41)
        var got: UInt8 = 0
        let n = unsafe td_stdio_read_fd(40, &got, 1)
        check(n == 1 && got == 0x41, "what was written is read after the close")
        td_stdio_close_fd(40)
    }

    nonisolated(unsafe) static var pinned: Int32 = -1

    /// sched_setaffinity keeps the calling thread to its CPUs: not the
    /// process's first thread, whoever calls.
    static let pinner: @convention(c) (UInt) -> Void = { _ in
        var mask: UInt64 = 1  // CPU 0, as a cpu_set_t's first word
        pinned = unsafe withUnsafePointer(to: &mask) { p in
            unsafe sched_setaffinity(0, 8, UnsafeRawPointer(p).assumingMemoryBound(to: cpu_set_t.self))
        }
    }

    static func affinity(_ thread: UInt32) -> UInt64 {
        var info = croi_info_thread_t()
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(thread), UInt64(CROI_INFO_THREAD), Sys.address(&info),
                       UInt64(MemoryLayout<croi_info_thread_t>.size)) == 0, "a thread's info")
        return info.cpu_affinity_mask.0
    }

    static func callingThread() {
        guard td_cpu_count() >= 2 else { return }  // one CPU: nothing to tell apart
        let before = affinity(td_runtime_thread_self)
        check(before & 1 != 0 && before & ~1 != 0, "the first thread runs on every CPU")
        // A floor thread: one started outside the floor has no block to say which it is.
        var own: UInt32 = 0
        let name: StaticString = "t"
        check(Sys.call(CROI_SYS_THREAD_CREATE, UInt64(td_runtime_process_self), unsafe UInt64(UInt(bitPattern: name.utf8Start)),
                       1, 0, Sys.address(&own)) == 0, "creating a thread")
        check(td_thread_start(own, pinner, 0) == 0, "starting a floor thread")
        let status = unsafe td_wait_one(own, UInt32(CROI_SIGNAL_TASK_TERMINATED), Int64(Sys.now() + 5_000_000_000), nil)
        check(status == 0, "the pinning thread ended")
        _ = croi_handle_close(own)
        check(pinned == 0, "sched_setaffinity from another thread")
        check(affinity(td_runtime_thread_self) == before, "pinned the calling thread, not the first")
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
