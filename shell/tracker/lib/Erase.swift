// SPDX-License-Identifier: BSD-3-Clause

// Deleting for good what is in the Trash: the only thing in Tracker that
// does. The fs service removes one entry at a time, and a directory only
// once it is empty, so a folder goes from the bottom up in many calls, and
// one that is stopped or refused half way leaves the rest in the Trash.
//
// Every removal is by path below the Trash, never by a kept channel: an
// entry another program moves out meanwhile is not found, and lives.

import Fs
import IPC
import Node

/// An entry of the Trash that was asked about.
public struct Doomed: Equatable, Sendable {
  public var node: UInt64
  public var path: String
  public init(node: UInt64, path: String) {
    self.node = node
    self.path = path
  }
}

extension Volume {
  /// Deletes `items` with all they hold, those that are still where they
  /// were asked about. `each` hears of every entry deleted, by its node, and
  /// says whether to go on. How many entries couldn't be deleted.
  public func erase(_ items: [Doomed], each: (UInt64) -> Bool) -> Int {
    /// A folder being emptied.
    struct Level {
      var entry: Entry
      var path: String
      var children: [Entry]
      /// Something in it stays, so it does.
      var kept = false
    }
    var failed = 0
    /// Whether `e` is gone from `path`, and whether to go on.
    func remove(_ e: Entry, _ path: String) -> (gone: Bool, goOn: Bool) {
      do throws(TrackerError) {
        try unlink(path)
      } catch {
        // Not there: moved away, or deleted by another program.
        if error == .notFound { return (true, true) }
        failed += 1
        return (false, true)
      }
      return (true, each(e.node))
    }
    /// `path`'s entries, or nil, counted, if it can't be listed.
    func level(_ e: Entry, _ path: String) -> Level? {
      do throws(TrackerError) {
        return Level(entry: e, path: path, children: try entries(path, columns: []))
      } catch {
        if error != .notFound { failed += 1 }
        return nil
      }
    }
    for item in items where Path.split(item.path).folder == Self.trash {
      guard let e = try? stat(item.path), e.node == item.node else { continue }
      guard e.isDirectory else {
        if !remove(e, item.path).goOn { return failed }
        continue
      }
      guard let top = level(e, item.path) else { continue }
      // A folder that has lost some of what it held isn't what was trashed:
      // it can't be put back as if it were.
      if !top.children.isEmpty { try? removeAttribute(item.path, Self.originAttribute) }
      var levels = [top]
      while let last = levels.indices.last {
        guard let child = levels[last].children.popLast() else {
          let done = levels.removeLast()
          var gone = false, goOn = true
          if !done.kept { (gone, goOn) = remove(done.entry, done.path) }
          if !gone, let above = levels.indices.last { levels[above].kept = true }
          if !goOn { return failed }
          continue
        }
        let path = Path.join(levels[last].path, child.name)
        if child.isDirectory {
          let before = failed
          if let below = level(child, path) { levels.append(below) } else if failed > before { levels[last].kept = true }
        } else {
          let r = remove(child, path)
          if !r.gone { levels[last].kept = true }
          if !r.goOn { return failed }
        }
      }
    }
    return failed
  }

  /// Removes the entry at `path`, a folder only if it is empty.
  func unlink(_ path: String) throws(TrackerError) {
    var n = try node("")
    do throws(NodeIPC.NodeClient.Failure) {
      try n.remove(path)
    } catch {
      throw TrackerError(error)
    }
  }
}
