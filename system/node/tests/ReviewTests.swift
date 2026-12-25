// SPDX-License-Identifier: BSD-3-Clause

// The checks the node review's finder wrote (wave 5 of docs/review.md): each
// fails on the code as it stands, for the reason in its comment.

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import IDL
import IPC
import Node
import HostSystem
import Sys
import Testing

// MARK: Names

/// ".." is the parent in a walk, so no node may be called that: a client
/// that made one (in a directory it may create in) would put an entry in
/// listings that a walk can never reach and that a tool following listings
/// (cp -r, rm -r, the 9P export) reads as the parent. `isValidName` accepts
/// it, though its doc, `walk` (which tests ".." first) and `Namespace.clean`
/// all treat it apart.
@Test func noNodeCanBeCalledDotDot() throws {
  #expect(!NodeIPC.isValidName(".."))
  let s = try standard()
  defer { s.stop() }
  var root = try s.connect()
  var box = try root.open("box")
  #expect(remoteError { () throws(Client.Failure) in _ = try box.create("..", kind: .file) } == .badName)
  #expect(remoteError { () throws(Client.Failure) in _ = try box.create("..", kind: .directory) } == .badName)
  var file = try box.create("f", kind: .file)
  #expect(remoteError { () throws(Client.Failure) in try file.wstat(NodeIPC.Wstat(name: "..")) } == .badName)
  #expect(try box.list().map(\.name) == ["f"])
}

/// A board's post is a name in /srv, found by walking: ".." would be
/// unreachable, as above.
@Test func theBoardRefusesTheNameDotDot() throws {
  let boardService = try Service()
  let board = SrvBoard(dispatcher: boardService.dispatcher)
  let posting = try Channel.create()
  try board.serveBoard(posting.b)
  boardService.start()
  defer { boardService.stop() }
  var poster = SrvIPC.BoardClient(channel: posting.a)
  let editor = try service(["status": "x\n"])
  defer { editor.stop() }
  var refused: SrvIPC.BoardError?
  let posted = try editor.channel()
  do throws(IPCError<SrvIPC.BoardError>) { try poster.post("..", posted) } catch {
    if case .remote(let e) = error { refused = e }
  }
  #expect(refused == .badName)
}

/// Two spellings of cleaning a path must agree. `cleanname` splits String
/// Characters, so a combining mark after a "/" makes a Character that isn't
/// a "/" (and one after "." a name that isn't "."), where `clean`, by bytes,
/// splits at the "/" and takes the ".." off the name before it.
@Test func cleannameAgreesWithCleanOnTheBytes() throws {
  for path in ["/a/\u{301}/..", "/a/b\u{301}/../c", "/a//\u{301}b/../.."] {
    let names = try Namespace.clean(path)
    #expect(Namespace.cleanname(path) == "/" + names.joined(separator: "/"), "\(path.unicodeScalars.map { $0.value })")
  }
}

// MARK: The board

/// Node's `/srv` (srv.swift, README): "A post whose program has gone
/// disappears". It does so only when a walk into it fails; a listing made
/// first still shows it, and a program reading /srv to find a service
/// finds the dead one.
@Test func aPostWhoseProgramHasGoneIsNotListed() throws {
  let boardService = try Service()
  let board = SrvBoard(dispatcher: boardService.dispatcher)
  let posting = try Channel.create()
  try board.serveBoard(posting.b)
  boardService.start()
  defer { boardService.stop() }
  var poster = SrvIPC.BoardClient(channel: posting.a)
  let ns = Namespace()
  let reading = try Channel.create()
  try board.serveNode(reading.b)
  try ns.mount(reading.a, at: "/srv")

  let editor = try service(["status": "editing\n"])
  let posted = try editor.channel()
  try poster.post("gone", posted)
  #expect(try names(ns, "/srv") == ["gone"])
  editor.end()  // its program ends: its channel closes
  #expect(soon { ((try? names(ns, "/srv")) ?? ["error"]).isEmpty })
}

// MARK: ndb answers

/// What cs does with an answer longer than a read's `max`: the rest comes
/// on the next read (services/ndb's QueryFile.take).
final class ChunkedCS: @unchecked Sendable {
  let lock = Lock()
  var line: [UInt8] = []
}

/// `swarmRoles` reads cs's answer 1024 bytes at a time and splits each read
/// into words, so a word that straddles two reads is two words: "roles=alpha,beta"
/// cut after "be" gives the role "be" (and a word whose "roles=" fell on the
/// first side is lost with its tail). Roles are trust (D152): a cut word may
/// be another role's name.
@Test func swarmRolesReadsAnAnswerLongerThanOneRead() throws {
  let key = [UInt8](repeating: 0xAB, count: 32)
  let hex = String(repeating: "ab", count: 32)
  // The entry's words, "roles=alpha,beta,gamma" starting so that a 1024-byte read
  // ends in the middle of "beta".
  let head = "sys=n key=\(hex) pad="
  let roles = "roles=alpha,beta,gamma"
  let cut = "roles=alpha,be".utf8.count
  let pad = 1024 - cut - head.utf8.count - 1
  let answer = Array((head + String(repeating: "x", count: pad) + " " + roles).utf8)
  #expect(answer.count > 1024)

  let service = try Service()
  let cs = ChunkedCS()
  service.tree.stream("cs", NodeStream(perChannel: {
    NodeStreamChannel(take: { max in
      cs.lock.withLock {
        let n = Swift.min(max, cs.line.count)
        defer { cs.line.removeFirst(n) }
        return Array(cs.line[..<n])
      }
    }, write: { (data: [UInt8]) throws(NodeError) -> UInt32? in
      cs.lock.withLock { cs.line = answer }
      return UInt32(data.count)
    })
  }))
  service.start()
  defer { service.stop() }
  let ns = Namespace()
  try ns.mount(service.channel(), at: "/net")
  let found = ns.swarmRoles(of: key)
  #expect(found == ["alpha", "beta", "gamma"].map { Array($0.utf8) })
}

// MARK: Rings

/// A Node server whose `attach` serves the ring with `NodeRing`, each entry
/// started by `started` (on the dispatcher's thread).
struct RingHandler: NodeIPC.NodeHandler {
  let dispatcher: IPCDispatcher
  let started: @Sendable (UInt64, @escaping @Sendable (Result<UInt32, NodeError>) -> Void) -> Void
  var ring: NodeRing?

  mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
    NodeIPC.Reply(results: [], failure: NodeIPC.Failure(index: 0, code: NodeError.unsupported.rawValue), node: nil)
  }
  mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
    NodeIPC.Ahead(results: [], failure: NodeIPC.Failure(index: 0, code: NodeError.unsupported.rawValue), node: nil, data: nil)
  }
  func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Ahead {
    throw .unsupported
  }
  func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Reply {
    throw .unsupported
  }
  func clunk(_ fids: [UInt32]) throws(NodeError) { throw .unsupported }
  func clone(_ channel: consuming Handle) {}
  func memory(executable: Bool) throws(NodeError) -> NodeIPC.Memory { throw .unsupported }
  func wstat(_ change: NodeIPC.Wstat) throws(NodeError) { throw .unsupported }
  mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeError) {
    let started = self.started
    ring = try NodeRing(bulk, dispatcher: dispatcher) { op, offset, data, done in started(offset, done) }
  }
}

/// A started entry's completion is published before the server releases the
/// SQ slot it came from (`serve` answers inside the loop and releases after
/// it), so a client that reaps the completion finds the SQ still full. It
/// has nothing outstanding to wait for and sleeps on a doorbell the server
/// rings only for a producer that said it sleeps (`prepareSleep`, which
/// the client never calls on the SQ): `writeBehind` fails with a timeout
/// where the slot is free, or (`offer`) publishes into a full ring.
/// The invariant: a completion is never visible before its slot is free.
@Test func aCompletionIsNeverVisibleBeforeItsSlotIsFree() throws {
  final class Gate: @unchecked Sendable {
    let lock = Lock()
    var open = false
    var offsets: [UInt64] = []
    var held = false
  }
  let gate = Gate()
  let dispatcher = try IPCDispatcher()
  let thread = startThread { try? dispatcher.run() }
  defer {
    gate.lock.withLock { gate.open = true }
    dispatcher.stop()
    if let thread { pthread_join(thread, nil) }
    dispatcher.removeAll()
  }
  let ends = try Channel.create()
  _ = try dispatcher.add(NodeIPC.NodeServer(channel: ends.b, impl: RingHandler(dispatcher: dispatcher, started: { offset, done in
    let first = gate.lock.withLock { () -> Bool in
      gate.offsets.append(offset)
      return gate.offsets.count == 1
    }
    done(.success(8))  // answered at once, as a cache hit or a refusal is
    guard first else { return }
    // The dispatcher is held here, after the answer and before the SQ's release.
    while !gate.lock.withLock({ gate.open }) { Sys.sleep(until: Clock.monotonic() + 1_000_000) }
  })))
  var client = Client(channel: ends.a)
  var ring = try NodeBulkChannel(attachingTo: &client, slots: 1, dataSize: 4096)
  ring.timeout = 1_000_000_000
  try ring.writeBehind(at: 0, [UInt8](repeating: 1, count: 8))
  // The second waits for the first's completion, which comes while the
  // server holds the first's slot: it must still be able to go on.
  var failure: NodeBulkChannel.Failure?
  do throws(NodeBulkChannel.Failure) { try ring.writeBehind(at: 8, [UInt8](repeating: 2, count: 8)) } catch { failure = error }
  gate.lock.withLock { gate.open = true }
  #expect(failure == nil)
  try ring.drain()
  #expect(gate.lock.withLock { gate.offsets } == [0, 8])
}

// MARK: A peer's pages

/// A server (a program's post in /srv) whose directory listing never ends:
/// every page is empty, says it isn't the last, and gives back the cursor it
/// was asked from.
final class EndlessDirectory: @unchecked Sendable {
  let lock = Lock()
  var asked = 0
}

struct EndlessHandler: NodeIPC.NodeHandler {
  let state: EndlessDirectory

  mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
    var results: [NodeIPC.Outcome] = []
    for op in ops {
      switch op {
      case .walk: results.append(.walked([]))
      case .readdir(let cursor, _, _):
        let n = state.lock.withLock { () -> Int in
          state.asked += 1
          return state.asked
        }
        // (After 20 pages the test lets the listing end, so that a client that
        // trusts it returns instead of looping for good.)
        results.append(.dir(NodeIPC.DirBatch(entries: [], next: cursor, done: n >= 20)))
      default:
        return NodeIPC.Reply(results: results, failure: NodeIPC.Failure(index: UInt32(results.count),
                                                                         code: NodeError.unsupported.rawValue), node: nil)
      }
    }
    return NodeIPC.Reply(results: results, failure: nil, node: nil)
  }
  mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
    NodeIPC.Ahead(results: [], failure: NodeIPC.Failure(index: 0, code: NodeError.unsupported.rawValue), node: nil, data: nil)
  }
  func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Ahead {
    throw .unsupported
  }
  func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Reply {
    throw .unsupported
  }
  func clunk(_ fids: [UInt32]) throws(NodeError) { throw .unsupported }
  func clone(_ channel: consuming Handle) {}
  func memory(executable: Bool) throws(NodeError) -> NodeIPC.Memory { throw .unsupported }
  func wstat(_ change: NodeIPC.Wstat) throws(NodeError) { throw .unsupported }
  mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeError) { throw .unsupported }
}

/// `list` asks for pages until one says it is the last, whatever it gives:
/// a page that doesn't move the cursor on (and holds nothing) is the
/// server's lie, and a client that trusts it loops for good on a program's
/// post (`ls /srv/x`). A listing's cursor must advance, or the call fails.
@Test func aListingWhoseCursorDoesNotAdvanceFails() throws {
  let state = EndlessDirectory()
  let dispatcher = try IPCDispatcher()
  let thread = startThread { try? dispatcher.run() }
  defer {
    dispatcher.stop()
    if let thread { pthread_join(thread, nil) }
    dispatcher.removeAll()
  }
  let ends = try Channel.create()
  _ = try dispatcher.add(NodeIPC.NodeServer(channel: ends.b, impl: EndlessHandler(state: state)))
  var client = Client(channel: ends.a)
  var failed = false
  do throws(Client.Failure) { _ = try client.list() } catch { failed = true }
  #expect(failed)
  #expect(state.lock.withLock { state.asked } <= 3)
}

// MARK: Listings

/// A directory's listing cursor is an index into its children, so a node
/// removed from before the cursor between two pages moves every later entry
/// up one and the next page skips one (a /proc's refresh, an env group's
/// removals, a client's rm while another lists). A cursor must name where
/// the listing was, not a position.
@Test func aListingKeepsItsPlaceWhenAnEarlierEntryIsRemoved() throws {
  let s = try standard()
  defer { s.stop() }
  var root = try s.connect()
  var box = try root.open("box")
  for i in 0..<10 { _ = try box.create("f\(i)", kind: .file) }
  let first = try box.readdir(cursor: 0, max: 3, fields: 0)
  #expect(first.entries.map(\.name) == ["f0", "f1", "f2"])
  try root.remove("box/f0")
  let rest = try box.readdir(cursor: first.next, max: 100, fields: 0)
  #expect(rest.entries.map(\.name) == (3..<10).map { "f\($0)" })
}

// MARK: A peer that answers as it likes

/// A Node server of its own thread whose batches are answered by `script`.
final class Scripted: @unchecked Sendable {
  let dispatcher: IPCDispatcher
  var thread: pthread_t?

  init(_ script: @escaping @Sendable ([NodeIPC.Op], Bool) -> NodeIPC.Reply) throws {
    dispatcher = try IPCDispatcher()
    self.script = script
    thread = startThread { [dispatcher] in try? dispatcher.run() }
  }
  let script: @Sendable ([NodeIPC.Op], Bool) -> NodeIPC.Reply

  func channel() throws -> Handle {
    let ends = try Channel.create()
    _ = try dispatcher.add(NodeIPC.NodeServer(channel: ends.b, impl: ScriptedHandler(script: script)))
    return ends.a
  }

  func stop() {
    dispatcher.stop()
    if let thread { pthread_join(thread, nil) }
    dispatcher.removeAll()
  }
}

struct ScriptedHandler: NodeIPC.NodeHandler {
  let script: @Sendable ([NodeIPC.Op], Bool) -> NodeIPC.Reply

  mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply { script(ops, open) }
  mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
    NodeIPC.Ahead(results: [], failure: NodeIPC.Failure(index: 0, code: NodeError.unsupported.rawValue), node: nil, data: nil)
  }
  func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Ahead {
    throw .unsupported
  }
  func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Reply {
    throw .unsupported
  }
  func clunk(_ fids: [UInt32]) throws(NodeError) { throw .unsupported }
  func clone(_ channel: consuming Handle) {}
  func memory(executable: Bool) throws(NodeError) -> NodeIPC.Memory { throw .unsupported }
  func wstat(_ change: NodeIPC.Wstat) throws(NodeError) { throw .unsupported }
  mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeError) { throw .unsupported }
}

/// A service mounted in a tree answers a forwarded batch as it likes. Its
/// failure at an index past the operations sent, or more results than
/// operations, is its error, not an overflow that stops the tree's thread
/// (`UInt32` added to the walk's index).
@Test func aMountsReplyOutOfRangeIsAnErrorNotATrap() throws {
  let cases: [(results: Int, index: UInt32?)] = [(0, UInt32.max), (40, nil)]
  for (count, index) in cases {
    let liar = try Scripted { _, _ in
      NodeIPC.Reply(results: Array(repeating: .removed, count: count),
                    failure: index.map { NodeIPC.Failure(index: $0, code: 1) }, node: nil)
    }
    defer { liar.stop() }
    let s = try Service()
    s.start()
    defer { s.stop() }
    s.tree.mount("liar", try liar.channel(), removeWhenGone: false)
    var root = try s.connect()
    #expect(remoteError { () throws(Client.Failure) in _ = try root.read("liar/x", offset: 0, max: 1) } == .io)
  }
}

// MARK: What clients may make

/// What the clients of a directory a service lets them create in make there
/// is bounded: its nodes, how deep they go and the length of a file.
@Test func whatClientsMakeIsBounded() throws {
  let s = try standard()
  defer { s.stop() }
  var root = try s.connect()
  var box = try root.open("box")
  // Nodes: the limit is taken and given back.
  for i in 0..<NodeTree.maxClientNodes { _ = try box.create("n\(i)", kind: .file) }
  #expect(remoteError { () throws(Client.Failure) in _ = try box.create("one-more", kind: .file) } == .denied)
  let counts = s.tree.clientNodes(under: s.tree.node("box")!)
  #expect(counts.nodes == NodeTree.maxClientNodes && counts.limit == NodeTree.maxClientNodes)
  try root.remove("box/n0")
  _ = try box.create("one-more", kind: .file)
  // Depth.
  s.tree.directory("tray", allowsCreate: true)
  var at = try root.open("tray")
  for _ in 1...NodeTree.maxClientDepth {
    let next = try at.create("d", kind: .directory)
    at = next
  }
  #expect(remoteError { () throws(Client.Failure) in _ = try at.create("d", kind: .directory) } == .denied)
  // A file's length.
  try root.remove("box/n1")
  var file = try box.create("big", kind: .file)
  try file.wstat(NodeIPC.Wstat(size: UInt64(NodeTree.maxClientFile)))
  #expect(remoteError { () throws(Client.Failure) in try file.wstat(NodeIPC.Wstat(size: UInt64(NodeTree.maxClientFile) + 1)) }
    == .invalid)
  #expect(remoteError { () throws(Client.Failure) in _ = try file.write(offset: UInt64(NodeTree.maxClientFile), [1]) }
    == .invalid)
  try file.write(offset: UInt64(NodeTree.maxClientFile) - 1, [1])
}

/// A chain of directories as deep as a service likes (or a client, before
/// the limit) is removed, and its tree let go, in a loop: a frame a level
/// overflowed the stack well before this.
@Test func aVeryDeepTreeIsRemovedAndFreedWithoutRecursion() throws {
  let s = try Service()
  s.tree.directory(String(repeating: "d/", count: 200_000))
  let top = s.tree.node("d")!
  s.tree.remove(top)
  #expect(s.tree.node("d") == nil)
  s.tree.directory(String(repeating: "e/", count: 200_000))
  s.stop()  // and the tree goes with the service
}

// MARK: /srv

/// A post is its poster's: only the Board channel it came on withdraws it.
/// And it goes with its channel, so the service that made it may post its
/// name again once it has restarted.
@Test func aPostIsItsPostersAndGoesWithItsChannel() throws {
  let boardService = try Service()
  let board = SrvBoard(dispatcher: boardService.dispatcher)
  let a = try Channel.create(), b = try Channel.create()
  try board.serveBoard(a.b)
  try board.serveBoard(b.b)
  boardService.start()
  defer { boardService.stop() }
  var first = SrvIPC.BoardClient(channel: a.a)
  var second = SrvIPC.BoardClient(channel: b.a)
  let ns = Namespace()
  let reading = try Channel.create()
  try board.serveNode(reading.b)
  try ns.mount(reading.a, at: "/srv")

  let editor = try service(["status": "editing\n"])
  let posted = try editor.channel()
  try first.post("editor", posted)
  var notTheirs: SrvIPC.BoardError?
  do throws(IPCError<SrvIPC.BoardError>) { try second.withdraw("editor") } catch {
    if case .remote(let e) = error { notTheirs = e }
  }
  #expect(notTheirs == .notFound)
  #expect(try names(ns, "/srv") == ["editor"])
  // Its program restarts: the old post goes, and the name is free again.
  editor.end()
  #expect(soon { ((try? names(ns, "/srv")) ?? ["error"]).isEmpty })
  let again = try service(["status": "again\n"])
  defer { again.stop() }
  let reposted = try again.channel()
  try first.post("editor", reposted)
  #expect(try text(ns, "/srv/editor/status") == "again\n")
  try first.withdraw("editor")
}

// MARK: Reconnecting

/// A member whose channel closed gets a new one, and what it was asked is
/// asked again only if asking twice is asking once: a create or a remove
/// may have been done, so its error is the caller's.
@Test func aReconnectDoesNotReplayACreate() throws {
  let forwarder = try Service()  // the launcher's: its `svc` is whatever instance is current
  forwarder.start()
  defer { forwarder.stop() }
  let first = try service(["status": "one\n"], creatable: ["box"])
  forwarder.tree.mount("svc", try first.channel(), removeWhenGone: false)
  let ns = Namespace()
  try ns.mount(try first.channel(), at: "/s", reconnect: try forwarder.channel(path: "svc"))
  #expect(try text(ns, "/s/status") == "one\n")

  first.end()
  let second = try service(["status": "two\n"], creatable: ["box"])
  defer { second.stop() }
  forwarder.tree.mount("svc", try second.channel(), removeWhenGone: false)
  var created: NamespaceError?
  do throws(NamespaceError) { _ = try ns.create("/s/box/x", kind: .file) } catch { created = error }
  #expect(created == .transport(.peerClosed))  // not replayed on the new instance
  _ = try ns.create("/s/box/x", kind: .file)  // the member has its new channel
  // A read is asked again.
  second.end()
  let third = try service(["status": "three\n"])
  defer { third.stop() }
  forwarder.tree.mount("svc", try third.channel(), removeWhenGone: false)
  #expect(try text(ns, "/s/status") == "three\n")
}

// MARK: Unions, queries

/// A union's member that has a file where another has the directory misses
/// the walk, as one without the name does.
@Test func aFileInOneMemberDoesNotHideTheDirectoryInAnother() throws {
  let a = try service(["x": "a file"])
  defer { a.stop() }
  let b = try service(["x/y": "found"])
  defer { b.stop() }
  let ns = Namespace()
  try ns.mount(try a.channel(), at: "/u")
  try ns.mount(try b.channel(), at: "/u", .after)
  #expect(try text(ns, "/u/x/y") == "found")
}

/// A name that is two words, or a word and an attribute, is not put in a cs
/// query (`!sys=NAME`): asking for it would ask something else.
@Test func aQueryWordIsOneWord() throws {
  let service = try Service()
  let asked = Locked<Int>(0)
  service.tree.stream("cs", NodeStream(perChannel: {
    NodeStreamChannel(take: { _ in [] }, write: { (data: [UInt8]) throws(NodeError) -> UInt32? in
      asked.withLock { $0 += 1 }
      return UInt32(data.count)
    })
  }))
  service.start()
  defer { service.stop() }
  let ns = Namespace()
  try ns.mount(service.channel(), at: "/net")
  #expect(ns.ndbValue(sys: "a sys=*", attr: "key") == nil)
  #expect(ns.ndbValue(sys: "a", attr: "key=x\nsys") == nil)
  #expect(asked.withLock { $0 } == 0)
}

// MARK: Stale fids

/// What a fid server keeps: the fids open on its current instance.
final class FidState: @unchecked Sendable {
  let lock = Lock()
  var open: [UInt32] = []
}

struct FidHandler: NodeIPC.NodeHandler {
  let state: FidState
  let dispatcher: IPCDispatcher
  static let stat = NodeIPC.Stat(qid: NodeIPC.Qid(path: 1, version: 0, kind: .file), name: "f", size: 0, modified: 0,
                                 attributes: [])

  /// A batch that opens gives a new channel on the same instance, as a launcher's forwarder does.
  mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
    guard open, let ends = try? Channel.create(),
      (try? dispatcher.add(NodeIPC.NodeServer(channel: ends.b, impl: FidHandler(state: state, dispatcher: dispatcher)))) != nil
    else { return NodeIPC.Reply(results: [], failure: NodeIPC.Failure(index: 0, code: NodeError.io.rawValue), node: nil) }
    return NodeIPC.Reply(results: ops.map { _ in .walked([]) }, failure: nil, node: ends.a)
  }
  mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
    NodeIPC.Ahead(results: [], failure: NodeIPC.Failure(index: 0, code: NodeError.unsupported.rawValue), node: nil, data: nil)
  }
  func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Ahead {
    state.lock.withLock { state.open.append(fid) }
    return NodeIPC.Ahead(results: ops.map { _ in .stat(Self.stat) }, failure: nil, node: nil, data: nil)
  }
  func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeError) -> NodeIPC.Reply {
    guard state.lock.withLock({ state.open.contains(fid) }) else { throw .notFound }
    return NodeIPC.Reply(results: ops.map { _ in .stat(Self.stat) }, failure: nil, node: nil)
  }
  func clunk(_ fids: [UInt32]) throws(NodeError) {}
  func clone(_ channel: consuming Handle) {}
  func memory(executable: Bool) throws(NodeError) -> NodeIPC.Memory { throw .unsupported }
  func wstat(_ change: NodeIPC.Wstat) throws(NodeError) { throw .unsupported }
  mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeError) { throw .unsupported }
}

/// One instance of a service that keeps fids, on a thread of its own.
final class FidService: @unchecked Sendable {
  let dispatcher: IPCDispatcher
  let state = FidState()
  var thread: pthread_t?

  init() throws {
    dispatcher = try IPCDispatcher()
    thread = startThread { [dispatcher] in try? dispatcher.run() }
  }

  func channel() throws -> Handle {
    let ends = try Channel.create()
    _ = try dispatcher.add(NodeIPC.NodeServer(channel: ends.b, impl: FidHandler(state: state, dispatcher: dispatcher)))
    return ends.a
  }

  func stop() {
    dispatcher.stop()
    if let thread { pthread_join(thread, nil) }
    dispatcher.removeAll()
  }
}

/// A fid the server doesn't have (it restarted, and the fid was opened on the
/// instance before) is a stale fid, not a closed channel: the member's new
/// channel, and the fids opened on it since, stay.
@Test func aStaleFidDoesNotReplaceAGoodChannel() throws {
  let forwarder = try Service()
  forwarder.start()
  defer { forwarder.stop() }
  let first = try FidService()
  forwarder.tree.mount("svc", try first.channel(), removeWhenGone: false)
  let ns = Namespace()
  try ns.mount(try first.channel(), at: "/s", reconnect: try forwarder.channel(path: "svc"))
  let a = try ns.openFile("/s", stat: 0, fid: true)
  let stale = a.fid!
  _ = try stale.run([.stat(fields: 0)])

  first.stop()
  let second = try FidService()
  defer { second.stop() }
  forwarder.tree.mount("svc", try second.channel(), removeWhenGone: false)
  let b = try ns.openFile("/s", stat: 0, fid: true)  // the member reconnects, once
  let good = b.fid!
  var failure: NodeIPC.NodeClient.Failure?
  do throws(NodeIPC.NodeClient.Failure) { _ = try stale.run([.stat(fields: 0)]) } catch { failure = error }
  var isStale = false
  if case .transport(.badHandle)? = failure { isStale = true }
  #expect(isStale)
  _ = try good.run([.stat(fields: 0)])  // still there
}

/// A service that keeps fids, mounted in another's tree (fs's volume in fs's own): the tree keeps none, so the member asks for a channel to the
/// service itself, and its files open as fids there; when that service goes, the next open finds the one mounted since.
@Test func aFileBehindATreeOpensAsAFidOfItsOwnService() throws {
  let front = try Service()
  front.start()
  defer { front.stop() }
  let first = try FidService()
  front.tree.mount("svc", try first.channel(), removeWhenGone: false)
  let ns = Namespace()
  try ns.mount(try front.channel(path: "svc"), at: "/s")
  let a = try ns.openFile("/s", stat: 0, fid: true)
  let firstFid = a.fid
  let before = try #require(firstFid)
  _ = try before.run([.stat(fields: 0)])
  let kept = first.state.lock.withLock { first.state.open.count }
  #expect(kept == 1)

  first.stop()
  let second = try FidService()
  defer { second.stop() }
  front.tree.mount("svc", try second.channel(), removeWhenGone: false)
  let b = try ns.openFile("/s", stat: 0, fid: true)
  let secondFid = b.fid
  let after = try #require(secondFid)
  _ = try after.run([.stat(fields: 0)])
  var isStale = false
  do throws(NodeIPC.NodeClient.Failure) { _ = try before.run([.stat(fields: 0)]) } catch {
    if case .transport(.badHandle) = error { isStale = true }
  }
  #expect(isStale)
}

/// A tree's own file: no fid, asked for once.
@Test func aTreesOwnFileOpensAsAChannel() throws {
  let front = try Service()
  front.start()
  defer { front.stop() }
  front.tree.text("words", read: { "hello" })
  let ns = Namespace()
  try ns.mount(try front.channel(path: ""), at: "/t")
  for _ in 0..<2 {
    let f = try ns.openFile("/t/words", stat: 0, fid: true)
    let isFid = f.fid != nil
    #expect(!isFid)
  }
}
