// SPDX-License-Identifier: BSD-3-Clause

// A session's service board, mounted at /srv (architecture §4): a user's
// own programs post Node channels by name, as 9front's /srv does, so they
// can find each other without a global registry. Posting goes through the
// Board protocol; reading is Node, where a posted name forwards walks to
// the channel posted. A post whose program has gone disappears.

import IPC

@IPCLibrary(id: "todhchai.srv", version: 1)
public enum SrvIPC {
  public enum BoardError: Int32, IPCErrorCode, Sendable {
    case exists = 1
    case notFound
    case badName
  }

  public protocol Board {
    /// Posts `node` (a Node channel) as `name`. The post is this channel's:
    /// it goes when `node`'s peer closes, and only this channel withdraws it.
    func post(_ name: String, _ node: consuming Handle) throws(BoardError)
    /// Takes down this channel's post `name`; `notFound` if it has none of
    /// that name.
    func withdraw(_ name: String) throws(BoardError)
  }
}

/// The board service: a tree of posted names, served as Node, and the
/// Board protocol that changes it. A post is its poster's (the Board channel
/// it came on): only that channel withdraws it. A post goes when the posted
/// channel's peer closes, so a service that restarts may post its name again.
public final class SrvBoard: @unchecked Sendable {
  public let tree: NodeTree
  let dispatcher: IPCDispatcher
  /// What is posted, for the dispatcher's thread alone: each name's poster (the
  /// number of the Board channel), its node and the watch on its channel.
  var posts: [(name: String, poster: UInt64, node: TreeNode, watch: UInt64?)] = []
  var posters: UInt64 = 0

  public init(dispatcher: IPCDispatcher) {
    self.dispatcher = dispatcher
    tree = NodeTree(dispatcher: dispatcher)
  }

  /// Serves the board's Node tree (what /srv mounts).
  public func serveNode(_ channel: consuming Handle) throws(Status) { try tree.serve(channel) }

  /// Serves the Board protocol, for posting: one poster a channel.
  public func serveBoard(_ channel: consuming Handle) throws(Status) {
    posters += 1
    try dispatcher.add(SrvIPC.BoardServer(channel: channel, impl: Poster(board: self, poster: posters)))
  }

  struct Poster: SrvIPC.BoardHandler {
    let board: SrvBoard
    let poster: UInt64

    mutating func post(_ name: String, _ node: consuming Handle) throws(SrvIPC.BoardError) {
      guard NodeIPC.isValidName(name) else { throw .badName }
      guard board.tree.node(name) == nil else { throw .exists }
      // The post goes with its channel: the board watches it for its peer closing
      // (the tree's mount owns it; the watch ends before the post does).
      let mounted = board.tree.mount(name, node)
      var watch: UInt64?
      if case .remote(let remote) = mounted.content {
        let board = self.board
        watch = try? board.dispatcher.watch(observing: remote.client.connection.channel.raw,
                                            signals: Signals.peerClosed) { _ in
          board.tree.remove(mounted)
          board.posts.removeAll { $0.node === mounted }
          return false
        }
      }
      board.posts.append((name, poster, mounted, watch))
    }

    mutating func withdraw(_ name: String) throws(SrvIPC.BoardError) {
      guard NodeIPC.isValidName(name), let i = board.posts.firstIndex(where: { NodeIPC.same($0.name, name) }),
        board.posts[i].poster == poster
      else { throw .notFound }  // another poster's is not found by this one
      let post = board.posts.remove(at: i)
      if let watch = post.watch { board.dispatcher.unwatch(watch) }
      board.tree.remove(post.node)
    }
  }
}
