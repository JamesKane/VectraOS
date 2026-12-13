import CroiRuntime

// LibcReviewSuite.c: what the libc's review (wave 5 of docs/review.md)
// found, and only C can say.
@_extern(c, "libc_review_sprintf") func libcReviewSprintf() -> Int32
@_extern(c, "libc_review_snprintf_huge") func libcReviewSnprintfHuge() -> Int32
@_extern(c, "libc_review_malloc_max") func libcReviewMallocMax() -> Int32
@_extern(c, "libc_review_realloc_max") func libcReviewReallocMax() -> Int32
@_extern(c, "libc_review_malloc_errno") func libcReviewMallocErrno() -> Int32
@_extern(c, "libc_review_flush_pipe") func libcReviewFlushPipe() -> Int32
@_extern(c, "libc_review_flush_pipe_stream") func libcReviewFlushPipeStream() -> Int32

/// Checks of the libc that its own suite didn't make. A suite ends at its
/// first failed check, so each is judged in the order here.
enum LibcReviewSuite {
    static func run() {
        check(libcReviewSprintf() != 0,
              "sprintf writes its text and NUL (vsprintf passes SIZE_MAX, which the formatter reads as -1)")
        check(libcReviewSnprintfHuge() != 0, "snprintf with a limit past INT64_MAX is a limit")
        check(libcReviewMallocMax() != 0, "malloc(SIZE_MAX) fails with NULL")
        check(libcReviewReallocMax() != 0, "realloc(p, SIZE_MAX) fails with NULL and keeps p")
        check(libcReviewMallocErrno() != 0, "a failed malloc sets errno to ENOMEM")
        check(libcReviewFlushPipe() != 0, "fflush(NULL) keeps what a pipe's stream read ahead")
        check(libcReviewFlushPipeStream() != 0, "fflush(stream) keeps what a pipe's stream read ahead")
    }
}
