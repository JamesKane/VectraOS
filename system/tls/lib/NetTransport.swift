// SPDX-License-Identifier: BSD-3-Clause

// A dialed connection as a TLS transport (D190): `dial` gives the
// conversation, its `data` is the byte stream, and the connection's ctl
// stays open with it so the conversation lives as long as the TLS one.
//
//     let tcp = try ns.dial("tcp!example.org!443")
//     var tls = try TLSConnection(transport: NetTransport(tcp), config: config)

import IPC
import Node

public struct NetTransport: TLSTransport, ~Copyable {
  var connection: NetConnection

  public init(_ connection: consuming NetConnection) { self.connection = connection }

  /// The connection's directory, `/net/tcp/4`.
  public var directory: String { connection.dir }

  public mutating func receive(max: Int) throws(TLSError) -> [UInt8] {
    do {
      return try connection.data.read(offset: 0, max: UInt32(max))
    } catch {
      throw TLSError.transport
    }
  }

  public mutating func send(_ bytes: [UInt8]) throws(TLSError) {
    var at = 0
    while at < bytes.count {
      do {
        let n = try connection.data.write(offset: 0, Array(bytes[at...]))
        if n == 0 { throw TLSError.transport }
        at += Int(n)
      } catch {
        throw TLSError.transport
      }
    }
  }
}
