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
