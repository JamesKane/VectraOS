// SPDX-License-Identifier: BSD-3-Clause

// What `volume`, `snap`, `send` and `receive` are while fs has no volume to
// serve: each opens, so that a service that mounts it starts, and every call
// past that fails with `io`, so its user hears at once that the volume isn't
// there, not that a file isn't.

import IPC
import Node
import Sys

public struct Unmounted: NodeIPC.NodeHandler {
  let dispatcher: IPCDispatcher

  /// Serves the mount channel `channel` so, on `dispatcher`: not the tree's,
  /// whose walks into the mount wait for the answer.
  public static func serve(_ channel: consuming Handle, on dispatcher: IPCDispatcher) throws(Status) {
#if hasFeature(Embedded)
    try dispatcher.listen(channel) { dispatcher.serving(NodeIPC.NodeServer(impl: Unmounted(dispatcher: dispatcher))) }
#else
    _ = try dispatcher.add(NodeIPC.NodeServer(channel: channel, impl: Unmounted(dispatcher: dispatcher)))
#endif
  }

  static var root: NodeIPC.Qid { NodeIPC.Qid(path: 1, version: 0, kind: .directory) }

  public mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
    var results: [NodeIPC.Outcome] = []
    for op in ops {
      switch op {
      case .walk(let names) where names.isEmpty: results.append(.walked([]))
      case .stat: results.append(.stat(NodeIPC.Stat(qid: Self.root, name: "", size: 0, modified: 0, attributes: [])))
      default: return failed(results)
      }
    }
    guard open else { return NodeIPC.Reply(results: results, failure: nil, node: nil) }
    do throws(Status) {
#if hasFeature(Embedded)
      let dispatcher = self.dispatcher
      return NodeIPC.Reply(results: results, failure: nil, node: try dispatcher.connect(
        dispatcher.serving(NodeIPC.NodeServer(impl: self))))
#else
      let ends = try Channel.create()
      try Self.serve(ends.b, on: dispatcher)
      return NodeIPC.Reply(results: results, failure: nil, node: ends.a)
#endif
    } catch {
      return failed(results)
    }
  }

  func failed(_ results: [NodeIPC.Outcome]) -> NodeIPC.Reply {
    NodeIPC.Reply(results: results, failure: NodeIPC.Failure(index: UInt32(results.count), code: NodeError.io.rawValue), node: nil)
  }

  public mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead { NodeIPC.Ahead(batch(ops, open: true)) }

  public func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Ahead {
    throw .io
  }
  public func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Reply {
    throw .io
  }
  public func clunk(_ fids: [UInt32]) throws(NodeError) { throw .io }
  public func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeError) { throw .io }
  public func memory(executable: Bool) throws(NodeError) -> NodeIPC.Memory { throw .io }
  public func wstat(_ change: NodeIPC.Wstat) throws(NodeError) { throw .io }
  public func clone(_ channel: consuming Handle) { try? Self.serve(channel, on: dispatcher) }
}
