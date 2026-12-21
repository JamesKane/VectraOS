// SPDX-License-Identifier: BSD-3-Clause

// fs clients made from a capability: a session of their own on it.

import IPC
import Node
import Sys

extension FsIPC.DirectoryClient {
  /// A client of the directory a capability names: a session of its own on it.
  public init(connect capability: consuming Handle) throws(Status) {
    self.init(session: try IPCSession.attach(to: capability))
  }
}

extension FsIPC.LiveQueryClient {
  /// A client of the live query a capability names.
  public init(connect capability: consuming Handle) throws(Status) {
    self.init(session: try IPCSession.attach(to: capability))
  }
}
