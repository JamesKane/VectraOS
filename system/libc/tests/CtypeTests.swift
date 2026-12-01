// SPDX-License-Identifier: BSD-3-Clause

// <ctype.h> (M6d) against the host's glibc in the "C" locale: every class
// and both mappings at EOF and each unsigned char's value; and strerror_r's
// XSI contract: 0, ERANGE when the message is truncated, EINVAL with
// "Unknown error N" for an unknown number, as glibc's __xpg_strerror_r
// (whose words for known numbers are Linux's, ours POSIX's).

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import HostSystem
@testable import LibC
import Testing

@Test func ctypeMatchesGlibcInTheCLocale() {
  setlocale(LC_ALL, "C")
  typealias Pair = (String, (Int32) -> Int32, (Int32) -> Int32)
  let pairs: [Pair] = [
    ("isalnum", { HostSystem.isalnum($0) }, LibC.isalnum), ("isalpha", { HostSystem.isalpha($0) }, LibC.isalpha),
    ("isblank", { HostSystem.isblank($0) }, LibC.isblank), ("iscntrl", { HostSystem.iscntrl($0) }, LibC.iscntrl),
    ("isdigit", { HostSystem.isdigit($0) }, LibC.isdigit), ("isgraph", { HostSystem.isgraph($0) }, LibC.isgraph),
    ("islower", { HostSystem.islower($0) }, LibC.islower), ("isprint", { HostSystem.isprint($0) }, LibC.isprint),
    ("ispunct", { HostSystem.ispunct($0) }, LibC.ispunct), ("isspace", { HostSystem.isspace($0) }, LibC.isspace),
    ("isupper", { HostSystem.isupper($0) }, LibC.isupper), ("isxdigit", { HostSystem.isxdigit($0) }, LibC.isxdigit),
  ]
  for c in Int32(-1)...255 {
    for (name, host, ours) in pairs {
      #expect((host(c) != 0) == (ours(c) != 0), "\(name)(\(c))")
    }
    #expect(HostSystem.tolower(c) == LibC.tolower(c), "tolower(\(c))")
    #expect(HostSystem.toupper(c) == LibC.toupper(c), "toupper(\(c))")
  }
}

/// Whether the host's libc is glibc: the tests that look up its private entry points
/// (__xpg_strerror_r, __isoc23_strtol) are skipped elsewhere, with this as the reason.
let hostIsGlibc: Bool = {
  #if canImport(Glibc)
  true
  #else
  false
  #endif
}()

typealias XSIStrerror = @convention(c) (Int32, UnsafeMutablePointer<CChar>?, Int) -> Int32

@Test(.enabled(if: hostIsGlibc, "compares with glibc's __xpg_strerror_r, which only glibc has"))
func strerrorRFollowsXSI() throws {
  let glibcs = try #require(dlsym(nil, "__xpg_strerror_r").map { unsafeBitCast($0, to: XSIStrerror.self) })
  // The numbers our <errno.h> defines, and some neither knows (Linux's
  // run to 134 here; ours are a subset so far).
  for errnum in Int32(-3)...210 where LibC.errorMessage(errnum) != nil || errnum < 0 || errnum > 200 {
    for size in [0, 1, 5, 16, 64] {
      var host = [CChar](repeating: 0x7F, count: 64), ours = host
      let h = glibcs(errnum, &host, size), o = LibC.strerror_r(errnum, &ours, size)
      if let message = LibC.errorMessage(errnum) {
        // Known: our words (POSIX's), so the truncation is by their length.
        #expect(o == (message.utf8CodeUnitCount < size ? 0 : ERANGE), "strerror_r(\(errnum), \(size)): \(o)")
      } else {
        #expect(h == o, "strerror_r(\(errnum), \(size)): glibc \(h), ours \(o)")
      }
      if size > 0 {
        let text = String(cString: ours)
        #expect(text.utf8.count < size, "strerror_r(\(errnum), \(size)) is terminated in the buffer")
        if size == 64 && (h != 0 || errnum == 0) {
          // Unknown numbers have the same words; known ones are POSIX's.
          if h != 0 { #expect(String(cString: host) == text, "strerror_r(\(errnum))'s text") }
        }
      }
    }
  }
}
