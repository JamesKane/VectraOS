// SPDX-License-Identifier: BSD-3-Clause

// Settings on trial (settings(2)): a size of the interface, or a theme the
// user installed, that may have left a screen nobody can read. Radharc,
// which puts them in force, ends the trial itself unless they are confirmed
// in time, so it ends whatever has become of the program that began it.

/// The clock of the settings on trial. It takes the time it is told.
public struct SettingTrial {
  /// How long a setting has to be confirmed.
  public static let allowed: Int64 = 15_000_000_000

  /// What is on trial, a `name=value` each.
  public private(set) var settings: [String] = []
  /// When it ends by itself: nil with nothing on trial, or once its end is
  /// asked.
  public private(set) var deadline: Int64?
  /// Trials ended by Escape, and by no answer.
  public private(set) var escaped = 0
  public private(set) var expired = 0

  public init() {}

  /// What Settings has on trial, read at `now`. Another value starts the
  /// time again.
  public mutating func note(_ read: [String], now: Int64) {
    var alike = read.count == settings.count
    for i in 0..<min(read.count, settings.count) where !read[i].utf8.elementsEqual(settings[i].utf8) { alike = false }
    if alike { return }
    settings = read
    deadline = read.isEmpty ? nil : now + SettingTrial.allowed
  }

  /// Escape: whether there was a trial for it to end.
  public mutating func escape() -> Bool {
    guard deadline != nil else { return false }
    deadline = nil
    escaped += 1
    return true
  }

  /// Whether one ends at `now`, nobody having confirmed it.
  public mutating func expire(_ now: Int64) -> Bool {
    guard let deadline, now >= deadline else { return false }
    self.deadline = nil
    expired += 1
    return true
  }
}
