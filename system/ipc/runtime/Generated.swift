// SPDX-License-Identifier: BSD-3-Clause

// What @IPCLibrary's clients and servers are, whatever carries the messages.
// The generated code encodes, decodes and dispatches; how a client or server
// is made and how a server gets its requests is the transport's (extensions
// in Connection.swift, natively over sessions and hosted over channels).

/// A generated `<Name>Client`.
public protocol IPCClient: ~Copyable {
  /// A client on a connection another client had: the same peer, as
  /// another protocol it speaks.
  init(connection: consuming IPCClientConnection)
}

/// A generated `<Name>Server`: a handler, and the connection it answers on.
public protocol IPCServer: IPCServing, ~Copyable {
  associatedtype Impl
  init(connection: consuming IPCServerConnection, impl: Impl)
  /// Handles one request; false if the server has no method of its ordinal.
  mutating func dispatch(_ header: MessageHeader, _ message: IPCMessage) throws(IPCError<Never>) -> Bool
}
