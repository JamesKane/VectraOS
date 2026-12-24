// SPDX-License-Identifier: BSD-3-Clause

// The faces that come with a theme (D223): those in its package's `fonts/`
// (theme(6)), then its parents', then the user's own in /data/lib/fonts.
// Radharc reads them, and serves the ones the theme in force names in the
// theme tree's `fonts/`, as memory every program maps: so a program draws
// in a package's faces with no volume in its namespace, and a face is in
// memory once.
//
// Nobody has looked these files over. One is read whole into memory of
// Radharc's own first, so that it can't change under those who map it; one
// that is too large, isn't a face or has no size text could be set in is
// left out, and said.

import IPC
import Node
import OpenType
import Settings
import Sys
import Themes

/// Mapped memory a face is read from, kept while the face is.
final class FaceMemory: @unchecked Sendable {
  let mapping: Mapping
  init(_ m: consuming Mapping) { mapping = m }
}

/// The face in a Memory's first `size` bytes, read where it is; nil if it
/// isn't one.
func mappedFace(_ vmo: borrowing Handle, size: Int) -> OpenType.Font? {
  guard size > 0, let m = try? Mapping(shared: vmo, length: UInt64(size), writable: false) else { return nil }
  let kept = FaceMemory(m)
  let data = unsafe FontData(mapped: UnsafeRawPointer(kept.mapping.address), count: size, release: { _ = kept.mapping.length })
  return try? OpenType.Font(data)
}

/// Whether a file's name says it is a face. (Bytes compared: tier 0 has no
/// Unicode tables.)
func isFaceName(_ name: String) -> Bool {
  let end = name.utf8.reversed()
  return end.starts(with: ".ttf".utf8.reversed()) || end.starts(with: ".otf".utf8.reversed())
}

final class ThemeFaces: @unchecked Sendable {
  /// The largest face read, the most of them served together, and the most
  /// files looked at.
  static let largest: UInt64 = 16 << 20, mostBytes: UInt64 = 32 << 20, mostFiles = 128

  /// A file looked at, as it was then.
  final class Entry {
    let path: String
    let size: UInt64
    let modified: Int64
    let version: UInt32
    /// Its family; empty for one that is no use.
    var family = ""
    /// Left out for want of room, and said so once.
    var isPast = false
    /// Read and served, while the theme names its family.
    var font: OpenType.Font?
    var nodes: [(NodeTree, TreeNode)] = []

    init(path: String, _ s: NodeIPC.Stat) {
      self.path = path
      size = s.size
      modified = s.modified
      version = s.qid.version
    }
    func isStill(_ s: NodeIPC.Stat) -> Bool { size == s.size && modified == s.modified && version == s.qid.version }
  }

  let trees: [NodeTree]
  var entries: [Entry] = []
  /// Names the served files: each its own, so that one a program has read
  /// is never another.
  var serial = 0

  init(trees: [NodeTree]) {
    self.trees = trees
    for t in trees { t.directory("fonts") }
  }

  /// The faces served, the theme's own first.
  var fonts: [OpenType.Font] {
    var out: [OpenType.Font] = []
    for e in entries { if let f = e.font { out.append(f) } }
    return out
  }

  /// The face files under `dir`, and in directories in it (a family each).
  static func files(_ dir: String, _ ns: Namespace, deep: Bool = true) -> [(path: String, stat: NodeIPC.Stat)] {
    guard let list = try? ns.list(dir) else { return [] }
    var out: [(path: String, stat: NodeIPC.Stat)] = []
    for e in list.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
      let path = dir + "/" + e.name
      if e.qid.kind == .directory {
        if deep { out += files(path, ns, deep: false) }
      } else if isFaceName(e.name) {
        out.append((path, e))
      }
    }
    return out
  }

  /// Looks again for the faces of `theme`, whose chain is `chain`, nearest
  /// first. With high contrast on there are none: what makes a screen
  /// readable again is drawn in the system's faces alone. Whether what is
  /// served changed. (One caller at a time; never under the state's lock.)
  func refresh(_ theme: Theme, chain: [String], highContrast: Bool, _ ns: Namespace) -> Bool {
    if highContrast {
      // (What was looked at is remembered, so that nothing is said of it again.)
      let had = entries.contains { !$0.nodes.isEmpty }
      for e in entries { drop(e) }
      return had
    }
    var found: [(path: String, stat: NodeIPC.Stat)] = []
    for name in chain { found += ThemeFaces.files(Settings.themes + "/" + name + "/fonts", ns) }
    found += ThemeFaces.files(Settings.fonts, ns)
    if found.count > ThemeFaces.mostFiles {
      print("radharc: theme: \(found.count) faces, of which \(ThemeFaces.mostFiles) are looked at")
      found.removeLast(found.count - ThemeFaces.mostFiles)
    }
    var changed = false
    var now: [Entry] = []
    var total: UInt64 = 0
    for f in found {
      var entry: Entry
      if let i = entries.firstIndex(where: { same($0.path, f.path) && $0.isStill(f.stat) }) {
        entry = entries.remove(at: i)
        // Read before, and of a family the theme didn't name then.
        if entry.font == nil, !entry.family.isEmpty, theme.names(family: entry.family),
          !entry.isPast || total + entry.size <= ThemeFaces.mostBytes { entry = read(f.path, f.stat, ns, theme) }
      } else {
        entry = read(f.path, f.stat, ns, theme)
      }
      if entry.font != nil {
        if !theme.names(family: entry.family) {
          changed = changed || !entry.nodes.isEmpty
          drop(entry)
        } else if total + entry.size > ThemeFaces.mostBytes {
          print("radharc: theme: \(f.path): left out, past \(ThemeFaces.mostBytes >> 20) MiB of faces")
          changed = changed || !entry.nodes.isEmpty
          drop(entry)
          entry.isPast = true
        } else {
          total += entry.size
          if entry.nodes.isEmpty {
            serve(entry)
            changed = true
          }
        }
      }
      now.append(entry)
    }
    for e in entries where e.font != nil {
      drop(e)
      changed = true
    }
    entries = now
    return changed
  }

  /// The memory of the entry just read, for `serve`.
  var pending: Handle?

  /// `path` read: its family, and its face if `theme` names it.
  func read(_ path: String, _ stat: NodeIPC.Stat, _ ns: Namespace, _ theme: Theme) -> Entry {
    let e = Entry(path: path, stat)
    func refuse(_ why: String) -> Entry {
      print("radharc: theme: \(path): \(why)")
      return e
    }
    guard stat.size <= ThemeFaces.largest else { return refuse("a face larger than \(ThemeFaces.largest >> 20) MiB") }
    guard var file = try? ns.open(path), let bytes = try? file.readAll(), !bytes.isEmpty,
      UInt64(bytes.count) == stat.size else { return refuse("can't read it") }
    guard let vmo = try? Memory.create(pages: UInt64((bytes.count + 4095) / 4096)) else { return refuse("no memory for it") }
    do throws(Status) {
      let m = try Mapping(vmo, length: UInt64(bytes.count))
      m.write(bytes, at: 0)
    } catch { return refuse("no memory for it") }
    guard let font = mappedFace(vmo, size: bytes.count) else { return refuse("not a face it can read") }
    guard font.isUsable, let family = font.familyName else { return refuse("not a face text can be set in") }
    e.family = family
    if theme.names(family: family) {
      e.font = font
      pending = consume vmo
    }
    return e
  }

  /// The entry just read, given to every program.
  func serve(_ e: Entry) {
    guard let vmo = pending.take() else { return }
    serial += 1
    for t in trees {
      guard let d = try? vmo.duplicate(Rights.mapRead | Rights.inspect | Rights.grant) else { continue }
      e.nodes.append((t, t.memory("fonts/\(serial)", d, size: e.size, executable: false)))
    }
  }

  func drop(_ e: Entry) {
    for (t, n) in e.nodes { t.remove(n) }
    e.nodes = []
    e.font = nil
  }
}
