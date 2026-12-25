// SPDX-License-Identifier: BSD-3-Clause

// What Tracker did to a volume, so that it can be taken back and done
// again. An operation is the entries it moved or made, each known by its
// node number and the path it was left at: undoing one moves it back only
// if that same node is still at that path, since other programs change the
// same files. Nothing is searched for, nothing is replaced (`Volume.move`)
// and nothing is deleted: what an operation made goes to the Trash.

import Fs
import IPC
import Node
import Sys

/// One entry an operation moved or made.
public struct FileStep: Equatable, Sendable {
  public var node: UInt64
  /// Where it is while the operation is undone; nil if the operation made
  /// it and it was never undone, so it has no such place yet.
  public var undone: String?
  /// Where it is while the operation is done.
  public var done: String

  public init(node: UInt64, undone: String?, done: String) {
    self.node = node
    self.undone = undone
    self.done = done
  }
}

/// An icon's place that Clean up forgot.
public struct PlaceStep: Equatable, Sendable {
  public var node: UInt64
  public var path: String
  public var place: AttributeValue

  public init(node: UInt64, path: String, place: AttributeValue) {
    self.node = node
    self.path = path
    self.place = place
  }
}

public struct FileOperation: Equatable, Sendable {
  public enum Kind: Sendable {
    case rename, move, trash, putBack, copy, newFolder, newQuery, newFile, cleanUp
  }

  public var kind: Kind
  public var steps: [FileStep]
  public var places: [PlaceStep]

  public init(_ kind: Kind, _ steps: [FileStep], places: [PlaceStep] = []) {
    self.kind = kind
    self.steps = steps
    self.places = places
  }

  public var isEmpty: Bool { steps.isEmpty && places.isEmpty }

  /// It without what `gone` holds: nodes that are deleted.
  public func without(_ gone: Set<UInt64>) -> FileOperation {
    FileOperation(kind, steps.filter { !gone.contains($0.node) }, places: places.filter { !gone.contains($0.node) })
  }

  /// What a menu calls it, after Undo or Redo.
  public var label: String {
    let name: String
    switch kind {
    case .rename: name = "rename"
    case .move: name = "move"
    case .trash: name = "move to Trash"
    case .putBack: name = "put back"
    case .copy: name = "copy"
    case .newFolder: name = "new folder"
    case .newQuery: name = "new query"
    case .newFile: name = "new file"
    case .cleanUp: return "clean up"
    }
    return steps.count > 1 ? "\(name) (\(steps.count) items)" : name
  }
}

/// What came of undoing an operation, or of doing it again.
public struct FileOutcome: Sendable {
  /// What was done of it: the entries that moved, where they are now.
  public var operation: FileOperation
  /// The moves, in the order they were made.
  public var moves: [(node: UInt64, from: String, to: String)] = []
  /// Entries that were left as they are.
  public var failed = 0
  /// Of those, a rename whose name is another's now.
  public var taken: String?
  /// The last entry that got another name, its own being taken: both.
  public var renamed: (from: String, to: String)?
}

extension Volume {
  /// Moves an entry into `folder` as `name`, or as the next free name if
  /// that is taken and `exact` is false; its new path. One that goes to the
  /// Trash keeps where it came from and when it went, and one that leaves
  /// it forgets.
  @discardableResult
  func relocate(_ path: String, into folder: String, named name: String, exact: Bool = false) throws(TrackerError)
    -> String
  {
    let from = Path.split(path).folder
    if Path.join(folder, name) == path { return path }
    let trashed = folder == Self.trash && from != Self.trash
    // Before the move, so nothing is ever in the Trash without it.
    if trashed {
      try setAttribute(path, Self.originAttribute, .string(path))
      try? setAttribute(path, Self.trashedAttribute, .time(Clock.realtime()))
    }
    var failure = TrackerError.exists
    // Another program may take a name found free: the next one, then.
    for _ in 0..<(exact ? 1 : 16) {
      let target = Path.join(folder, exact ? name : free(name, in: folder))
      do throws(TrackerError) {
        try move(path, to: target)
        if from == Self.trash && folder != Self.trash { forgetTrash(target) }
        return target
      } catch {
        failure = error
      }
      if failure != .exists { break }
    }
    if trashed { forgetTrash(path) }
    throw failure
  }

  /// Takes off what an entry in the Trash has.
  func forgetTrash(_ path: String) {
    try? removeAttribute(path, Self.originAttribute)
    try? removeAttribute(path, Self.trashedAttribute)
  }

  /// The Trash, made if it isn't there.
  func makeTrash() throws(TrackerError) {
    if !exists(Self.trash) { _ = try makeFolder(in: "", named: Self.trash) }
  }

  /// Takes `operation` back: the last entry first, each where it was.
  public func undo(_ operation: FileOperation) -> FileOutcome {
    var out = FileOutcome(operation: FileOperation(operation.kind, []))
    for s in operation.steps.reversed() {
      if s.undone == nil { try? makeTrash() }
      let target = s.undone ?? Path.join(Self.trash, Path.name(s.done))
      if let p = again(s.node, s.done, target, operation.kind, &out) {
        out.operation.steps.insert(FileStep(node: s.node, undone: p, done: s.done), at: 0)
      }
    }
    for p in operation.places {
      // An icon placed since keeps its new place.
      guard let e = try? stat(p.path), e.node == p.node, e.attributes[FolderState.placeAttribute] == nil,
        (try? setAttribute(p.path, FolderState.placeAttribute, p.place)) != nil
      else {
        out.failed += 1
        continue
      }
      out.operation.places.append(p)
    }
    return out
  }

  /// Does `operation`, which was undone, again.
  public func redo(_ operation: FileOperation) -> FileOutcome {
    var out = FileOutcome(operation: FileOperation(operation.kind, []))
    for s in operation.steps {
      guard let from = s.undone else { continue }
      if let p = again(s.node, from, s.done, operation.kind, &out) {
        out.operation.steps.append(FileStep(node: s.node, undone: from, done: p))
      }
    }
    for p in operation.places {
      guard let e = try? stat(p.path), e.node == p.node, let now = e.attributes[FolderState.placeAttribute],
        (try? removeAttribute(p.path, FolderState.placeAttribute)) != nil
      else {
        out.failed += 1
        continue
      }
      out.operation.places.append(PlaceStep(node: p.node, path: p.path, place: now))
    }
    return out
  }

  /// Moves `node` from `path` to `target`, if it is still there; where it
  /// came to.
  private func again(_ node: UInt64, _ path: String, _ target: String, _ kind: FileOperation.Kind,
                     _ out: inout FileOutcome) -> String?
  {
    guard let e = try? stat(path), e.node == node else {
      out.failed += 1
      return nil
    }
    let (folder, name) = Path.split(target)
    do throws(TrackerError) {
      // A rename is to that name or none.
      let landed = try relocate(path, into: folder, named: name, exact: kind == .rename)
      out.moves.append((node, path, landed))
      if landed != target && folder != Self.trash { out.renamed = (name, Path.name(landed)) }
      return landed
    } catch {
      out.failed += 1
      if kind == .rename && error == .exists { out.taken = name }
      return nil
    }
  }
}
