// SPDX-License-Identifier: BSD-3-Clause

// lock-test (boot-lock): the lock screen (D118). factotum, with the
// image's login key, says it can unlock; `lock` locks, a wrong password
// typed on the lock is asked again, the right one unlocks. Control-Alt-
// Delete locks, and while locked empties what was typed. No input for
// Settings' `Lock:Minutes` locks. Radharc killed while locked comes back
// locked, and factotum unlocks it again. fs(4) ended, its encrypted volume is
// locked again: Radharc asks for the passphrase, a wrong one again, and the lock
// screen kept on the volume follows it; unlocked by another, it asks no more. Then a pass key's session, whose
// password factotum gives only once the user says so on the prompt, and
// another's, denied there, which gets nothing.

import Factotum
import IPC
import Node
import Radharc
import Settings
import Sys

/// The lines of `path`, as bytes.
func lines(_ ns: Namespace, _ path: String) -> [[UInt8]] {
  guard var f = try? ns.open(path), let b = try? f.readAll() else { return [] }
  return b.split(separator: 0x0A).map(Array.init)
}

/// The numbers on `path`'s line beginning `word `.
func numbers(_ ns: Namespace, _ path: String, _ word: String) -> [Int] {
  let prefix = Array((word + " ").utf8)
  guard let l = lines(ns, path).first(where: { $0.starts(with: prefix) }) else { return [] }
  return l.split(separator: 0x20).compactMap { w -> Int? in
    guard !w.isEmpty, w.count <= 9, w.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
    return w.reduce(0) { $0 * 10 + Int($1) - 0x30 }
  }
}

/// Radharc's `lock` line has `word`.
func lockSays(_ ns: Namespace, _ word: String) -> Bool {
  let prefix = Array("lock ".utf8), w = Array(word.utf8)
  guard let l = lines(ns, "/svc/windows/status").first(where: { $0.starts(with: prefix) }) else { return false }
  return l.split(separator: 0x20).contains { $0.elementsEqual(w) }
}

/// The lock's counts: ready, locks, unlocks, attentions.
func counts(_ ns: Namespace) -> [Int] { numbers(ns, "/svc/windows/status", "lock") }

/// Questions asked on the prompt, ever.
func asked(_ ns: Namespace) -> Int {
  let n = numbers(ns, "/svc/windows/status", "prompts")
  return n.count >= 2 ? n[1] : -1
}

func ctl(_ ns: Namespace, _ text: String) -> Bool {
  guard var f = try? ns.open("/svc/windows/ctl") else { return false }
  return (try? f.writeText(text)) != nil
}

/// Types `text` (lower case letters and digits) and return, once the
/// question has been up long enough to take return.
func type(_ text: String) {
  sleep(until: Clock.monotonic() + 700_000_000)
  var keys = "qemu: sendkey"
  for c in text.unicodeScalars { keys += " \(c)" }
  print(keys + " ret")
}

/// Types the volume's passphrase, `right` or not.
func typePassphrase(right: Bool) {
  sleep(until: Clock.monotonic() + 700_000_000)
  print(right ? "qemu: sendkey o p e n spc s e s a m e ret" : "qemu: sendkey n o p e ret")
}

/// Radharc's `volume` line is `word`.
func volumeSays(_ ns: Namespace, _ word: String) -> Bool {
  lines(ns, "/svc/windows/status").contains { $0.elementsEqual(("volume " + word).utf8) }
}

/// Ends fs, whose next instance finds its volume locked.
func lockVolume(_ ns: Namespace) {
  let before = asked(ns)
  if var l = try? ns.open("/svc/launcher/ctl") { _ = try? l.writeText("kill fs\n") }
  check(within(30) { volumeSays(ns, "locked") && asked(ns) > before } && lockSays(ns, "locked"),
        "fs started again, its volume is locked and the screen with it, and the passphrase is asked for")
}

/// `Lock:Locked` is `locked` on the volume, and on its disk: fs is ended next.
func volumeKeeps(_ ns: Namespace, locked: Bool) {
  let said = within(10) {
    Settings.read("Lock", ns).contains { s in
      if case .bool(let v) = s.value { return v == locked && s.name.utf8.elementsEqual("Lock:Locked".utf8) }
      return false
    }
  }
  if var c = try? ns.open("/svc/fs/ctl") { _ = try? c.writeText("sync\n") }
  check(said && within(15) { lines(ns, "/svc/fs/status").contains { $0.starts(with: "sync done".utf8) } },
        locked ? "the volume says the screen is locked" : "the volume says it is unlocked")
}

func encryptedVolume(_ ns: Namespace) {
  // The user's lock first, kept on the volume.
  check(ctl(ns, "lock") && within(10) { lockSays(ns, "locked") }, "the screen is locked, by the user")
  volumeKeeps(ns, locked: true)
  lockVolume(ns)
  let a = asked(ns)
  typePassphrase(right: false)
  check(within(30) { asked(ns) >= a + 2 } && volumeSays(ns, "locked"), "a wrong passphrase is asked again")
  typePassphrase(right: true)
  check(within(30) { volumeSays(ns, "open") }, "the right one opens the volume")
  check(lockSays(ns, "locked"), "the lock screen it kept follows")
  type("hunter2")
  check(within(15) { lockSays(ns, "unlocked") }, "which the password unlocks")
  volumeKeeps(ns, locked: false)
  // Someone else unlocks it: the question goes, and the screen, which no one locked, is there again.
  lockVolume(ns)
  if var c = try? ns.open("/svc/fs/ctl") { check((try? c.writeText("unlock open sesame")) != nil, "another unlocks the volume") }
  check(within(30) { volumeSays(ns, "open") && lockSays(ns, "unlocked") }, "the question goes, and the desk is back")
  check(numbers(ns, "/svc/windows/status", "prompts").first == 0, "with no question left")
}

/// Locked, the unlock question up (a new one after `before` were asked).
func questionUp(_ ns: Namespace, after before: Int) -> Bool {
  within(15) { asked(ns) > before && numbers(ns, "/svc/windows/status", "prompts").first == 1 }
}

/// Whether `text` holds `part` (bytes: Embedded Swift's String has no search).
func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where t[i] == p[0] && t[i..<(i + p.count)].elementsEqual(p) { return true }
  return false
}

/// Super-Space, and the question that waits has the keys.
func goToQuestion(_ ns: Namespace) -> Bool {
  func isNow(_ word: String) -> Bool { within(15) { holds(ns.readText("/svc/windows/status") ?? "", " \(word)\nclip ") } }
  guard isNow("waiting") else { return false }
  print("qemu: sendkey meta_l-spc")
  return isNow("active")
}

/// A pass session as a client of factotum: it asks on the trusted prompt before it says the password.
func passSession(_ ns: Namespace) {
  if var keys = try? ns.open("/svc/factotum/ctl") {
    check((try? keys.writeText("key proto=pass server=desktop user=jk !password=secret")) != nil, "factotum takes a key")
  } else {
    check(false, "factotum takes a key")
  }
  var screen: RadharcIPC.ScreenInfo?
  if let ch = try? ns.connect("/svc/windows/compositor") {
    var c = RadharcIPC.CompositorClient(channel: ch)
    screen = try? c.screen()
  }
  guard let screen, let auth = try? ns.connect("/svc/factotum/auth"), let ends = try? Channel.create() else {
    return check(false, "a session of factotum's")
  }
  var f = AuthIPC.FactotumClient(channel: auth)
  let before = asked(ns)
  check((try? f.startSession(pattern: "proto=pass server=desktop", role: .client, session: ends.b)) != nil, "a pass session starts")
  var s = AuthIPC.AuthSessionClient(channel: ends.a)
  check((try? s.next())?.kind == .needConfirm && questionUp(ns, after: before), "it asks the prompt, through factotum")
  let entry = Array("ask=confirm app=lock-test proto=pass server=desktop user=jk\n".utf8)
  let at = numbers(ns, "/svc/windows/status", "pointer")
  guard let q = try? PromptQuestion(parsing: entry, id: 0, asker: "factotum"), at.count == 2,
    let once = PromptLayout(q, screenWidth: Int(screen.width), screenHeight: Int(screen.height)).buttons.first
  else { return check(false, "the question's layout") }
  check(goToQuestion(ns), "Super-Space goes to it")
  sleep(until: Clock.monotonic() + 700_000_000)
  print("qemu: mouse_move \(once.x + once.width / 2 - at[0]) \(once.y + once.height / 2 - at[1])")
  print("qemu: mouse_button 1")
  print("qemu: mouse_button 0")
  var revealed = false
  if case .answered? = try? s.nextEvent(deadline: Clock.monotonic() + 15_000_000_000) {
    revealed = (try? s.next()).map { $0.kind == .done && $0.secret == Array("secret".utf8) } == true
  }
  check(revealed, "once given, the session has the password")

  // Another session of the same key: it asks again, and escape is a no.
  guard let more = try? Channel.create() else { return check(false, "another session of factotum's") }
  let then = asked(ns)
  check((try? f.startSession(pattern: "proto=pass server=desktop", role: .client, session: more.b)) != nil, "another pass session starts")
  var denied = AuthIPC.AuthSessionClient(channel: more.a)
  check((try? denied.next())?.kind == .needConfirm && questionUp(ns, after: then), "a yes is for one session: the next asks again")
  check(goToQuestion(ns), "Super-Space goes to it too")
  sleep(until: Clock.monotonic() + 700_000_000)
  print("qemu: sendkey esc")
  var refused = false
  if case .answered? = try? denied.nextEvent(deadline: Clock.monotonic() + 15_000_000_000) {
    do throws(IPCError<AuthIPC.AuthError>) { _ = try denied.next() } catch {
      if case .remote(.denied) = error { refused = true }
    }
  }
  check(refused, "a no gives nothing")
  check(numbers(ns, "/svc/windows/status", "prompts").first == 0, "and no question is left")
}

@main struct LockTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(Startup.current) } catch {
      Log.error("lock-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    check(within(60) { lockSays(ns, "unlocked") && counts(ns).first == 1 }, "factotum, with a login key, is ready to unlock")

    // `lock`, a wrong password, the right one.
    var a = asked(ns)
    check(ctl(ns, "lock"), "`lock` is taken")
    check(within(10) { lockSays(ns, "locked") }, "the screen is locked")
    check(questionUp(ns, after: a), "factotum asks for the password")
    a = asked(ns)
    type("nope")
    check(questionUp(ns, after: a) && lockSays(ns, "locked"), "a wrong password is asked again, still locked")
    type("hunter2")
    check(within(15) { lockSays(ns, "unlocked") && counts(ns).count >= 3 && counts(ns)[2] == 1 },
          "the right password unlocks")

    // Control-Alt-Delete: locks; locked, it empties the field.
    a = asked(ns)
    print("qemu: sendkey ctrl-alt-delete")
    check(within(10) { lockSays(ns, "locked") && counts(ns).count == 4 && counts(ns)[3] == 1 },
          "Control-Alt-Delete locks")
    check(questionUp(ns, after: a), "and the password is asked for")
    a = asked(ns)
    sleep(until: Clock.monotonic() + 700_000_000)
    print("qemu: sendkey z z z ctrl-alt-delete")
    check(within(10) { counts(ns).count == 4 && counts(ns)[3] == 2 } && lockSays(ns, "locked"),
          "locked, Control-Alt-Delete is taken again and the screen stays locked")
    type("hunter2")
    check(within(15) { lockSays(ns, "unlocked") } && asked(ns) == a, "what it emptied isn't part of the password")

    // No input for a minute locks.
    check(Settings.store("Lock", "Lock:Minutes", .int(1), ns), "Lock:Minutes set to 1")
    a = asked(ns)
    check(within(90) { lockSays(ns, "locked") }, "a minute without input locks")
    check(questionUp(ns, after: a), "and the password is asked for")

    // Killed while locked, Radharc comes back locked.
    _ = Settings.store("Lock", "Lock:Minutes", .int(0), ns)
    sleep(until: Clock.monotonic() + 1_000_000_000)
    let restarts = numbers(ns, "/svc/launcher/status", "windows").last ?? 0
    if var l = try? ns.open("/svc/launcher/ctl") { _ = try? l.writeText("kill windows\n") }
    check(within(30) { (numbers(ns, "/svc/launcher/status", "windows").last ?? 0) > restarts }, "Radharc is restarted")
    check(within(30) { lockSays(ns, "locked") && counts(ns).first == 1 }, "it comes back locked, factotum ready again")
    check(questionUp(ns, after: -1), "and factotum asks for the password again")
    type("hunter2")
    check(within(15) { lockSays(ns, "unlocked") }, "which unlocks it")

    encryptedVolume(ns)
    passSession(ns)
    Process.exit(code: finish())
  }
}
