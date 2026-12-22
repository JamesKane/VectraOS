// SPDX-License-Identifier: BSD-3-Clause

// errno (C23 §7.5), set from Swift (M6d): the C library's, through its
// location function, natively ours (native/errno.c, each thread's) and
// hosted the host's (glibc's __errno_location, Darwin's __error), so the
// differential tests compare it too.

#if canImport(Darwin)
@_extern(c, "__error") func errnoLocation() -> UnsafeMutablePointer<Int32>
#else
@_extern(c, "__errno_location") func errnoLocation() -> UnsafeMutablePointer<Int32>
#endif

/// The numbers the conversions set (errno.h's, Linux's values, which Darwin's EINVAL and ERANGE share).
enum Errno {
  static let invalid: Int32 = 22  // EINVAL
  static let brokenPipe: Int32 = 32  // EPIPE
  static let range: Int32 = 34  // ERANGE
  static let overflow: Int32 = 75  // EOVERFLOW

  @inline(__always) static func set(_ value: Int32) { unsafe errnoLocation().pointee = value }
}
