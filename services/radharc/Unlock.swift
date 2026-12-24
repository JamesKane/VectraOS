// SPDX-License-Identifier: BSD-3-Clause

// An encrypted volume's passphrase, asked for on the screen. While fs(4)
// says its volume is locked the screen counts as locked too, since whether
// it is (`Lock:Locked`) is kept on the volume: black, but for this
// question, which goes before any other. What is typed goes to fs's `ctl`
// and nowhere else, and its places here are overwritten once it has
// (SecretText). Whoever else unlocks the volume, a cpu session or a swarm
// member, takes the question away. A thread of its own does it, for as long
// as Radharc runs: an fs that is started again locks its volume again.

import IPC
import Node
import Radharc
import Settings
import Sys

extension State {
  /// The screen shows the volume's question `text`, taking a passphrase or not, in place of the one before.
  func askVolume(_ text: String, takes: Bool) {
    lock.withLock {
      let now = Clock.monotonic()
      if volumeAsk != 0 { scene.withdraw(volumeAsk, now: now) }
      volumeTyped = false
      volumeAsk = scene.newPromptID()
      if !volumeLocked {
        volumeLocked = true
        scene.setLocked(true, now: now)
        noteChanges()
      }
      asked += 1
      scene.ask(PromptQuestion(volume: text, id: volumeAsk, takes: takes), now: now)
    }
    wake()
  }

  /// The volume's question is over; the screen stays locked until `openVolume`.
  func endVolumeAsk() {
    lock.withLock {
      guard volumeAsk != 0 else { return }
      scene.withdraw(volumeAsk, now: Clock.monotonic())
      scene.clearVolumeSecret()
      volumeAsk = 0
      volumeTyped = false
    }
    wake()
  }

  /// The settings on the volume can be read: the screen is locked if they say so (`kept`, the `Lock` area).
  func openVolume(_ kept: [(name: String, value: SettingValue)]) {
    lock.withLock {
      restoreLock(self, kept)
      guard volumeLocked else { return }
      volumeLocked = false
      scene.setLocked(screenLocked, now: Clock.monotonic())
      for (t, n) in lockNodes { t.ready(n) }
      noteChanges()
    }
    wake()
  }
}

enum VolumeUnlock {
  static let status = "/svc/fs/status", ctl = "/svc/fs/ctl"
  static let locked = "The disk is locked. Type its passphrase."
  static let new = "The disk is new, and is to be encrypted. Type a passphrase for it."
  static let again = "Type the same passphrase again."
  static let differ = "The two passphrases differ. Type one for the new disk, then the same again."
  static let checking = "Checking the passphrase."
  static let refused = "That passphrase doesn't open the disk. Type it again."

  /// Asks whenever the volume is locked. `volumeOpened` is raised once /data can be opened the first time, or can't be for good.
  static func run(_ state: State, _ ns: Namespace) {
    // An image with no fs, or none this may ask: /data is what it is.
    guard (try? ns.open(status)) != nil else {
      _ = try? ns.open("/data")
      try? state.volumeOpened.add(1)
      return
    }
    var first = true
    var backoff = Backoff()
    while true {
      guard let text = ns.readText(status) else {
        sleep(until: Clock.monotonic() + backoff.next())
        continue
      }
      if isLocked(text) { ask(state, ns, new: starts(text, "volume locked, new")) }
      // It opens once the volume is mounted (or is known not to be).
      guard var data = try? ns.open("/data") else {
        sleep(until: Clock.monotonic() + backoff.next())
        continue
      }
      backoff.reset()
      if first {
        // What waits for this reads the settings, the lock's among them, before the screen shows anything.
        first = false
        try? state.volumeOpened.add(1)
      } else if state.lock.withLock({ state.volumeLocked }) {
        state.openVolume(Settings.read("Lock", ns))
      }
      // Until that fs ends.
      do throws(Status) {
        try data.connection.attach()
        _ = try Signal.wait(data.connection.signal, mask: IPCSession.ended)
      } catch {
        sleep(until: Clock.monotonic() + backoff.next())
      }
    }
  }

  static func starts(_ text: String, _ word: String) -> Bool { text.utf8.starts(with: word.utf8) }
  static func isLocked(_ text: String) -> Bool { starts(text, "volume locked") }

  /// Asks until the volume is locked no longer, whoever unlocked it, or its fs has ended. A new volume's
  /// passphrase is typed twice, and goes to fs once the two are the same.
  static func ask(_ state: State, _ ns: Namespace, new: Bool) {
    let question = new ? Self.new : locked
    state.askVolume(question, takes: true)
    print("radharc: the volume is locked: its passphrase is asked for on the screen")
    defer { state.endVolumeAsk() }
    var new = new
    var twice = NewSecret()
    defer { twice.wipe() }
    var seen = state.volumeBell.read()
    while true {
      _ = try? state.volumeBell.wait(until: seen + 1, deadline: Clock.monotonic() + 250_000_000)
      seen = state.volumeBell.read()
      if state.lock.withLock({ state.volumeTyped }) {
        var line = state.lock.withLock { state.scene.takeVolumeSecret(after: "unlock ") }
        switch new ? twice.typed(&line) : .same {
        case .again:
          print("radharc: the new volume's passphrase is asked for again, to compare")
          state.askVolume(again, takes: true)
        case .differ:
          print("radharc: the two passphrases typed for the new volume differ")
          state.askVolume(differ, takes: true)
        case .same:
          state.askVolume(checking, takes: false)
          let said = tell(ns, line)
          SecretText.wipe(&line)
          switch said {
          case .taken: break
          case .refused:
            // (A new volume refuses none: another has made it.)
            new = false
            print("radharc: that passphrase doesn't open the volume")
            state.askVolume(refused, takes: true)
          case .failed: state.askVolume(question, takes: true)
          }
        }
      }
      guard let text = ns.readText(status), isLocked(text) else { return }
    }
  }

  enum Said { case taken, refused, failed }

  static func tell(_ ns: Namespace, _ line: [UInt8]) -> Said {
    guard var c = try? ns.open(ctl) else { return .failed }
    do throws(NodeIPC.NodeClient.Failure) {
      _ = try c.write(offset: 0, line)
      return .taken
    } catch {
      if case .remote(.denied) = error { return .refused }
      return .failed
    }
  }
}
