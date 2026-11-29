// SPDX-License-Identifier: BSD-3-Clause

// A blocking TLS connection over a byte transport (D190): the handshake
// runs in `init`, then `read` and `write` carry application data. A
// service gives it the `data` of a dialed connection (NetTransport) and
// the entropy and the time; the keys never leave this value.

/// What a connection runs over: a byte stream, as /net/tcp/N/data is.
public protocol TLSTransport: ~Copyable {
  /// Some bytes, up to `max`; empty at the stream's end.
  mutating func receive(max: Int) throws(TLSError) -> [UInt8]
  /// All of `bytes`.
  mutating func send(_ bytes: [UInt8]) throws(TLSError)
}

public struct TLSConnection<Transport: TLSTransport & ~Copyable>: ~Copyable {
  var transport: Transport
  var client: TLSClient
  var pending: [UInt8] = []
  var finished = false

  /// Runs the handshake; throws what failed (after sending the server the
  /// alert for it).
  public init(transport: consuming Transport, config: TLSConfig) throws(TLSError) {
    self.transport = transport
    client = TLSClient(config: config)
    try self.transport.send(client.hello())
    while !client.isEstablished {
      let bytes = try self.transport.receive(max: 16 * 1024 + 512)
      if bytes.isEmpty { throw TLSError.transport }
      do throws(TLSError) {
        let out = try client.receive(bytes)
        if !out.send.isEmpty { try self.transport.send(out.send) }
        if out.closed { throw TLSError.closed }
        pending += out.application
      } catch {
        let record = client.fatalAlert(error)
        try? self.transport.send(record)
        throw error
      }
    }
  }

  /// The application protocol the server chose (ALPN), if any.
  public var selectedProtocol: [UInt8]? { client.selectedProtocol }

  /// Up to `max` bytes the server sent; empty once it closed.
  public mutating func read(max: Int) throws(TLSError) -> [UInt8] {
    while pending.isEmpty, !finished {
      let bytes = try transport.receive(max: 16 * 1024 + 512)
      if bytes.isEmpty {
        // The stream ended without close_notify: a truncation (§6.1).
        throw TLSError.transport
      }
      do throws(TLSError) {
        let out = try client.receive(bytes)
        if !out.send.isEmpty { try transport.send(out.send) }
        pending += out.application
        if out.closed { finished = true }
      } catch {
        try? transport.send(client.fatalAlert(error))
        throw error
      }
    }
    let n = min(max, pending.count)
    let bytes = Array(pending[0..<n])
    pending.removeFirst(n)
    return bytes
  }

  /// Sends `bytes`.
  public mutating func write(_ bytes: [UInt8]) throws(TLSError) {
    try transport.send(try client.seal(bytes))
  }

  /// Says close_notify; the transport is the caller's to close.
  public mutating func close() {
    let record = client.closeNotify()
    if !record.isEmpty { try? transport.send(record) }
  }
}
