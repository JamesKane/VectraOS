import CroiRuntime

// LibcReviewSuite.c: the runtime's retain of a String's object.
@_extern(c, "floor_bridge_retain") func bridgeRetain(_ object: UInt64) -> UInt64
@_extern(c, "floor_bridge_retain_n") func bridgeRetain(_ object: UInt64, _ n: UInt32) -> UInt64

/// The floor, the one user runtime (D49), through its C interface: what a
/// program was started with, sleeps, threads and their ends, errno, the
/// POSIX clock, the heap's C calls and the CPU's features (D128).
enum FloorSuite {
    static func run() {
        startup()
        sleeps()
        threads()
        environment()
        posix()
        heap()
        strings()
        cpuFeatures()
        print("swift: floor passed")
    }

    static var millisecond: Int64 { 1_000_000 }

    /// The arguments, and the handles left to the program: its Domain and
    /// SchedContext are the floor's.
    static func startup() {
        var count: Int32 = 0
        guard let argv = unsafe td_argv(&count) else { return check(false, "argv") }
        check(Int64(count), is: 2, "two arguments")
        check(unsafe strcmp(argv[1]!, "suites") == 0 && argv[2] == nil, "the manifest's, and a null after")
        check(td_startup_take(UInt32(TD_START_DOMAIN)) == 0 && td_startup_take(UInt32(TD_START_SCHED)) == 0,
              "the floor's own handles aren't handed out")
        check(td_runtime_domain != 0 && td_runtime_sched != 0, "it has them")
    }

    /// A sleep lasts until its deadline.
    static func sleeps() {
        let start = td_monotonic()
        td_sleep(start + 2 * millisecond)
        check(td_monotonic() >= start + 2 * millisecond, "a sleep reaches its deadline")
        td_sleep(0)
        check(true, "a sleep to a deadline passed returns")
    }

    nonisolated(unsafe) static var ran: UInt32 = 0
    static let entry: @convention(c) (UInt) -> Void = { value in
        ran = UInt32(value)
        _ = unsafe td_futex_wake(&ran, 1)
    }

    /// A thread that unmaps its own stack as it ends, many times over: a
    /// stack left behind each time would run into the Domain's limit of
    /// mappings.
    static func threads() {
        for i in 1...300 as ClosedRange<UInt> {
            var thread: UInt64 = 0
            check(Int64(unsafe td_thread_start(&thread, entry, i)), is: 0, "a thread started")
            check(td_ath_close(thread) == 0, "its handle closed while it runs")
            while unsafe td_futex_wait(&ran, UInt32(i - 1), Int64.max) == 0 {}
            check(ran == UInt32(i), "it ran with its argument")
        }
    }

    /// The launcher gives a service no environment.
    static func environment() {
        check(unsafe environ != nil && environ[0] == nil, "an empty environment")
        check(unsafe getenv("HOME") == nil, "getenv finds nothing in it")
    }

    /// errno is the thread's; the clock is monotonic time; the pid is
    /// 1 in every process.
    static func posix() {
        check(unsafe __errno_location() != nil, "errno has a home")
        var ts = timespec()
        let before = td_monotonic()
        check(unsafe clock_gettime(CLOCK_MONOTONIC, &ts) == 0, "clock_gettime(CLOCK_MONOTONIC)")
        let now = Int64(ts.tv_sec) * 1_000_000_000 + Int64(ts.tv_nsec)
        check(now >= before && now <= td_monotonic(), "is monotonic time")
        // clock_nanosleep: until an absolute time, and for a duration.
        var until = timespec()
        _ = unsafe clock_gettime(CLOCK_MONOTONIC, &until)
        let due = Int64(until.tv_sec) * 1_000_000_000 + Int64(until.tv_nsec) + 2 * millisecond
        until.tv_sec = due / 1_000_000_000
        until.tv_nsec = Int(due % 1_000_000_000)
        check(unsafe clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &until, nil) == 0 && td_monotonic() >= due,
              "clock_nanosleep until an absolute time")
        var span = timespec()
        span.tv_nsec = Int(millisecond)
        let start = td_monotonic()
        check(unsafe clock_nanosleep(CLOCK_MONOTONIC, 0, &span, nil) == 0 && td_monotonic() >= start + millisecond,
              "clock_nanosleep for a duration")
        span.tv_nsec = 1_000_000_000
        check(unsafe clock_nanosleep(CLOCK_MONOTONIC, 0, &span, nil) == 22,
              "clock_nanosleep refuses a bad time, returning the error")
        check(getpid() == 1, "getpid")
    }

    /// calloc zeroes; realloc keeps the contents as it grows.
    static func heap() {
        guard let zeroed = unsafe calloc(64, 64) else { return check(false, "calloc") }
        var clear = true
        for i in 0..<4096 where unsafe zeroed.load(fromByteOffset: i, as: UInt8.self) != 0 { clear = false }
        check(clear, "calloc zeroes")
        for i in 0..<4096 { unsafe zeroed.storeBytes(of: UInt8(truncatingIfNeeded: i), toByteOffset: i, as: UInt8.self) }
        guard let grown = unsafe realloc(zeroed, 256 * 1024) else { return check(false, "realloc") }
        var kept = true
        for i in 0..<4096 where unsafe grown.load(fromByteOffset: i, as: UInt8.self) != UInt8(truncatingIfNeeded: i) {
            kept = false
        }
        check(kept, "realloc keeps the contents")
        unsafe free(grown)
    }

    /// A String's second word: its object, and in the bits an address
    /// doesn't use, what kind it is and a short one's length.
    static func object(_ s: borrowing String) -> UInt64 { unsafe unsafeBitCast(copy s, to: (UInt64, UInt64).self).1 }

    /// The references to a large String's storage: the word after its type.
    static func references(_ object: UInt64) -> UInt64 {
        unsafe UnsafePointer<UInt64>(bitPattern: UInt(object & 0x0fff_ffff_ffff_fff8))![1]
    }

    /// A String's object comes back from a retain as it went in, with the
    /// bits that aren't its address (system/sys/floor/bridge.c), and each
    /// reference taken is given back.
    static func strings() {
        var short = ""
        for i in 0..<Int(td_runtime_domain != 0 ? 3 : 1) { short += i == 0 ? "a" : "b" }
        let bits = object(short)
        check(bits >> 56 == 0xe3, "a short String of three")
        check(bridgeRetain(bits) == bits, "a short String retained keeps its length")
        check(bridgeRetain(bits, 2) == bits, "and retained twice at once")

        // The top four bits but the first, and the low three, are never the address's.
        var made: InlineArray<2, UInt64> = [0x1000, 1]
        unsafe withUnsafeMutablePointer(to: &made) { p in
            let tagged = UInt64(UInt(bitPattern: p)) | 0x7000_0000_0000_0000
            check(bridgeRetain(tagged) == tagged, "an object retained keeps its spare bits")
            check(unsafe p.pointee[1] == 2, "and has a reference more")
            check(unsafe bridgeRetain(tagged, 3) == tagged && p.pointee[1] == 5, "and three more")
            unsafe p.pointee[1] = UInt64(Int64.max)
            check(unsafe bridgeRetain(tagged) == tagged && p.pointee[1] == UInt64(Int64.max), "static data isn't counted")
        }

        var large = ""
        for _ in 0..<64 { large += short }
        let storage = object(large), before = references(storage)
        var copies: [String] = []
        for _ in 0..<100 { copies.append(large) }
        check(references(storage) == before + 100, "a hundred copies are a hundred references")
        copies.removeAll()
        check(references(storage) == before, "let go, they are none")
        check(large.utf8.count == 192, "and the String is whole")
    }

    /// The tier is what the features make it; getauxval and elf_aux_info
    /// give the baseline's bits and the record's.
    static func cpuFeatures() {
        let tier = td_cpu_tier(), features = td_cpu_features()
        check(tier >= 1 && tier <= 3, "a tier from 1 to 3")
        let tier2 = CROI_TIER_2_FEATURES, tier3 = CROI_TIER_3_FEATURES
        let made: UInt32 = tier3 != 0 && features & tier3 == tier3 ? 3 : features & tier2 == tier2 ? 2 : 1
        check(made == tier, "the tier its features make")
        #if arch(x86_64)
        var regs = InlineArray<4, UInt32>(repeating: 0)
        var span = regs.mutableSpan
        span.withUnsafeMutableBufferPointer { unsafe td_cpuid(7, 0, $0.baseAddress!) }
        check(features & CROI_FEATURE_AVX2 == 0 || regs[1] & (1 << 5) != 0, "AVX2 only where CPUID has it")
        check(td_cpu_vector_bytes() == 0, "no vector length")
        let baseline: UInt = 1 << 25 | 1 << 26  // SSE, SSE2
        #elseif arch(arm64)
        check(features & CROI_FEATURE_SVE == 0 || td_cpu_vector_bytes() >= 16, "SVE's vector length")
        check(features & CROI_FEATURE_SVE2 == 0 || features & CROI_FEATURE_SVE != 0, "SVE2 within SVE")
        let baseline: UInt = 1 << 0 | 1 << 1 | 1 << 8 | 1 << 20  // FP, ASIMD, ATOMICS, ASIMDDP
        check((getauxval(UInt(AT_HWCAP)) & 1 << 22 != 0) == (features & CROI_FEATURE_SVE != 0), "HWCAP_SVE")
        check((getauxval(UInt(AT_HWCAP2)) & 1 << 1 != 0) == (features & CROI_FEATURE_SVE2 != 0), "HWCAP2_SVE2")
        #else
        check((td_cpu_vector_bytes() != 0) == (features & CROI_FEATURE_V != 0), "V's vlenb")
        let baseline: UInt = 1 << 8 | 1 << 12 | 1 << 0 | 1 << 5 | 1 << 3 | 1 << 2  // IMAFDC
        #endif
        check(getauxval(UInt(AT_HWCAP)) & baseline == baseline, "AT_HWCAP has the baseline")
        check(getauxval(UInt(AT_PAGESZ)) == 4096, "AT_PAGESZ")
        unsafe __errno_location().pointee = 0
        let unknown = getauxval(99)
        let error = unsafe __errno_location().pointee
        check(unknown == 0 && error == 2, "an unknown entry: ENOENT")
        var hwcap: UInt = 0
        check(unsafe elf_aux_info(AT_HWCAP, &hwcap, 8) == 0 && hwcap == getauxval(UInt(AT_HWCAP)),
              "elf_aux_info agrees")
        check(unsafe elf_aux_info(AT_HWCAP, &hwcap, 4) == 22, "elf_aux_info: EINVAL for a short buffer")
        check(unsafe elf_aux_info(99, &hwcap, 8) == 2, "elf_aux_info: ENOENT")
    }
}
