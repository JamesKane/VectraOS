// SPDX-License-Identifier: BSD-3-Clause

// rc's terminal: started with no stdio and a /dev/cons (kbdfs's on the
// console, the terminal's in a cpu session), rc opens it as its terminal,
// as Plan 9's init opens #c/cons, and shares it with its programs. One
// thread reads it into a queue, and another gives the queue to the program
// that has the terminal: the last one lent it (a foreground program given
// rc's own stdin: its stdin ring). With none, rc reads the queue. So what
// is typed goes to whoever next reads, as from a terminal both have open:
// what came before a program started is the program's, and what it was given
// and had not read when it ended is taken back. A read of nothing is ^D's
// end, of the program that has the terminal or else of rc. rc's own reads
// wake for a note of its own.

import FDIO
import Sys

final class Terminal: @unchecked Sendable {
  /// A line as it was read (or part of one), or ^D's end.
  enum Input {
    case bytes([UInt8])
    case end
  }
  let lock = Lock()
  /// Held while a program's ring is written, and to take its unread bytes
  /// back: so none are given to a ring already taken back. Taken before
  /// `lock`.
  let writing = Lock()
  /// What came and nobody has been given.
  var queue: [Input] = []
  /// rc's own input has ended.
  var ended = false
  /// The programs lent the terminal (their stdin rings), the last the one
  /// input goes to.
  var lent: [ChildStream] = []
  /// A generation word that whoever waits for a change waits on (a futex).
  let word: UnsafeMutablePointer<UInt32>

  /// The process's terminal, when it has /dev/cons.
  nonisolated(unsafe) static var current: Terminal? = nil

  /// `cons`, an fdio descriptor of /dev/cons, read.
  init(cons: Int32) throws(Status) {
    word = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
    word.initialize(to: 0)
    _ = try Thread.spawn { self.readConsole(cons) }
    _ = try Thread.spawn { self.feed() }
  }

  func bump() {
    _ = lock.withLock { word.pointee &+= 1 }
    _ = Futex.wake(word, count: Int.max)
  }

  /// /dev/cons, a line a read, to rc's end or an error: an empty read is
  /// ^D's end. Where it has ended for good every read is empty, so the next
  /// is made once the end has been taken.
  func readConsole(_ cons: Int32) {
    var buffer = [UInt8](repeating: 0, count: 1024)
    while !lock.withLock({ ended }) {
      guard case .success(let n) = buffer.withUnsafeMutableBytes({ b in FDIO.read(cons, into: b) }) else { break }
      lock.withLock { queue.append(n > 0 ? .bytes(Array(buffer[0..<n])) : .end) }
      bump()
      if n == 0 { waitUntilTaken() }
    }
    lock.withLock { ended = true }
    bump()
  }

  func waitUntilTaken() {
    while true {
      let (empty, generation) = lock.withLock { (queue.isEmpty, word.pointee) }
      if empty { return }
      try? Futex.wait(word, current: generation)
    }
  }

  /// Gives what comes to the program that has the terminal, while one does.
  func feed() {
    while true {
      let (ready, generation) = lock.withLock { (!queue.isEmpty && !lent.isEmpty, word.pointee) }
      if ready { writing.withLock { giveNext() } } else { try? Futex.wait(word, current: generation) }
    }
  }

  /// The queue's next to the program that has the terminal: at most a slot
  /// of its ring, so that it is known what a program that has gone was
  /// given. With `writing`.
  func giveNext() {
    let next = lock.withLock { () -> (to: ChildStream, input: Input)? in
      guard let to = lent.last, let first = queue.first else { return nil }
      queue.removeFirst()
      if case .bytes(let b) = first, b.count > 128 {
        queue.insert(.bytes(Array(b[128...])), at: 0)
        return (to, .bytes(Array(b[..<128])))
      }
      return (to, first)
    }
    guard let next else { return }
    switch next.input {
    case .bytes(let b):
      if (try? next.to.write(b)) == nil {
        // It has gone, or has closed it.
        lock.withLock { queue.insert(next.input, at: 0) }
        takeBack(next.to)
      }
    case .end:
      if (try? next.to.closeInput()) == nil {
        lock.withLock { queue.insert(.end, at: 0) }
        takeBack(next.to)
      } else {
        // What it hasn't read yet it still may: taken back once it ends.
        lock.withLock { lent.removeAll { $0 === next.to } }
      }
    }
    bump()
  }

  /// rc's next input, waiting until some comes; nil at its end. With
  /// `notes`, empty when a note came first (for rc to take at its prompt).
  func read(notes wake: Bool = false) -> [UInt8]? {
    while true {
      let (input, end, noted, generation) = lock.withLock { () -> (Input?, Bool, Bool, UInt32) in
        let first = queue.isEmpty ? nil : queue.removeFirst()
        if case .end? = first { ended = true }
        return (first, ended, NoteQueue.shared.waiting, word.pointee)
      }
      if input != nil { bump() }
      if case .bytes(let b)? = input { return b }
      if wake && noted { return [] }
      if end { return nil }
      try? Futex.wait(word, current: generation)
    }
  }

  /// `ring` has the terminal (a program's stdin), until `reclaim`.
  func lend(_ ring: ChildStream) {
    lock.withLock { lent.append(ring) }
    bump()
  }

  /// The program that was lent `ring` has ended.
  func reclaim(_ ring: ChildStream) {
    writing.withLock { takeBack(ring) }
    bump()
  }

  /// `ring`'s program has gone: what it had not read is next in the queue.
  /// With `writing`.
  func takeBack(_ ring: ChildStream) {
    let unread = ring.takeBack()
    lock.withLock {
      lent.removeAll { $0 === ring }
      if unread.ended { queue.insert(.end, at: 0) }
      if !unread.bytes.isEmpty { queue.insert(.bytes(unread.bytes), at: 0) }
    }
  }
}
