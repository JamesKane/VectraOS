// SPDX-License-Identifier: BSD-3-Clause

// Descriptors 0 to 2 for a program Athanor starts, which has no floor
// (TDFloor) to hold them: the terminal's dev/cons, where one is mounted at
// /mnt/term (a cpu session), else the system log, which nothing is read
// from. The namespace the program was started with says which, whatever is
// mounted later.

#if !canImport(TDNative)
import Node
import Sys

public enum ProgramConsole {
  /// A connection to dev/cons, its calls one at a time.
  final class Terminal: @unchecked Sendable {
    let lock = Lock()
    var client: NodeIPC.NodeClient
    init(_ client: consuming NodeIPC.NodeClient) { self.client = client }

    static func open() -> Terminal? {
      guard let ns = Namespace.process, ns.mountPoints.contains("/mnt/term"), let c = try? ns.open("/mnt/term/dev/cons")
      else { return nil }
      return Terminal(c)
    }
  }

  /// What is written goes on one connection and reads come on another: a
  /// read waits for a line, and writes go on meanwhile.
  static let output = Terminal.open()
  static let input = output == nil ? nil : Terminal.open()

  /// Whether a terminal is there to read from.
  public static var isTerminal: Bool { output != nil }

  /// The next line typed; empty at the end of input, nil with no terminal.
  public static func read() -> [UInt8]? {
    guard let input else { return nil }
    return input.lock.withLock { try? input.client.read(offset: 0, max: 4096) }
  }

  public static func write(_ bytes: [UInt8]) {
    let sent = output.map { out in
      out.lock.withLock { () -> Bool in
        var at = 0
        while at < bytes.count {
          let n = min(bytes.count - at, NodeIPC.maxIO)
          guard (try? out.client.write(offset: 0, Array(bytes[at..<(at + n)]))) != nil else { return false }
          at += n
        }
        return true
      }
    }
    if sent != true { Log.write(String(decoding: bytes, as: UTF8.self)) }
  }

  public static func write(_ text: String) { write(Array(text.utf8)) }
}
#endif

