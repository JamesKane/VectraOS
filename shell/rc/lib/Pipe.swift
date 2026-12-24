// SPDX-License-Identifier: BSD-3-Clause

// rc's pipe on a system whose both ends are rc's (the device's, where rc
// relays its programs' rings, D46): a queue in memory, with its holders
// counted as Plan 9 counts a pipe's descriptors.

import Sys

/// A pipe: the bytes written and not yet read.
final class PipeQueue: @unchecked Sendable {
  /// A writer waits while this many bytes or more are unread, once the
  /// pipe is paced.
  static let limit = 32_768
  let lock = Lock()
  var chunks: [[UInt8]] = []
  var unread = 0
  /// Whether its reader runs beside its writers. Until it does they never
  /// wait: it may not start before they are done.
  var paced = false
  /// Its writers, counted: rc, which drops its hold once the stage writing
  /// the pipe is started, and what copies that program's output, which writes
  /// on until the program's output ends. The pipe ends with the last.
  var writers = 1
  /// Likewise its readers; none, and a write goes nowhere.
  var readers = 1
  /// A generation word, which each side sleeps on (a futex).
  let word: UnsafeMutablePointer<UInt32>

  init() {
    word = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
    word.initialize(to: 0)
  }
  deinit { word.deallocate() }

  /// Changes it, and wakes whoever sleeps on it.
  func change<R>(_ body: () -> R) -> R {
    let result = lock.withLock { () -> R in
      word.pointee &+= 1
      return body()
    }
    _ = Futex.wake(word, count: Int.max)
    return result
  }

  /// False if its reader has gone, before this or while it waits.
  func write(_ bytes: [UInt8]) -> Bool {
    while true {
      let (full, gone, generation) = lock.withLock { (paced && unread >= Self.limit, readers == 0, word.pointee) }
      if gone { return false }
      if !full { break }
      try? Futex.wait(word, current: generation)
    }
    return change {
      guard readers > 0 else { return false }
      if !bytes.isEmpty { chunks.append(bytes) }
      unread += bytes.count
      return true
    }
  }

  /// The next bytes, waiting for some; nil at the end.
  func read() -> [UInt8]? {
    while true {
      let (some, ended, generation) = lock.withLock { (!chunks.isEmpty, writers == 0, word.pointee) }
      if some {
        // One reader at a time, but its descriptor may be shared.
        let next = change { () -> [UInt8]? in
          guard !chunks.isEmpty else { return nil }
          let first = chunks.removeFirst()
          unread -= first.count
          return first
        }
        if let next { return next }
        continue
      }
      if ended { return nil }
      try? Futex.wait(word, current: generation)
    }
  }
}

/// One end of a pipe.
public final class PipeStream: RcStream, @unchecked Sendable {
  let queue: PipeQueue
  /// Its reading end (a program given it reads it).
  let reads: Bool
  public var source: Bool? { reads }
  /// Something was written after its reader had gone; under the queue's lock.
  var refused = false
  public var broken: Bool { queue.lock.withLock { refused } }

  init(_ queue: PipeQueue, reads: Bool) {
    self.queue = queue
    self.reads = reads
  }

  /// A pipe's reading end and its writing end.
  public static func pair() -> (RcStream, RcStream) {
    let queue = PipeQueue()
    return (PipeStream(queue, reads: true), PipeStream(queue, reads: false))
  }

  /// One more holder, which will `close` it once.
  public func hold() -> Bool {
    queue.change { if reads { queue.readers += 1 } else { queue.writers += 1 } }
    return true
  }

  public func paced() { queue.change { queue.paced = true } }

  public func write(_ bytes: [UInt8]) {
    if !reads, !queue.write(bytes) { queue.lock.withLock { refused = true } }
  }

  /// A program's output: a reader that has gone is the program's to hear of.
  public func relay(_ bytes: [UInt8]) -> Bool { !reads && queue.write(bytes) }

  public func read() -> [UInt8]? { reads ? queue.read() : nil }

  /// Drops a hold.
  public func close() {
    queue.change {
      if reads {
        if queue.readers > 0 { queue.readers -= 1 }
        if queue.readers == 0 { (queue.chunks, queue.unread) = ([], 0) }
      } else if queue.writers > 0 {
        queue.writers -= 1
      }
    }
  }
}
