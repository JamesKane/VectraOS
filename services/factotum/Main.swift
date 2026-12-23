// SPDX-License-Identifier: BSD-3-Clause

// bin/factotum (D75): every key, and the authentication protocols run
// for the services that use it, which get results and never a key
// (factotum(4)). Its manifest says `export per-client`: the launcher
// alone reaches its own tree, whose `clients` node opens a tree for each
// service that uses it, scoped by that service's `grant factotum` lines.
// It asks the user on Radharc's trusted prompt (D111), `/svc/windows/
// prompt`, where the image has one (its manifest's `use windows
// optional`): a question a thread, which writes it, waits for the
// answer and gives it to the session. Without it, nothing asks the user,
// and a session that would ask is refused (D75). Keys it makes
// (noise-ik's, ed25519's) come from the kernel's CPRNG and last one boot,
// but for the node's own noise-ik key, its identity (D152): made on first
// boot and kept on the node's volume, lib/factotum/node, loaded from
// there on every boot after (unless the image's keys hold one).

import Factotum
import IPC
import NdbFile
import Node
import Sys

func random(_ n: Int) -> [UInt8] {
  do throws(Status) { return try CPRNG.draw(count: n) } catch { Process.fail("no random bytes") }
}

/// A SCRAM nonce: 24 characters from the CPRNG, none a comma.
func nonce() -> String {
  let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
  return String(decoding: random(24).map { alphabet[Int($0 & 63)] }, as: UTF8.self)
}

/// The image's keys, /lib/factotum/keys: a ctl line each, `#` lines and
/// blank ones skipped. A line refused is said, by its number only (it may
/// hold a secret), and the rest still load.
func loadKeys(_ ns: Namespace, into state: FactotumState) {
  var file: NodeIPC.NodeClient
  do throws(NamespaceError) { file = try ns.open("/lib/factotum/keys") } catch { Process.fail("no /lib/factotum/keys") }
  let text: String
  do throws(NodeIPC.NodeClient.Failure) { text = try file.readText() } catch { Process.fail("can't read /lib/factotum/keys") }
  var loaded = 0
  for (i, line) in text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false).enumerated() {
    guard let first = line.first(where: { $0 != 0x20 && $0 != 0x09 }), first != UInt8(ascii: "#") else { continue }
    do throws(KeyError) {
      _ = try state.control(String(decoding: line, as: UTF8.self))
      loaded += 1
    } catch {
      print("factotum: /lib/factotum/keys:\(i + 1): refused")
    }
  }
  if loaded > 0 { print("factotum: \(loaded) key\(loaded == 1 ? "" : "s") from /lib/factotum/keys") }
}

/// The node's noise-ik and mcr keys, kept on its volume (/var/data, its
/// manifest's optional mount of fs's): loaded from lib/factotum/node, or
/// made and added there. The image's keys come first (a test image pins
/// a noise-ik one); with no volume the keys made last one boot.
func nodeKey(_ ns: Namespace, into state: FactotumState) {
  let dir = "/var/data/lib/factotum", path = dir + "/node"
  var kept = ""
  if var f = try? ns.open(path), let text = try? f.readText() {
    kept = text
    for line in text.utf8.split(separator: 0x0A) {
      _ = try? state.control(String(decoding: line, as: UTF8.self))
    }
  }
  let made = state.makeNodeKeys()
  guard !made.isEmpty else { return }
  guard (try? ns.open("/var/data")) != nil else {
    return print("factotum: no volume: the node's keys last this boot")
  }
  if !kept.isEmpty, kept.utf8.last != 0x0A { kept += "\n" }
  let line = kept + made.joined(separator: "\n")
  for d in ["/var/data/lib", dir] where (try? ns.open(d)) == nil {
    _ = try? ns.create(d, kind: .directory)
  }
  do throws(NamespaceError) {
    // The file only grows: what was kept, then the keys made.
    var f: NodeIPC.NodeClient
    if let opened = try? ns.open(path) { f = opened } else { f = try ns.create(path, kind: .file) }
    do throws(NodeIPC.NodeClient.Failure) { _ = try f.write(offset: 0, Array((line + "\n").utf8)) } catch {
      throw NamespaceError(error)
    }
    print("factotum: made the node's \(made.count == 2 ? "keys" : "key"), kept on its volume")
  } catch {
    print("factotum: can't keep the node's keys: \(error.text)")
  }
}

/// The questions being asked on the prompt, by their sessions' ids.
final class Asking: @unchecked Sendable {
  let lock = Lock()
  var ids: [UInt64] = []

  /// Whether `id` is new: then it is being asked.
  func start(_ id: UInt64) -> Bool {
    lock.withLock {
      guard !ids.contains(id) else { return false }
      ids.append(id)
      return true
    }
  }

  func done(_ id: UInt64) { lock.withLock { ids.removeAll { $0 == id } } }
}

/// The prompt's reply, rc words (`once user='j k' !password=...`).
func pairs(_ reply: [UInt8]) -> [NdbPair] {
  rcPairs(reply) ?? []
}

/// The value of `name=` among `pairs`.
func value(_ name: String, in pairs: [NdbPair]) -> String? {
  pairs.first { $0.attr.utf8.elementsEqual(name.utf8) }?.value
}

/// A key's or pattern's terms (rc-quoted, as factotum writes them) as the
/// prompt's words: `name=value`, or `name?` for one to type, each quoted as rc does.
func attributes(_ text: String, secrets: Bool) -> String {
  guard let pattern = try? KeyPattern(text) else { return "" }
  var out = ""
  for t in pattern.terms {
    if let v = t.value {
      out += " " + rcPair(t.name, v)
    } else if secrets {
      out += " " + rcQuoted(t.name + "?")
    }
  }
  return out
}

/// Asks `question` on the prompt and gives the session its answer: no, if
/// there is no prompt or it says deny. It is done asking first, as the
/// answer may lead the session to ask again.
func ask(_ ns: Namespace, _ id: UInt64, _ question: Question, _ state: FactotumState, _ asking: Asking) {
  var entry: String
  switch question {
  case .confirm(let app, let key):
    // What the key is, its secrets (shown as `!name?`) left out.
    entry = "ask=confirm " + rcPair("app", app) + attributes(key, secrets: false)
  case .key(let app, let pattern):
    entry = "ask=key " + rcPair("app", app) + attributes(pattern, secrets: true)
    if (try? KeyPattern(pattern))?.terms.contains(where: { $0.name.utf8.elementsEqual("user".utf8) }) != true {
      entry += " user?"
    }
    entry += " !password?"
  }
  var reply: [NdbPair] = []
  if var prompt = try? ns.open("/svc/windows/prompt"), (try? prompt.writeText(entry + "\n")) != nil,
    let bytes = try? prompt.read(offset: 0, max: 4096)
  {
    reply = pairs(bytes)
  }
  let yes = reply.first.map { $0.attr.utf8.elementsEqual("once".utf8) && $0.value.isEmpty } ?? false
  asking.done(id)
  switch question {
  case .confirm: state.answer(id, confirm: yes)
  case .key:
    if yes, let password = value("!password", in: reply) {
      state.answer(id, user: value("user", in: reply), password: password)
    } else {
      state.answer(id, user: nil, password: nil)
    }
  }
}

/// The lock screen's half that is factotum's (D118), for its status.
final class Unlocking: @unchecked Sendable {
  let lock = Lock()
  var following = false
  var unlocks = 0
  var wrong = 0
  var status: String {
    lock.withLock { "lock \(following ? "following" : "none") unlocks \(unlocks) wrong \(wrong)\n" }
  }
}

/// Radharc's `lock` (its manifest's `grant windows lock`), while there
/// is a login key: says it is ready to unlock, and each time the screen
/// is locked asks for the password on the prompt until it is the login
/// key's, then unlocks. Radharc restarted, it opens `lock` again.
func followLock(_ ns: Namespace, _ state: FactotumState, _ u: Unlocking) {
  guard let user = state.loginUser else { return }
  var misses = 0
  while misses < 120 {
    guard var lock = try? ns.open("/svc/windows/lock"), (try? lock.writeText("ready user=\(user)\n")) != nil else {
      misses += 1
      sleep(until: Clock.monotonic() + 500_000_000)
      continue
    }
    misses = 0
    u.lock.withLock { u.following = true }
    while let bytes = try? lock.read(offset: 0, max: 64), !bytes.isEmpty {
      guard bytes.starts(with: "locked".utf8) else { continue }
      var again = false
      while true {
        let entry = "ask=unlock " + rcPair("user", user) + (again ? " again" : "") + " !password?\n"
        guard var prompt = try? ns.open("/svc/windows/prompt"), (try? prompt.writeText(entry)) != nil,
          let reply = try? prompt.read(offset: 0, max: 4096)
        else { break }
        let password = value("!password", in: pairs(reply)) ?? ""
        if state.checkLogin(password) {
          if (try? lock.writeText("unlock\n")) != nil { u.lock.withLock { u.unlocks += 1 } }
          break
        }
        u.lock.withLock { u.wrong += 1 }
        again = true
      }
    }
    u.lock.withLock { u.following = false }
  }
}

@main struct FactotumProgram {
  static func main() {
    let start = Startup.current
    guard start.args.count == 1 else { Process.fail("usage: factotum") }
    let dispatcher: IPCDispatcher
    do throws(Status) { dispatcher = try IPCDispatcher() } catch { Process.fail("can't make a dispatcher") }
    let state = FactotumState(dispatcher: dispatcher, nonce: nonce, random: random)
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    // Each question new, asked on a thread of its own; with no prompt, or
    // no thread, answered no.
    let asking = Asking()
    state.onQuestions = {
      for q in state.questions where asking.start(q.id) {
        let (id, question) = q
        do throws(Status) {
          _ = try Thread.spawn { ask(ns, id, question, state, asking) }
        } catch {
          asking.done(id)
          switch question {
          case .confirm: state.answer(id, confirm: false)
          case .key: state.answer(id, user: nil, password: nil)
          }
        }
      }
    }
    loadKeys(ns, into: state)
    nodeKey(ns, into: state)
    let unlocking = Unlocking()
    _ = try? Thread.spawn { followLock(ns, state, unlocking) }
    let tree = NodeTree(dispatcher: dispatcher)
    tree.service("clients") { (channel: consuming Handle) throws(Status) in try state.serveClients(channel) }
    tree.text("status", read: {
      "keys \(state.listing.utf8.split(separator: 0x0A).count)\nlogin \(state.loginUser ?? "none")\n" + unlocking.status
    })
    do throws(Status) {
      guard let export = start.export() else { Process.fail("no export (its manifest's `export per-client`)") }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: status \(error.rawValue)")
    }
  }
}
