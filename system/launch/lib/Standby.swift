// SPDX-License-Identifier: BSD-3-Clause

// What the machine's way down needs is made before it is asked for. A restart
// (Machine.swift) must work where the machine has run out of memory or of
// kernel objects, which is a reason to ask for one; and then no thread can be
// made, nor a session with a service. So a thread that waits to be told
// stands by for the command itself, and one for each running service with a
// `shutdown` line, its session with the service open.

import IPC
import Node

/// A thread made ahead: `body` runs at once, and calls what it is given to
/// wait until it is told to go on (true) or to end (false).
final class Standby: @unchecked Sendable {
  private let bell: EndQueue
  let thread: Worker

  init(_ body: @escaping @Sendable (_ told: @Sendable () -> Bool) -> Void) throws(Status) {
    let bell = try EndQueue()
    self.bell = bell
    thread = try Worker { body({ bell.next(deadline: nil) == 1 }) }
  }

  func go() { bell.post(1) }
  func leave() { bell.post(0) }
}

/// The one that writes a running service its `shutdown` line.
final class Teller: @unchecked Sendable {
  let answer = Locked<Launcher.ShutdownAnswer?>(nil)
  let standby: Standby

  init(_ launcher: Launcher, _ service: String, _ file: String, _ text: String) throws(Status) {
    let answer = self.answer
    standby = try Standby { told in
      // A client attaches at its first call, so one is made now.
      var kept: NodeIPC.NodeClient? = try? launcher.open(service)
      _ = try? kept?.stat(file, fields: 0)
      guard told() else { return }
      if kept == nil { kept = try? launcher.open(service) }
      var its = Launcher.ShutdownAnswer.not("")
      if (try? kept?.writeText(text + "\n", file)) != nil {
        its = .taken
      } else if let says = try? kept?.readText(file) {
        its = .not(says)
      }
      answer.withLock { $0 = its }
    }
  }
}

extension Launcher {
  /// The Teller of `service`'s instance, which has come to run.
  func standBy(_ s: Service) {
    guard let line = s.manifest.shutdown else { return }
    let teller = try? Teller(self, s.manifest.service, line.file, line.text)
    let old = locked { () -> Teller? in
      defer { s.teller = s.instance == nil ? nil : teller }
      return s.instance == nil ? teller : s.teller
    }
    old?.standby.leave()
  }

  /// A thread that carries out one command when none can be made for it.
  func standByForCommand() {
    let hand = try? Standby { [self] told in
      guard told(), let body = locked({ () -> (@Sendable () -> Void)? in defer { commandGiven = nil }; return commandGiven }) else { return }
      body()
      locked { commands -= 1 }
      standByForCommand()
    }
    locked { commandHand = hand }
  }

  /// `body` for that thread: false where it has something to do already.
  func handOver(_ body: @escaping @Sendable () -> Void) -> Bool {
    let hand = locked { () -> Standby? in
      defer { commandHand = nil }
      if commandHand != nil { commandGiven = body }
      return commandHand
    }
    hand?.go()
    return hand != nil
  }

  /// The threads that stand by end, as the launcher stops.
  func dismiss() {
    let (hand, tellers) = locked { () -> (Standby?, [Teller]) in
      defer {
        commandHand = nil
        for s in services { s.teller = nil }
      }
      return (commandHand, services.compactMap { $0.teller })
    }
    hand?.leave()
    for t in tellers { t.standby.leave() }
  }
}
