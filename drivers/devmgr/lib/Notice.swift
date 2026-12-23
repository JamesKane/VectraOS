// SPDX-License-Identifier: BSD-3-Clause

// The driver hosts' notices: how devmgr finds the ends it asks a host on and
// hears it by. A host that is told to stop answers and ends at once, so its end
// can be handled before its answer is read; the ends of one that was asked are
// kept until then. The raising and the waiting are devmgr's (Stopping.swift).

/// One host's ends, raw: raised to ask; the answer, or the host's end, comes on `heard`.
public struct Notice: Equatable, Sendable {
  public let service: String
  public let ask: UInt64, heard: UInt64
  public init(service: String, ask: UInt64, heard: UInt64) { (self.service, self.ask, self.heard) = (service, ask, heard) }
}

public struct NoticeBook: Sendable {
  struct Entry { let id: UInt64, notice: Notice; var asked = false, ended = false }
  var entries: [Entry] = []
  public init() {}

  /// The notice of the host that grant `id` starts.
  public mutating func add(_ id: UInt64, _ notice: Notice) { entries.append(Entry(id: id, notice: notice)) }

  /// The running host of `service`, asked from now on until `read`. Nil if none runs.
  public mutating func ask(_ service: String) -> Notice? {
    for i in entries.indices where !entries[i].ended && same(entries[i].notice.service, service) {
      entries[i].asked = true
      return entries[i].notice
    }
    return nil
  }

  /// The host of `service` that was asked, ended meanwhile or not.
  public func asked(_ service: String) -> Notice? {
    for e in entries where e.asked && same(e.notice.service, service) { return e.notice }
    return nil
  }

  /// The answer of `service`'s host has been read: its notice, to close, if the host has ended.
  public mutating func read(_ service: String) -> Notice? {
    for i in entries.indices where entries[i].asked && same(entries[i].notice.service, service) {
      entries[i].asked = false
      return entries[i].ended ? entries.remove(at: i).notice : nil
    }
    return nil
  }

  /// The host of grant `id` has ended: its notice, to close, unless its answer is still to be read.
  public mutating func end(_ id: UInt64) -> Notice? {
    for i in entries.indices where entries[i].id == id {
      if !entries[i].asked { return entries.remove(at: i).notice }
      entries[i].ended = true
      return nil
    }
    return nil
  }
}
