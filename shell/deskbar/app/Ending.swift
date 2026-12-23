// SPDX-License-Identifier: BSD-3-Clause

// Restart and Shut down, from the click until the machine goes. The open
// windows are asked to close one at a time, the topmost first, and the
// machine goes when none is left. An app with something to lose asks about
// it in its own window, which stays open meanwhile, as a hung one's does:
// the two can't be told apart, and there is no time limit. So Deskbar says
// which window it is waiting for, in a panel that is nothing but an alert,
// and the user can go on without it or cancel.

import Kit
import UICore

/// What the machine is to do.
public enum MachineEnd: String, Sendable {
  case restart
  case shutDown = "shutdown"
}

@MainActor public final class Ending: App {
  public let end: MachineEnd
  /// The window asked to close, still open.
  public private(set) var waiting: WindowItem?
  /// The machine wouldn't.
  public private(set) var refused = false
  /// Restart now or Shut down now; and Cancel, or the refusal read.
  public var onNow: (() -> Void)?
  public var onCancel: (() -> Void)?

  public init(_ end: MachineEnd) { self.end = end }

  public enum Step: Equatable, Sendable {
    /// Ask this window to close.
    case ask(UInt32)
    /// The one asked is still open.
    case wait
    /// None is left.
    case done
  }

  /// What to do with `windows` open, the topmost last.
  public func step(_ windows: [WindowItem]) -> Step {
    if let w = waiting, windows.contains(where: { $0.id == w.id }) { return .wait }
    waiting = windows.last { !$0.furniture && !Ending.isSystemLog($0) }
    return waiting.map { .ask($0.id) } ?? .done
  }

  /// console(4)'s window, which stays open whatever asks it to close. The
  /// window list has nothing that says so but its title, and that it names
  /// no app.
  static func isSystemLog(_ w: WindowItem) -> Bool { w.app.isEmpty && w.title == "System log" }

  public func refuse() {
    waiting = nil
    refused = true
  }

  public var title: String { end == .restart ? "Restart" : "Shut down" }
  public var actions: [ActionHandler] { [] }
  public var body: Group { VStack(width: .percent(1), height: .percent(1)) {} }

  /// The window waited for, by its app and its title.
  var name: String {
    guard let w = waiting else { return "" }
    if w.app.isEmpty || w.app == w.title { return w.title }
    return w.title.isEmpty ? w.app : "\(w.app) (\(w.title))"
  }

  public var alert: Alert? {
    let restart = end == .restart
    if refused {
      return Alert(AlertSpec(restart ? "The machine couldn't be restarted." : "The machine couldn't be shut down.",
                             mark: .stop, out: "Close")) { [self] _ in onCancel?() }
    }
    guard waiting != nil else { return nil }
    return Alert(AlertSpec("Waiting for \(name) to close.",
                           detail: "If it asks something, answer it in its window. The machine \(restart ? "restarts" : "shuts down") "
                             + "when every window has closed. Going on now loses what the open ones hold.",
                           destructive: restart ? "Restart now" : "Shut down now")) { [self] answer in
      if answer == .destructive { onNow?() } else { onCancel?() }
    }
  }
}
