import CroiRuntime

// LibcReviewSuite.c: what the libc's review (wave 5 of docs/review.md)
// found, and only C can say.
@_extern(c, "libc_review_sprintf") func libcReviewSprintf() -> Int32
@_extern(c, "libc_review_snprintf_huge") func libcReviewSnprintfHuge() -> Int32
@_extern(c, "libc_review_malloc_max") func libcReviewMallocMax() -> Int32
@_extern(c, "libc_review_realloc_max") func libcReviewReallocMax() -> Int32
@_extern(c, "libc_review_flush_pipe") func libcReviewFlushPipe() -> Int32
@_extern(c, "libc_review_flush_pipe_stream") func libcReviewFlushPipeStream() -> Int32

@_extern(c, "libc_review_getline") func libcReviewGetline() -> Int32
@_extern(c, "libc_review_getdelim") func libcReviewGetdelim() -> Int32
@_extern(c, "libc_review_strtok") func libcReviewStrtok() -> Int32
@_extern(c, "libc_review_stack_size") func libcReviewStackSize() -> Int32
@_extern(c, "libc_review_math") func libcReviewMath(_ which: Int32) -> Int32
@_extern(c, "libc_review_fdopen_append") func libcReviewFdopenAppend() -> Int32
@_extern(c, "libc_review_size_times_count") func libcReviewSizeTimesCount() -> Int32

/// Checks of the libc that its own suite didn't make. A suite ends at its
/// first failed check, so each is judged in the order here.
enum LibcReviewSuite {
    static func run() {
        check(libcReviewSprintf() != 0,
              "sprintf writes its text and NUL (vsprintf passes SIZE_MAX, which the formatter reads as -1)")
        check(libcReviewSnprintfHuge() != 0, "snprintf with a limit past INT64_MAX is a limit")
        check(libcReviewFlushPipe() != 0, "fflush(NULL) keeps what a pipe's stream read ahead")
        check(libcReviewFlushPipeStream() != 0, "fflush(stream) keeps what a pipe's stream read ahead")
        check(libcReviewFdopenAppend() != 0, "an fdopen \"a\" stream's flush writes at the end of the file")
        check(libcReviewSizeTimesCount() != 0, "fwrite and fread refuse a size times a count that overflows")
        check(libcReviewGetline() != 0, "getline reads a line into a buffer it grows, then -1 at the end")
        check(libcReviewGetdelim() != 0, "getdelim stops after its delimiter")
        check(libcReviewStackSize() != 0, "a thread made with pthread_attr_setstacksize has a stack that size")
        check(libcReviewStrtok() != 0, "strtok walks its tokens")
        check(libcReviewMath(0) != 0, "hypot(3, 4) is 5 and sqrt is a square root (it returned its argument)")
        check(libcReviewMath(1) != 0, "cbrt(-8) is -2")
        check(libcReviewMath(2) != 0, "fmax takes the number over a NaN")
        check(libcReviewMath(3) != 0, "fmin takes the number over a NaN")
        check(libcReviewMath(4) != 0, "lround(-2.5) is -3")
        check(libcReviewMath(5) != 0, "asin(0.9) and acos(0.9) are right (they take a square root)")
        // The heap's (system/sys/floor/Heap.swift): a size past what it can map is a failure.
        check(libcReviewMallocMax() != 0, "malloc(SIZE_MAX) fails with NULL")
        check(libcReviewReallocMax() != 0, "realloc(p, SIZE_MAX) fails with NULL and keeps p")
    }
}
