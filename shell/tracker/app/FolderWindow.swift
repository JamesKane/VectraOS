// SPDX-License-Identifier: BSD-3-Clause

// A folder's window (M6j part 3c): Tracker's spatial window as a Kit app.
// Board 01's list view (Name, Size, Modified, sys:type: each column a
// field or an attribute, a header clicked to sort, folders first) or Be's
// icon view (each entry at its kept place, or the next free one in a
// grid; dragged to a new one); Be's menu bar in the window; a right-click
// on an entry opens its context menu, Route first (the plumber, M6k), then
// Open, Rename, Move to Trash; on the ground, New folder and the views.
// The keyboard: arrows (Shift extends), Enter opens, Delete trashes, F2
// renames in place (Enter keeps, Escape doesn't), typing finds a name,
// Alt-Up opens the parent. The listing comes a batch a frame, so a
// large folder shows at once and fills in; the watch's changes come from
// a thread of the host's (`deliver`) and are applied before a frame;
// files without a type get theirs a few a frame. Its window state (frame,
// view, columns, sort) is kept in the folder's attributes as it changes.

import Kit
import Node
import Sys
import Tracker
import UICore

/// What a folder's window asks of Tracker (its program: the native host,
/// or a test's).
public protocol TrackerHost: AnyObject {
  /// Opens `path`'s window, or brings it forward if it's open.
  func open(folder path: String)
  /// Opens the Trash's window, or brings it forward, and asks there
  /// whether to empty it.
  func emptyTrash()
  /// Runs `job` on a thread of its own, with its own volume.
  func erase(_ job: Erasure)
  /// How many snapshots the volume holds.
  func snapshots() -> Int
  /// Opens a query file's window (3d).
  func open(query path: String)
  /// Runs a query window's text live (again, if it changed): its changes
  /// come through `deliver`, under the window's `generation`.
  func run(_ query: QueryWindow)
  /// Closes the window (its state is kept already).
  func close(_ window: any App)
  /// Alt-Q: the host may end Tracker (a test's does).
  func quit()
  /// Sends what's opened or routed (M6k: a file, by its type; a folder,
  /// as text) to the plumber, its path from the volume's root: why it
  /// went nowhere, or nil.
  func route(_ path: String, type: String) -> String?
  /// The add-ons (M6l): apps whose manifests say `addon LABEL`.
  func addOns() -> [AddOn]
  /// Starts add-on `service` with `paths` (from the volume's root): why
  /// it couldn't, or nil.
  func run(addOn service: String, paths: [String]) -> String?
}

/// The files copied or cut (M6l, Be's Copy, Cut and Paste of files):
/// every window of Tracker's shares it; a paste of a cut moves them, and
/// empties it.
public final class FileClipboard {
  nonisolated(unsafe) public static let shared = FileClipboard()
  /// Paths from the volume's root.
  public var paths: [String] = []
  public var cut = false
  public init() {}
}

/// What Tracker did to files, in any of its windows, for Undo and Redo: a
/// paste changes two folders, a query's window files of any, and a window
/// may be closed since. It ends with Tracker.
public final class FileHistory {
  nonisolated(unsafe) public static let shared = FileHistory()
  var stack = UndoStack<FileOperation>()
  /// What is being deleted for good, one lot at a time; and the last that
  /// was, until the Trash's window has said so.
  public private(set) var erasing: Erasure?
  var erased: Erasure?
  public init() {}

  /// (While something is being deleted there is neither: a folder with half
  /// of what it held would go back as if whole.)
  public var undoLabel: String? { erasing == nil ? stack.undoLabel : nil }
  public var redoLabel: String? { erasing == nil ? stack.redoLabel : nil }

  /// Starts deleting `items`; nil while another lot is.
  func erase(_ items: [Doomed]) -> Erasure? {
    settle()
    guard erasing == nil, !items.isEmpty else { return nil }
    var known: Set<UInt64> = []
    stack.revise { o in
      for s in o.steps { known.insert(s.node) }
      for p in o.places { known.insert(p.node) }
      return (o.label, o)
    }
    let job = Erasure(items, watched: known)
    (erasing, erased) = (job, nil)
    return job
  }

  /// Once the deleting has ended, forgets what it deleted.
  func settle() {
    guard let job = erasing else { return }
    let s = job.now
    guard s.ended else { return }
    (erasing, erased) = (nil, job)
    guard !s.gone.isEmpty else { return }
    stack.revise { o in
      let left = o.without(s.gone)
      return left.isEmpty ? nil : (left.label, left)
    }
  }

  /// Records what was done, if anything was.
  public func record(_ o: FileOperation) {
    if !o.isEmpty { stack.record(o.label, before: o, after: o) }
  }

  /// A rename of what the last operation made, as part of making it: the
  /// name given to a new folder. False if it wasn't that.
  func named(_ node: UInt64, from: String, to: String) -> Bool {
    guard !stack.canRedo, var o = stack.last, o.steps.count == 1,
      o.steps[0] == FileStep(node: node, undone: nil, done: from)
    else { return false }
    o.steps[0].done = to
    stack.done(as: o)
    return true
  }

  /// Takes the last operation back, or with `again` does the last one
  /// undone again: what came of it, nil if there is none. What couldn't be
  /// done of it is forgotten.
  func step(again: Bool, _ volume: Volume) -> FileOutcome? {
    settle()
    guard erasing == nil, let o = again ? stack.redo() : stack.undo() else { return nil }
    let out = again ? volume.redo(o) : volume.undo(o)
    let left = out.operation.isEmpty ? nil : out.operation
    if again { stack.done(as: left) } else { stack.undone(as: left) }
    return out
  }
}

extension FileOutcome {
  /// A window's line about it, `did` being "Undid" or "Did": what went
  /// otherwise than asked, or where it happened if not in `folder`.
  func message(undoing: Bool, in folder: String?) -> String? {
    let what = undoing ? "undo" : "redo"
    if let taken, operation.isEmpty { return "Can't \(what) the rename: \"\(taken)\" is taken" }
    if operation.isEmpty { return "Can't \(what) the \(operation.label): what it changed isn't there any more" }
    if failed > 0 { return "Couldn't \(what) all of the \(operation.label): \(failed) left as \(failed == 1 ? "it is" : "they are")" }
    if let r = renamed { return "\"\(r.from)\" is taken there, so it is \"\(r.to)\"" }
    // Somewhere this window doesn't show.
    guard let m = moves.last, let folder else { return nil }
    let from = Path.split(m.from).folder, to = Path.split(m.to).folder
    if from == folder || to == folder { return nil }
    return "\(undoing ? "Undid" : "Did") the \(operation.label) in \(to.isEmpty ? "/" : to)\(undoing ? "" : " again")"
  }
}

extension TrackerHost {
  /// Routes the entry at `path` (Open on a file, or Route on anything):
  /// a file by its `sys:type`, a folder as its path in text.
  func route(_ e: Entry, at path: String) -> String? {
    route(path, type: e.isDirectory ? "text" : e.type ?? "application/octet-stream")
  }
}

/// Route, the context menu's first item, handled by Tracker itself: its
/// subject is a path from the volume's root, sent with the entry's type.
func routeAction(_ volume: Volume, _ host: @escaping () -> TrackerHost?,
                            _ said: @escaping (String?) -> Void) -> ActionHandler
{
  ActionHandler(Action("route.open", label: "Route", arguments: [ActionArgument("subject", .string)],
                       gesture: "a right-click's context menu")) { i in
    guard case .string(let path)? = i.arguments.first, let e = try? volume.stat(path) else { return }
    said(host()?.route(e, at: path))
  }
}

public final class FolderWindow: App {
  public let path: String
  /// The desktop (3e): the folder's icons over the storyboard's grid,
  /// down the screen's left as Be's desktop had them; no menu bar or
  /// status line, and no frame of its own to keep.
  public let desktop: Bool
  public let volume: Volume
  public var host: TrackerHost?
  public var folder: Folder
  public var state: FolderState
  /// The listing still coming, a batch a frame.
  final class Pending {
    var listing: Volume.Listing
    init(_ l: consuming Volume.Listing) { listing = l }
  }
  var pending: Pending?
  /// Changes from the watch, delivered on the host's thread.
  let inbox = Locked<[NodeIPC.Change]>([])
  /// Files still to type, by name.
  var untyped: [String] = []
  /// The volumes, the desktop's (M6l, Be's): shown before its icons; the
  /// host gives them.
  public var volumes: [VolumeInfo] = []
  /// A line for the status bar in place of the count (an open that has
  /// nowhere to go yet), until the next change of selection.
  public var message: String?
  /// The entry being renamed, and its text.
  public var renaming: UInt64?
  public var renameText = ""
  /// The entry just made here, whose first rename is part of making it.
  var naming: UInt64?
  /// What Undo takes back: all of Tracker's windows', or a test's own.
  public var history = FileHistory.shared
  /// What Copy and Cut fill, likewise.
  public var clipboard = FileClipboard.shared
  var reveal: Int?
  var typed = (text: "", time: Int64(0))
  /// The size the window was last drawn at.
  var size: (Float, Float)?

  /// A window onto `path`, its state from its attributes; the listing
  /// starts.
  public init(path: String, volume: Volume, host: TrackerHost?, desktop: Bool = false) throws(TrackerError) {
    self.path = path
    self.desktop = desktop
    self.volume = volume
    self.host = host
    state = try volume.state(path)
    if desktop { state.view = .icons }
    if path == Volume.trash && state.columns == FolderState.defaultColumns { state.columns = FolderState.trashColumns }
    folder = Folder(path: path, sort: state.sort)
    pending = Pending(try volume.list(path, columns: state.columns))
  }

  public var title: String { path.isEmpty ? "Taisce" : Path.name(path) }

  /// The watch's changes (any thread): applied before the next frame.
  public nonisolated func deliver(_ changes: [NodeIPC.Change]) { inbox.withLock { $0 += changes } }

  /// Whether the listing has come whole.
  public var loaded: Bool { pending == nil }

  public var busy: Bool { pending != nil || !untyped.isEmpty }

  public func prepare(width: Float, height: Float) {
    history.settle()
    if isTrash, let job = history.erased {
      history.erased = nil
      message = job.line
    }
    // The listing, a few batches a frame.
    if let p = pending {
      for _ in 0..<4 where !p.listing.done {
        guard let batch = try? p.listing.next() else {
          message = "Can't list this folder"
          pending = nil
          break
        }
        folder.add(batch)
        untyped += batch.filter { !$0.isDirectory && $0.type == nil }.map { $0.name }
      }
      if pending != nil && p.listing.done {
        pending = nil
        folder.complete = true
      }
    }
    // The watch's changes.
    let changes = inbox.withLock { c -> [NodeIPC.Change] in
      defer { c.removeAll() }
      return c
    }
    if !changes.isEmpty {
      try? volume.apply(changes, to: &folder, columns: state.columns)
      for c in changes where !c.name.isEmpty && c.kind != .removed {
        if let e = folder.entry(named: c.name), !e.isDirectory, e.type == nil, !untyped.contains(c.name) {
          untyped.append(c.name)
        }
      }
    }
    // Types, a few a frame (each reads a file's first bytes).
    for _ in 0..<8 where !untyped.isEmpty {
      let name = untyped.removeFirst()
      let p = Path.join(path, name)
      if (try? volume.type(p)) != nil, let e = try? volume.stat(p) { folder.update(e) }
    }
    // The window's size, kept (its place comes with `moved`).
    if !desktop && size.map({ $0 != (width, height) }) ?? true {
      size = (width, height)
      let x = state.frame?.x ?? 0, y = state.frame?.y ?? 0
      let f = (x: x, y: y, width: Int32(width), height: Int32(height))
      if state.frame.map({ $0.width != f.width || $0.height != f.height }) ?? true {
        state.frame = f
        save()
      }
    }
  }

  /// The window moved: kept.
  public func moved(x: Int32, y: Int32) {
    let w = state.frame?.width ?? Int32(size?.0 ?? 0), h = state.frame?.height ?? Int32(size?.1 ?? 0)
    state.frame = (x, y, w, h)
    save()
  }

  func save() { try? volume.save(state, path) }

  // MARK: Actions

  public var actions: [ActionHandler] {
    return [
      ActionHandler(Action("tracker.open", .open)) { [self] _ in openSelected() },
      ActionHandler(Action("tracker.parent", label: "Open parent", key: KeyPress(.up, alt: true))) { [self] _ in
        if !path.isEmpty { host?.open(folder: Path.split(path).folder) }
      },
      ActionHandler(Action("tracker.newFolder", .new, label: "New folder")) { [self] _ in newFolder() },
      ActionHandler(Action("tracker.newQuery", label: "New query",
                           key: .command("n", shift: true))) { [self] _ in newQuery() },
      ActionHandler(Action("tracker.rename", label: "Rename", key: .command("e"))) { [self] _ in
        startRename()
      },
      ActionHandler(Action("tracker.trash", .delete, label: "Move to Trash")) { [self] _ in trashSelected() },
      ActionHandler(Action("edit.undo", .undo)) { [self] _ in takeBack(again: false) },
      ActionHandler(Action("edit.redo", .redo)) { [self] _ in takeBack(again: true) },
      ActionHandler(Action("tracker.selectAll", .selectAll)) { [self] _ in folder.selectAll() },
      ActionHandler(Action("tracker.list", label: "As list", key: .command("1"))) { [self] _ in setView(.list) },
      ActionHandler(Action("tracker.icons", label: "As icons", key: .command("2"))) { [self] _ in setView(.icons) },
      // Be's (M6l): mini icons, Clean up, the Desktop menu's walk, New from
      // a template.
      ActionHandler(Action("tracker.mini", label: "As mini icons", key: .command("3"))) { [self] _ in setView(.mini) },
      ActionHandler(Action("tracker.cleanUp", label: "Clean up")) { [self] _ in cleanUp() },
      ActionHandler(Action("tracker.go", label: "Open", arguments: [ActionArgument("path", .string)],
                           gesture: "the Desktop menu")) { [self] i in
        if case .string(let p)? = i.arguments.first { go(p) }
      },
      ActionHandler(Action("tracker.newFrom", label: "New from template", arguments: [ActionArgument("template", .string)],
                           gesture: "the New menu")) { [self] i in
        if case .string(let t)? = i.arguments.first { newFrom(template: t) }
      },
      // Be's (M6l part l4b): files copied, cut and pasted; Select… by a
      // name pattern; add-ons.
      // (Under the fields' names for them, so a name or a pattern being
      // typed takes them first, as it does Undo.)
      ActionHandler(Action("edit.copy", .copy)) { [self] _ in clip(cut: false) },
      ActionHandler(Action("edit.cut", .cut)) { [self] _ in clip(cut: true) },
      ActionHandler(Action("edit.paste", .paste)) { [self] _ in paste() },
      ActionHandler(Action("tracker.select", label: "Select…", key: .command("a", shift: true)))
      { [self] _ in
        selecting = selecting ?? ""
      },
      // Volumes (M6l part l5b): the boot volume opens; it stays mounted.
      ActionHandler(Action("tracker.volume", label: "Open", arguments: [ActionArgument("volume", .string)],
                           gesture: "a volume's icon or the Mount menu")) { [self] _ in host?.open(folder: "") },
      ActionHandler(Action("tracker.unmount", label: "Unmount", gesture: "a volume's menu")) { [self] _ in
        message = "The boot volume stays mounted"
      },
      ActionHandler(Action("tracker.addOn", label: "Add-on", arguments: [ActionArgument("service", .string)],
                           gesture: "the Add-ons menu")) { [self] i in
        if case .string(let s)? = i.arguments.first { runAddOn(s) }
      },
      ActionHandler(Action("window.close", .close)) { [self] _ in
        if !desktop { host?.close(self) }
      },
      ActionHandler(Action("tracker.quit", .quit)) { [self] _ in host?.quit() },
      routeAction(volume, { [self] in self.host }) { [self] m in self.message = m },
    ] + (isTrash ? trashActions : path.isEmpty ? [
      ActionHandler(Action("tracker.emptyTrash", label: "Empty Trash…", gesture: "the Trash's menu")) { [self] _ in
        host?.emptyTrash()
      }] : [])
  }

  public func openSelected() {
    for e in folder.selected() { open(e) }
  }

  /// A folder opens its window, a query its window; a file goes to the
  /// plumber, which starts the app for its type.
  public func open(_ e: Entry) {
    if e.isDirectory {
      host?.open(folder: Path.join(path, e.name))
    } else if e.type == FileTypes.query {
      host?.open(query: Path.join(path, e.name))
    } else {
      message = host?.route(e, at: Path.join(path, e.name))
    }
  }

  public func newFolder() {
    guard let name = try? volume.makeFolder(in: path), let e = try? volume.stat(Path.join(path, name)) else { return }
    made(.newFolder, e)
  }

  /// Records an entry made here, and starts naming it.
  func made(_ kind: FileOperation.Kind, _ e: Entry) {
    history.record(FileOperation(kind, [FileStep(node: e.node, undone: nil, done: Path.join(path, e.name))]))
    folder.update(e)
    folder.select(e.node)
    startRename()
    naming = e.node
  }

  /// A new query file here, opened.
  public func newQuery() {
    guard let p = try? volume.makeQuery(in: path, text: "name == \"*\"") else { return }
    if let e = try? volume.stat(p) {
      folder.update(e)
      history.record(FileOperation(.newQuery, [FileStep(node: e.node, undone: nil, done: p)]))
    }
    host?.open(query: p)
  }

  public func startRename() {
    guard let e = folder.selected().first else { return }
    renaming = e.node
    renameText = e.name
    naming = nil
  }

  public func finishRename(keep: Bool) {
    defer { (renaming, naming) = (nil, nil) }
    guard keep, let node = renaming, let e = folder.entry(node: node), renameText != e.name else { return }
    do throws(TrackerError) {
      let from = Path.join(path, e.name)
      let to = try volume.rename(from, to: renameText)
      if naming != node || !history.named(node, from: from, to: to) {
        history.record(FileOperation(.rename, [FileStep(node: node, undone: from, done: to)]))
      }
      if let n = try? volume.stat(Path.join(path, renameText)) { folder.update(n) }
    } catch {
      message = error == .exists ? "\"\(renameText)\" is taken here" : "Can't rename \"\(e.name)\""
    }
  }

  public func trashSelected() {
    let names = folder.selected().map { $0.name }
    guard !names.isEmpty else { return }
    let (done, failed) = volume.trash(names.map { Path.join(path, $0) })
    history.record(done)
    for s in done.steps { folder.remove(node: s.node) }
    message = FolderWindow.untrashed(failed)
  }

  /// What a window says of `failed` entries that couldn't go to the Trash.
  static func untrashed(_ failed: Int) -> String? {
    failed == 0 ? nil : "Can't move \(failed == 1 ? "1 item" : "\(failed) items") to the Trash"
  }

  /// A name or a pattern is being typed: Cut, Copy and Paste are its.
  var typing: Bool { renaming != nil || selecting != nil }

  /// The Trash's own window.
  var isTrash: Bool { path == Volume.trash }

  var trashActions: [ActionHandler] {
    [ActionHandler(Action("tracker.putBack", label: "Put back")) { [self] _ in putBack() },
     ActionHandler(Action("tracker.delete", label: "Delete…")) { [self] _ in askToErase(selected: true) },
     ActionHandler(Action("tracker.emptyTrash", label: "Empty Trash…")) { [self] _ in askToErase(selected: false) },
     ActionHandler(Action("tracker.stopDeleting", label: "Stop", gesture: "the status line, while deleting")) { [self] _ in
       history.erasing?.stop()
     }]
  }

  /// The question on show before a deletion.
  var question: EraseQuestion?

  /// Asks whether to delete what is in the Trash now, or the selection.
  /// Only what is asked about is deleted: what arrives later stays.
  public func askToErase(selected: Bool) {
    guard isTrash, history.erasing == nil else { return }
    let es = selected ? folder.selected() : (try? volume.entries(path, columns: [])) ?? []
    guard !es.isEmpty else {
      message = selected ? nil : "The Trash is empty"
      return
    }
    question = EraseQuestion(items: es.map { Doomed(node: $0.node, path: Path.join(path, $0.name)) },
                             spec: AlertWords(count: es.count, name: es.count == 1 ? es[0].name : nil, selected: selected,
                                              snapshots: host?.snapshots() ?? 0))
  }

  public var alert: Alert? {
    guard let q = question else { return nil }
    return Alert(AlertSpec(q.spec.message, detail: q.spec.detail, destructive: q.spec.answer)) { [self] answer in
      question = nil
      guard answer == .destructive, let job = history.erase(q.items) else { return }
      message = nil
      host?.erase(job)
    }
  }

  /// The selection back where each was before the Trash.
  public func putBack() {
    guard history.erasing == nil else { return }
    var done = FileOperation(.putBack, []), failed = 0, renamed: String?
    for e in folder.selected() {
      guard let s = try? volume.restore(Path.join(path, e.name)) else {
        failed += 1
        continue
      }
      done.steps.append(s)
      folder.remove(node: e.node)
      if case .string(let from)? = e.attributes[Volume.originAttribute], from != s.done { renamed = Path.name(s.done) }
    }
    history.record(done)
    message = failed > 0 ? "Can't put back \(failed == 1 ? "1 item" : "\(failed) items"): the folder is gone, or isn't known"
      : renamed.map { "Its name is taken there, so it is \"\($0)\"" }
  }

  /// Undo, or with `again` Redo: the last thing Tracker did to files, in
  /// this window or another. What comes back here is selected.
  public func takeBack(again: Bool) {
    guard renaming == nil, let out = history.step(again: again, volume) else { return }
    if !out.moves.isEmpty { folder.clearSelection() }
    for m in out.moves {
      folder.remove(node: m.node)
      if Path.split(m.to).folder == path, let e = try? volume.stat(m.to) {
        folder.update(e)
        folder.select(e.node, .toggle)
      }
    }
    for p in out.operation.places where Path.split(p.path).folder == path {
      if let e = try? volume.stat(p.path) { folder.update(e) }
    }
    message = out.message(undoing: !again, in: path)
  }

  // MARK: Copy, Cut, Paste, Select…, add-ons (M6l part l4b)

  /// The selection to the clipboard: to copy, or to move when pasted.
  public func clip(cut: Bool) {
    let names = folder.selected().map { $0.name }
    guard !names.isEmpty else { return }
    clipboard.paths = names.map { Path.join(path, $0) }
    clipboard.cut = cut
    message = "\(names.count == 1 ? "1 item" : "\(names.count) items") \(cut ? "cut" : "copied")"
  }

  /// The clipboard's files here: copied (a free name where one's taken),
  /// or moved if they were cut (the clipboard empties). Each pasted one
  /// is selected.
  public func paste() {
    let clip = clipboard
    guard !clip.paths.isEmpty else { return }
    var pasted: [UInt64] = [], failed = 0
    var done = FileOperation(clip.cut ? .move : .copy, [])
    for p in clip.paths {
      do throws(TrackerError) {
        let name: String
        if clip.cut {
          guard Path.split(p).folder != path else { continue }  // already here
          if (try? volume.stat(p))?.isDirectory == true && (path == p || path.hasPrefix(p + "/")) { throw .badName }
          // (Nothing leaves the Trash while it is being emptied.)
          guard history.erasing == nil || !p.hasPrefix(Volume.trash + "/"), let s = volume.step(p, into: path) else { throw .failed }
          done.steps.append(s)
          name = Path.name(s.done)
        } else {
          name = try volume.copy(p, into: path)
        }
        if let e = try? volume.stat(Path.join(path, name)) {
          if !clip.cut { done.steps.append(FileStep(node: e.node, undone: nil, done: Path.join(path, name))) }
          folder.update(e)
          pasted.append(e.node)
        }
      } catch {
        failed += 1
      }
    }
    history.record(done)
    if clip.cut {
      clip.paths = []
      clip.cut = false
    }
    folder.clearSelection()
    for n in pasted { folder.select(n, .toggle) }
    message = failed > 0 ? "Couldn't paste \(failed == 1 ? "1 item" : "\(failed) items") here" : nil
  }

  /// Select…'s pattern while its field is open.
  public var selecting: String?

  /// Selects every entry whose name matches `pattern` (Be's Select…).
  public func select(matching pattern: String) {
    folder.clearSelection()
    for e in folder.entries where NamePattern.matches(pattern, e.name) { folder.select(e.node, .toggle) }
    let n = folder.selection.count
    message = n == 0 ? "Nothing matches \(pattern)" : nil
  }

  /// Starts add-on `service` with the selection's paths, or the folder's
  /// when nothing's selected.
  public func runAddOn(_ service: String) {
    let chosen = folder.selected().map { Path.join(path, $0.name) }
    message = host?.run(addOn: service, paths: chosen.isEmpty ? [path] : chosen)
  }

  /// The Add-ons menu: each add-on, or none.
  public func addOnMenu() -> [MenuItem] {
    let all = host?.addOns() ?? []
    if all.isEmpty { return [MenuItem("tracker.addOn", label: "No add-ons", dimmed: true)] }
    return all.map { MenuItem("tracker.addOn", label: $0.label, arguments: [.string($0.service)]) }
  }

  // MARK: Be's menus (M6l)

  /// Where a template lives: a file there is a New item.
  public static let templates = "Templates"

  /// Opens what's at `path` (from the volume's root): a folder's window,
  /// a query's, or a file routed (the Desktop menu's walk).
  public func go(_ path: String) {
    if path.isEmpty {
      host?.open(folder: "")
      return
    }
    guard let e = try? volume.stat(path) else { return }
    if e.isDirectory {
      host?.open(folder: path)
    } else if e.type == FileTypes.query {
      host?.open(query: path)
    } else {
      message = host?.route(e, at: path)
    }
  }

  /// A new file here from template `name` (Templates' file, copied with
  /// its attributes), renamed in place.
  public func newFrom(template name: String) {
    guard let given = try? volume.copy(Path.join(Self.templates, name), into: path),
      let e = try? volume.stat(Path.join(path, given))
    else {
      message = "Can't make a \(name) here"
      return
    }
    made(.newFile, e)
  }

  /// Every icon back on the grid, in the folder's order (Be's Clean up):
  /// their kept places forgotten.
  public func cleanUp() {
    var done = FileOperation(.cleanUp, [])
    for e in folder.entries where e.place != nil {
      let p = Path.join(path, e.name)
      guard let kept = e.attributes[FolderState.placeAttribute],
        (try? volume.removeAttribute(p, FolderState.placeAttribute)) != nil
      else { continue }
      done.places.append(PlaceStep(node: e.node, path: p, place: kept))
      if let n = try? volume.stat(p) { folder.update(n) }
    }
    history.record(done)
  }

  /// The last frame's time (the menus' listings are this old).
  var now: Int64 = 0

  /// Folders' entries for the menus, listed again after a few seconds.
  var listed: [String: (time: Int64, entries: [Entry])] = [:]
  func entries(of folder: String, now: Int64) -> [Entry] {
    if let l = listed[folder], now - l.time < 3_000_000_000 { return l.entries }
    var es = (try? volume.entries(folder)) ?? []
    es.sort { a, b in a.isDirectory != b.isDirectory ? a.isDirectory : a.name.lowercased() < b.name.lowercased() }
    listed[folder] = (now, es)
    return es
  }

  /// The Desktop menu's walk (Be's): `folder`'s entries, a folder's with
  /// its own as a submenu; any chosen opens.
  func walk(_ folder: String, now: Int64) -> [MenuItem] {
    let es = entries(of: folder, now: now)
    if es.isEmpty { return [MenuItem("tracker.go", label: "Empty", dimmed: true)] }
    return es.map { e in
      let p = Path.join(folder, e.name)
      guard e.isDirectory else { return MenuItem("tracker.go", label: e.name, arguments: [.string(p)]) }
      return MenuItem("tracker.go", label: e.name, arguments: [.string(p)], holds: ["tracker.go"]) { [self] in
        walk(p, now: now)
      }
    }
  }

  /// The New menu: a folder, a query, then each template.
  func newMenu(now: Int64) -> [MenuItem] {
    var out = [MenuItem("tracker.newFolder"), MenuItem("tracker.newQuery")]
    let ts = entries(of: Self.templates, now: now).filter { !$0.isDirectory }
    for (n, t) in ts.enumerated() {
      out.append(MenuItem("tracker.newFrom", label: t.name, arguments: [.string(t.name)], ruleBefore: n == 0))
    }
    return out
  }

  /// Mount (Be's, the desktop's): the volumes (the boot volume mounted;
  /// mounting others waits for more than one fs service).
  func mountMenu() -> [MenuItem] {
    volumes.map { MenuItem("tracker.volume", label: $0.name + ($0.boot ? " (mounted)" : ""), arguments: [.string($0.name)]) }
      + [MenuItem("tracker.volume", label: "No other volumes", dimmed: true, ruleBefore: !volumes.isEmpty)]
  }

  /// A volume's context menu: Open, and Unmount (not the boot volume's).
  func volumeMenu(_ v: VolumeInfo) -> [MenuItem] {
    [MenuItem("tracker.volume", label: "Open", arguments: [.string(v.name)]), MenuItem("tracker.unmount", dimmed: v.boot)]
  }

  /// The ground's context menu (Be's desktop's): Desktop, New, the views,
  /// Clean up, Select all; on the desktop, Mount.
  func groundMenu(now: Int64) -> [MenuItem] {
    var out = groundItems(now: now)
    if desktop {
      out.insert(.submenu("Mount", holds: ["tracker.volume"]) { [self] in mountMenu() }, at: 2)
      // (It has no menu bar to have them.)
      let undo = history.undoLabel, redo = history.redoLabel
      out.insert(contentsOf: [MenuItem("edit.undo", label: undo.map { "Undo " + $0 }, dimmed: undo == nil, ruleBefore: true),
                              MenuItem("edit.redo", label: redo.map { "Redo " + $0 }, dimmed: redo == nil)], at: 3)
    }
    return out
  }

  func groundItems(now: Int64) -> [MenuItem] {
    [MenuItem("tracker.go", label: "Desktop", arguments: [.string("")], holds: ["tracker.go"]) { [self] in
       walk("", now: now)
     },
     .submenu("New", holds: ["tracker.newFolder", "tracker.newQuery", "tracker.newFrom"]) { [self] in newMenu(now: now) },
     MenuItem("edit.paste", dimmed: clipboard.paths.isEmpty, ruleBefore: true)] + viewItems(ruled: true) + [
     MenuItem("tracker.cleanUp", dimmed: state.view == .list, ruleBefore: true), MenuItem("tracker.select"),
     MenuItem("tracker.selectAll"),
     .submenu("Add-ons", ruleBefore: true, holds: ["tracker.addOn"]) { [self] in addOnMenu() }]
  }

  /// An entry's context menu: Open, Rename, Cut, Copy, Move to Trash,
  /// Add-ons (after Route).
  public func entryMenu() -> [MenuItem] {
    // The Trash's own icon: it can't be renamed, moved or trashed.
    let chosen = folder.selected()
    if path.isEmpty, chosen.count == 1, chosen[0].name == Volume.trash {
      return [MenuItem("tracker.open"), MenuItem("tracker.emptyTrash", dimmed: history.erasing != nil, ruleBefore: true)]
    }
    let busy = history.erasing != nil
    return [MenuItem("tracker.open"), MenuItem("tracker.rename"), MenuItem("edit.cut", ruleBefore: true),
     MenuItem("edit.copy")] + (isTrash
       ? [MenuItem("tracker.putBack", dimmed: busy, ruleBefore: true), MenuItem("tracker.delete", dimmed: busy, ruleBefore: true)]
       : [MenuItem("tracker.trash", ruleBefore: true)]) + [
     .submenu("Add-ons", ruleBefore: true, holds: ["tracker.addOn"]) { [self] in addOnMenu() }]
  }

  /// The views, the one shown checked.
  func viewItems(ruled: Bool = false) -> [MenuItem] {
    [MenuItem("tracker.list", ruleBefore: ruled, checked: state.view == .list),
     MenuItem("tracker.icons", checked: state.view == .icons), MenuItem("tracker.mini", checked: state.view == .mini)]
  }

  public func setView(_ v: ViewMode) {
    guard state.view != v else { return }
    state.view = v
    save()
  }

  public func sort(by column: String) {
    var s = state.sort
    if s.column == column { s.descending.toggle() } else { s = SortOrder(column) }
    state.sort = s
    folder.sort = s
    save()
  }

  // MARK: Views

  public var body: Group {
    if desktop {
      Desktop(window: self)
    } else {
      window
    }
  }

  @ViewBuilder var window: Group {
    let selected = folder.selection.count
    let deleting = history.erasing != nil
    VStack(width: .percent(1), height: .percent(1)) {
      MenuBar([MenuSpec("File", entries: [
                  MenuItem.submenu("New", holds: ["tracker.newFolder", "tracker.newQuery", "tracker.newFrom"]) { [self] in
                    newMenu(now: now)
                  },
                  MenuItem("tracker.open", dimmed: selected == 0, ruleBefore: true),
                  MenuItem("tracker.parent", dimmed: path.isEmpty), MenuItem("tracker.rename", dimmed: selected != 1),
                ] + (isTrash ? [
                  MenuItem("tracker.putBack", dimmed: selected == 0 || deleting),
                  MenuItem("tracker.delete", dimmed: selected == 0 || deleting, ruleBefore: true),
                  MenuItem("tracker.emptyTrash", dimmed: folder.entries.isEmpty || deleting),
                ] : []) + [
                  MenuItem("window.close", ruleBefore: true),
                ]),
               MenuSpec("Edit", entries: MenuItem.undo(history.undoLabel, redo: history.redoLabel) + [
                                          MenuItem("edit.cut", dimmed: selected == 0 && !typing, ruleBefore: true),
                                          MenuItem("edit.copy", dimmed: selected == 0 && !typing),
                                          MenuItem("edit.paste", dimmed: clipboard.paths.isEmpty && !typing),
                                          MenuItem("tracker.trash", dimmed: selected == 0 || isTrash),
                                          MenuItem("tracker.select", ruleBefore: true), MenuItem("tracker.selectAll"),
                                          MenuItem.submenu("Add-ons", ruleBefore: true, holds: ["tracker.addOn"]) { [self] in
                                            addOnMenu()
                                          }]),
               MenuSpec("View", entries: viewItems() + [MenuItem("tracker.cleanUp", dimmed: state.view == .list, ruleBefore: true)])])
      FolderContent(window: self)
      HStack(class: "status", width: .percent(1)) {
        Text(statusLeft, class: "status")
        if isTrash && deleting { Button(action: "tracker.stopDeleting") }
        Spacer()
        Text(path.isEmpty ? "/" : path, class: "status")
      }
    }
  }

  public var statusLeft: String {
    if isTrash, let job = history.erasing { return job.line }
    if let m = message { return m }
    let n = folder.entries.count
    let entries = n == 1 ? "1 entry" : "\(n) entries"
    if !loaded { return entries + "…" }
    let s = folder.selection.count
    return s > 0 ? "\(s) of \(entries) selected" : entries
  }

  /// An entry's icon, by its kind (the storyboard's: places focus, queries
  /// realtime, the Trash ink.dim, documents ink with their type's emblem).
  public static func icon(_ e: Entry, in path: String, theme t: Theme) -> IconRef {
    let ink = t.color("ink"), dim = t.color("ink.dim"), focus = t.color("focus"),
      realtime = t.color("realtime"), live = t.color("live"), warning = t.color("warning")
    if e.isDirectory {
      if path.isEmpty && e.name == Volume.trash { return IconRef("trash", color: dim) }
      if path.isEmpty && e.name == "home" { return IconRef("home", color: focus, emblem: focus) }
      return IconRef("folder", color: focus)
    }
    let ty = e.type ?? ""
    if ty == FileTypes.query { return IconRef("query", color: realtime) }
    if ty == "application/pdf" { return IconRef("pdf", color: ink, emblem: realtime) }
    if ty.hasPrefix("image/") { return IconRef("image", color: ink, emblem: focus) }
    if ty.hasPrefix("audio/") { return IconRef("audio", color: ink, emblem: live) }
    if ty.hasPrefix("text/x-") || ty == "application/x-sh" || ty == "application/json" {
      return IconRef("source", color: ink, emblem: warning)
    }
    return IconRef("doc", color: ink)
  }

  /// A row (an icon) the pointer did something to.
  func pointed(_ e: Entry, _ s: UICore.Signal, input: FrameInput, ui: inout UI) {
    if s.secondaryPressed {
      if !folder.selection.contains(e.node) { folder.select(e.node) }
      ui.openContextMenu("entry", subject: Path.join(path, e.name))
      return
    }
    if s.pressed {
      message = nil
      if renaming != nil && renaming != e.node { finishRename(keep: true) }
      folder.select(e.node, input.shift ? .range : input.control ? .toggle : .only)
    }
    if s.doubleClicked { open(e) }
  }

  /// Keys the folder takes when no field has them: arrows, Enter,
  /// Escape, and typing to find a name.
  func keys(_ input: FrameInput, ui: inout UI) {
    guard renaming == nil else {
      for k in input.keys where k.key == .escape { finishRename(keep: false) }
      return
    }
    for k in input.keys where !k.control && !k.alt {
      switch k.key {
      case .down, .up, .right, .left:
        let by = k.key == .down || k.key == .right ? 1 : -1
        guard let next = folder.neighbour(by) else { continue }
        folder.select(next.node, k.shift ? .range : .only)
        reveal = folder.ordered().firstIndex { $0.node == next.node }
        message = nil
      case .enter: openSelected()
      case .escape: folder.clearSelection()
      default: break
      }
    }
    // Typing finds the first name starting with what was typed lately.
    guard !input.text.isEmpty else { return }
    if input.time - typed.time > 1_000_000_000 { typed.text = "" }
    typed = (typed.text + input.text.lowercased(), input.time)
    let order = folder.ordered()
    if let i = order.firstIndex(where: { $0.name.lowercased().hasPrefix(typed.text) }) {
      folder.select(order[i].node)
      reveal = i
    }
  }
}

/// The folder's list or icons, its context menus, and its keys.
struct FolderContent: View {
  let window: FolderWindow

  func build(_ c: inout BuildContext, id: String) {
    let w = window
    let input = c.ui.frameInput
    w.now = input.time
    // Select…'s field (M6l): Enter selects what matches, Escape doesn't.
    if var pattern = w.selecting {
      c.ui.open("select", class: "query", width: .percent(1), height: .children(), axis: .horizontal)
      c.ui.box("label", class: "query.label", text: "Select", flags: [.text])
      let key = UI.key("pattern", in: c.ui.openKey)
      if c.ui.focus != key { c.ui.focus(on: key) }
      let f = c.ui.textField("pattern", text: &pattern, class: "field", label: "Select names matching")
      c.ui.close()
      w.selecting = pattern
      if f.submitted {
        w.select(matching: pattern)
        w.selecting = nil
      } else if input.keys.contains(where: { $0.key == .escape }) {
        w.selecting = nil
      }
    }
    if c.ui.focus == 0 || w.renaming != nil { w.keys(input, ui: &c.ui) }
    let theme = c.ui.theme
    let order = w.folder.ordered()
    let events: TableEvents
    switch w.state.view {
    case .list:
      let columns = w.state.columns
      let cq = Theme.cqw
      // Name takes what the others leave.
      var widths = columns.map { col -> Float in
        col == Column.size ? cq(6) : col == Column.modified ? cq(8) : col == Column.type ? cq(12) : cq(10)
      }
      if let n = columns.firstIndex(of: Column.name) {
        widths[n] = max(cq(10), c.ui.width - widths.enumerated().filter { $0.offset != n }.reduce(0) { $0 + $1.element })
      }
      // The usual order (by name, up) goes unmarked, as board 01 shows it.
      let sortIndex = w.state.sort == SortOrder() ? nil : columns.firstIndex(of: w.state.sort.column)
      let reveal = w.reveal
      w.reveal = nil
      let editing = w.renaming.flatMap { node in order.firstIndex { $0.node == node } }
      var text = w.renameText
      events = c.ui.table(id, label: w.title, count: order.count, rowHeight: cq(1.9), columns: columns.map(Column.title),
                          widths: widths, numeric: columns.map(Column.numeric),
                          sort: sortIndex.map { ($0, w.state.sort.descending) }, editing: editing, editText: &text,
                          reveal: reveal) { r in
        let e = order[r]
        return TableRow(cells: columns.map { e.text($0) }, icon: FolderWindow.icon(e, in: w.path, theme: theme),
                        state: w.folder.selection.contains(e.node) ? "selected" : "")
      }
      w.renameText = text
      if editing != nil && events.edit.submitted { w.finishRename(keep: true) }
      if let h = events.header { w.sort(by: columns[h]) }
    case .mini:
      let places = IconGrid.mini(order, width: c.ui.width)
      events = c.ui.iconField(id, label: w.title, count: order.count, mini: true) { i in
        let e = order[i]
        return (FolderWindow.icon(e, in: w.path, theme: theme), e.name, places[i].x, places[i].y,
                w.folder.selection.contains(e.node))
      }
    case .icons:
      // The desktop's volumes first (M6l), each in the next cell.
      let vols = w.desktop ? w.volumes : []
      let places = w.desktop ? IconGrid.desktop(order, height: c.ui.height, reserved: vols.count)
        : IconGrid.places(order, width: c.ui.width)
      let volumePlaces = IconGrid.desktopCells(vols.count, height: c.ui.height)
      let raw = c.ui.iconField(id, label: w.title, count: vols.count + order.count) { i in
        if i < vols.count {
          return (IconRef("cube", color: theme.color("focus")), vols[i].name, volumePlaces[i].x, volumePlaces[i].y, false)
        }
        let e = order[i - vols.count]
        return (FolderWindow.icon(e, in: w.path, theme: theme), e.name, places[i - vols.count].x, places[i - vols.count].y,
                w.folder.selection.contains(e.node))
      }
      // A volume double-clicked opens; right-clicked, its menu.
      for (r, s) in raw.rows where r < vols.count {
        if s.doubleClicked { w.host?.open(folder: "") }
        if s.secondaryPressed { c.ui.openContextMenu("volume", subject: vols[r].name) }
      }
      var shifted = raw
      shifted.rows = raw.rows.filter { $0.row >= vols.count }.map { ($0.row - vols.count, $0.1) }
      shifted.dropped = raw.dropped.flatMap { $0.row >= vols.count ? ($0.row - vols.count, $0.dx, $0.dy) : nil }
      events = shifted
      if let d = events.dropped, w.state.view == .icons {
        let e = order[d.row]
        let x = max(0, places[d.row].x + d.dx), y = max(0, places[d.row].y + d.dy)
        try? w.volume.place(Path.join(w.path, e.name), x: x, y: y)
        if let n = try? w.volume.stat(Path.join(w.path, e.name)) { w.folder.update(n) }
      }
    }
    for (r, s) in events.rows where r < order.count { w.pointed(order[r], s, input: input, ui: &c.ui) }
    if events.background.pressed {
      if w.renaming != nil { w.finishRename(keep: true) }
      w.folder.clearSelection()
      w.message = nil
    }
    if events.background.secondaryPressed { c.ui.openContextMenu("ground", subject: w.path) }
    c.ui.contextMenu("entry", entries: w.entryMenu())
    c.ui.contextMenu("volume", entries: w.volumes.first.map { w.volumeMenu($0) } ?? [])
    c.ui.contextMenu("ground", entries: w.groundMenu(now: input.time))
  }
}

/// The desktop: the storyboard's grid (every 4cqw, cyan at 3.5%) in a
/// theme that has one, and the folder's icons over it.
struct Desktop: View {
  let window: FolderWindow
  func build(_ c: inout BuildContext, id: String) {
    let (width, height) = (c.ui.width, c.ui.height)
    c.ui.open("desktop", class: "desktop", width: .percent(1), height: .percent(1), axis: .vertical, flags: [.background])
    c.ui.custom("grid", width: .pixels(0), height: .pixels(0), at: (0, 0)) { p, _ in
      // (Without one, the style is the desk's own, opaque and a pixel
      // apart: a line at every pixel, none of them seen.)
      guard p.theme.defines("desktop.grid") else { return }
      let grid = p.theme.style("desktop.grid")
      let stepX = max(1, grid.padding.left), stepY = max(1, grid.padding.top)
      var x: Float = 0
      while x < width {
        p.fill(x, 0, 1 / p.scale, height, grid.fill)
        x += stepX
      }
      var y: Float = 0
      while y < height {
        p.fill(0, y, width, 1 / p.scale, grid.fill)
        y += stepY
      }
    }
    FolderContent(window: window).build(&c, id: "icons")
    c.ui.close()
  }
}

/// Be's icon view's places: an entry's own (`Tracker:Place`), else the
/// next free cell of a grid, left to right and down.
public enum IconGrid {
  /// The desktop's: down the left from (1.5cqw, 2cqw), 6.5cqw apart (board
  /// 01's), then the next column.
  public static func desktop(_ entries: [Entry], height: Float, reserved: Int = 0) -> [(x: Float, y: Float)] {
    let left = Theme.cqw(1.5), top = Theme.cqw(2), step = Theme.cqw(6.5), column = Theme.cqw(8)
    let rows = max(1, Int((height - top) / step))
    func index(_ x: Float, _ y: Float) -> Int {
      Int(roundedHalfUp((x - left) / column)) * rows + min(rows - 1, max(0, Int(roundedHalfUp((y - top) / step))))
    }
    // The first `reserved` cells are the volumes' (M6l).
    var taken = Array(0..<reserved) + entries.compactMap { $0.place.map { index($0.x, $0.y) } }
    var next = 0
    return entries.map { e in
      if let p = e.place { return (p.x, p.y) }
      while taken.contains(next) { next += 1 }
      taken.append(next)
      return (left + Float(next / rows) * column, top + Float(next % rows) * step)
    }
  }

  /// Mini icons' places (M6l): across in rows, as Be's mini icon view;
  /// kept places are the big icons'.
  public static func mini(_ entries: [Entry], width: Float) -> [(x: Float, y: Float)] {
    let margin = Theme.cqw(1), gap = Theme.cqw(0.5)
    let cell = (w: IconField.mini.width + gap, h: IconField.mini.height + Theme.cqw(0.2))
    let columns = max(1, Int((width - margin) / cell.w))
    return entries.indices.map { i in (margin + Float(i % columns) * cell.w, margin + Float(i / columns) * cell.h) }
  }

  /// The desktop's first `n` cells (its volumes', M6l).
  public static func desktopCells(_ n: Int, height: Float) -> [(x: Float, y: Float)] {
    let left = Theme.cqw(1.5), top = Theme.cqw(2), step = Theme.cqw(6.5), column = Theme.cqw(8)
    let rows = max(1, Int((height - top) / step))
    return (0..<n).map { (left + Float($0 / rows) * column, top + Float($0 % rows) * step) }
  }

  public static func places(_ entries: [Entry], width: Float) -> [(x: Float, y: Float)] {
    let cell = (w: Theme.cqw(7.5), h: Theme.cqw(6.5)), margin = Theme.cqw(1)
    let columns = max(1, Int((width - margin) / cell.w))
    var taken: [Int] = []
    func index(_ x: Float, _ y: Float) -> Int {
      Int(roundedHalfUp((y - margin) / cell.h)) * columns + min(columns - 1, max(0, Int(roundedHalfUp((x - margin) / cell.w))))
    }
    for e in entries { if let p = e.place { taken.append(index(p.x, p.y)) } }
    var next = 0
    return entries.map { e in
      if let p = e.place { return (p.x, p.y) }
      while taken.contains(next) { next += 1 }
      taken.append(next)
      return (margin + Float(next % columns) * cell.w, margin + Float(next / columns) * cell.h)
    }
  }
}
