// SPDX-License-Identifier: BSD-3-Clause

// Notes (note(2)): the ones a program raises on itself by what it does,
// which the floor raises (runtime.c's td_note). A process can't post one to
// another.

import TDFloor

public enum Note {
  /// The longest a note may be, in bytes.
  public static var max: Int { 127 }

  /// The program's handler, set once and read after that.
  nonisolated(unsafe) static var handler: (@Sendable (String) -> Bool)? = nil

  /// From now on this process takes its notes: each given to `handler` on
  /// the thread that raised it, in the call that did. When the handler
  /// returns false, the process ends with the note as its exit string, as
  /// with no handler (Plan 9's NDFLT). Once a process: `busy` after that.
  public static func notify(_ handler: @escaping @Sendable (String) -> Bool) throws(Status) {
    lock(address(of: &setting))
    defer { unlock(address(of: &setting)) }
    guard self.handler == nil else { throw .busy }
    self.handler = handler
    let set = unsafe td_notify { text in
      guard let text = unsafe text, let handler = Note.handler else { return false }
      var bytes: [UInt8] = []
      while unsafe text[bytes.count] != 0 { bytes.append(UInt8(bitPattern: unsafe text[bytes.count])) }
      return handler(String(decoding: bytes, as: UTF8.self))
    }
    if !set {
      self.handler = nil
      throw .busy
    }
  }

  nonisolated(unsafe) static var setting: UInt32 = 0
}
