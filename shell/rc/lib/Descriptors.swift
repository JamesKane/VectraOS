// SPDX-License-Identifier: BSD-3-Clause

// Which of rc's descriptors a program is given, on a system that gives a
// ring to each (D46).

extension Rc {
  /// The descriptors a program started with `fds` is given, by their
  /// numbers: those below `limit`, at most `most`. Not 2 where it names the
  /// stream that 1 does (`>[2=1]`): a program given no 2 writes its stderr
  /// into its stdout, so one ring carries both and keeps their order, which
  /// two wouldn't.
  public static func given(_ fds: [Int32: RcStream], below limit: Int32, most: Int) -> [(fd: Int32, stream: RcStream)] {
    var out: [(fd: Int32, stream: RcStream)] = []
    for fd in 0..<limit where out.count < most {
      guard let stream = fds[fd] else { continue }
      if fd == 2, let one = fds[1], same(one, stream), stream.source != true { continue }
      out.append((fd, stream))
    }
    return out
  }

  /// Whether two descriptors name one stream: the same object, or the same
  /// one of the process's own descriptors.
  static func same(_ a: RcStream, _ b: RcStream) -> Bool {
    if a === b { return true }
    guard let n = a.standard else { return false }
    return n == b.standard
  }
}
