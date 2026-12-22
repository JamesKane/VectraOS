// SPDX-License-Identifier: BSD-3-Clause

// The fs service's file cache (D131): a file's bytes, once read, in a VMO
// of its own at their own offsets, which fs maps and its reads copy from.
// Natively the VMO is a paged Memory (FilePager.swift), its pages brought
// in as they are read, and a file too large for the cache has none.
// Hosted there is no pager: a file's VMO is filled whole when it is made,
// with room to grow by a quarter, and made again when it outgrows that.
//
// Writes land in the VMOs too, behind: a write is copied into the file's
// VMO, the volume notes the size and times it makes (Taisce's
// `wroteBehind`), and its pages are dirty until a commit or an fsync
// writes them back (`writeBack`, which gives the volume the bytes with
// that size and times in one batch) and, once that is durable, makes
// them clean. A write goes to the volume at once only when the file has no
// VMO, or when the volume might not have a block for every page behind.
//
// A client maps a file (File.map, Mapped.swift) read-only and reads its
// size from the file's slot in the volume's slot table, both kept current
// under the slot's seqlock. A file keeps its VMO and slot while a channel
// it was mapped through is open: a client keeps its channel for as long as
// its mapping. An unlink or a rename marks the slots it had gone. Hosted,
// a file that outgrows its VMO is marked replaced.
// Everything here but the pager thread runs on the volume's thread.

import Fs
import IPC
import Node
import Sys
import Taisce

/// One file's VMO, as the volume's thread keeps it.
final class FileVMO {
  let ino: UInt64
  let vmo: Handle
  /// fs's own mapping of all of it, writable, `capacity` bytes.
  var mapping: Mapping
  var capacity: Int
  /// Its pages, natively.
  var paged: PagedFile? = nil
  /// The file's size, as the volume last said.
  var size: UInt64
  /// The pages written behind since the last write back, whole pages in
  /// order, and those written back that wait for a commit to be clean.
  var dirty: [Range<UInt64>] = []
  var cleaning: [Range<UInt64>] = []
  /// When it was last used, on the cache's clock.
  var used: UInt64 = 0
  /// Its slot, once a client maps it; those a rename marked gone, freed
  /// when none does.
  var slot: Int? = nil
  var retired: [Int] = []
  /// A client maps it (hosted: once one has), and the open channels it
  /// was mapped through.
  var handedOut = false
  var holders = 0
  /// Unlinked while mapped: dropped once no client maps it.
  var gone = false
  /// The grants that map it (Service.swift), each counted until it goes.
  var grants: [Grant] = []

  init(ino: UInt64, vmo: consuming Handle, mapping: consuming Mapping, capacity: Int, size: UInt64) {
    self.ino = ino
    self.vmo = vmo
    self.mapping = mapping
    self.capacity = capacity
    self.size = size
  }

  var written: Bool { !dirty.isEmpty }

  /// Up to `buffer.count` bytes from `offset`, to the file's end.
  func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) -> Int {
    guard offset < size else { return 0 }
    let n = Int(Swift.min(UInt64(buffer.count), size - offset))
    if n > 0 { unsafe buffer.baseAddress!.copyMemory(from: mapping.address + Int(offset), byteCount: n) }
    return n
  }
}

/// The files' VMOs: the last `kept` used, those written since the last
/// commit, and those mapped by clients, by inode in order.
struct FileVMOs {
  var entries: [FileVMO] = []
  var clock: UInt64 = 0
  /// Pages written behind, in every file.
  var dirtyPages = 0
  /// The pager and its thread; nil hosted.
  let pager: PagerThread?
  /// The slot table its clients map; nil if it couldn't be made (nothing
  /// is mapped then).
  let table: SlotTable?

  init(pager: PagerThread?) {
    self.pager = pager
    table = SlotTable()
  }

  static let kept = 4096
  static let page = 4096

  /// The index of `ino`'s entry, or where it would go.
  func index(_ ino: UInt64) -> (Int, found: Bool) {
    var lo = 0, hi = entries.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if entries[mid].ino < ino { lo = mid + 1 } else { hi = mid }
    }
    return (lo, lo < entries.count && entries[lo].ino == ino)
  }

  /// A VMO's size for a file of `size` bytes: whole pages, a quarter more
  /// to grow into, never none.
  static func capacity(for size: UInt64) -> Int {
    // A size past the largest, as a volume from before could hold, is cut.
    let size = Int(Swift.min(size, FileSystem<VolumeDevice>.maxFileSize))
    let n = size + size / 4
    return Swift.max(page, (n + page - 1) & ~(page - 1))
  }

  static func pages(_ ranges: [Range<UInt64>]) -> Int {
    ranges.reduce(0) { $0 + Int($1.upperBound - $1.lowerBound) / page }
  }
}

extension FsService {
  /// `ino`'s VMO, made if it has none (`inode`, if the caller has just
  /// read it); nil if it can't be made (read the volume then).
  func fileVMO(_ ino: UInt64, _ inode: Inode? = nil) throws(TaisceError) -> FileVMO? {
    files.clock += 1
    let (i, found) = files.index(ino)
    if found {
      files.entries[i].used = files.clock
      return files.entries[i]
    }
    let node: Inode
    if let inode { node = inode } else { node = try fs.stat(ino) }
    guard node.type != .directory else { throw .isDirectory }
    // A size a disk says past what is cached is read from the volume.
    // So is a file larger than the cache keeps.
    if let pager = files.pager, node.size > pager.largestFile { return nil }
    guard node.size <= FileSystem<VolumeDevice>.maxFileSize, let entry = try makeFileVMO(ino, size: node.size)
    else { return nil }
    entry.used = files.clock
    files.entries.insert(entry, at: i)
    if files.entries.count > FileVMOs.kept { dropLeastUsed(keeping: entry) }
    return entry
  }

  func makeFileVMO(_ ino: UInt64, size: UInt64) throws(TaisceError) -> FileVMO? {
    let capacity = FileVMOs.capacity(for: size)
    if let pager = files.pager { return makePagedFile(ino, size: size, pager) }
    // Hosted: filled now.
    guard size <= UInt64(MappedFile.largest) else { return nil }
    let entry: FileVMO
    do throws(Status) {
      let vmo = try NodeMemory.create(size: capacity)
      let mapping = try NodeMemory.map(vmo, length: capacity)
      entry = FileVMO(ino: ino, vmo: vmo, mapping: mapping, capacity: capacity, size: size)
    } catch {
      return nil
    }
    var at: UInt64 = 0
    while at < size {
      let n = Int(Swift.min(size - at, 1 << 20))
      let got = try unsafe fs.read(ino, offset: at, into: UnsafeMutableRawBufferPointer(
        start: entry.mapping.address + Int(at), count: n))
      if got == 0 { break }
      at += UInt64(got)
    }
    return entry
  }

  /// Forgets the entry used least long ago that has nothing to make clean
  /// and no holder, but not `keep`, which its caller is about to use.
  func dropLeastUsed(keeping keep: FileVMO) {
    var oldest = -1
    for (j, e) in files.entries.enumerated() where !e.written && !e.handedOut && e !== keep {
      if oldest < 0 || e.used < files.entries[oldest].used { oldest = j }
    }
    if oldest >= 0 { dropFileVMO(at: oldest) }
  }

  /// Drops entry `i`, its writes behind written back first; false (it
  /// stays) if they can't be.
  @discardableResult
  func dropFileVMO(at i: Int) -> Bool {
    if files.entries[i].written {
      do throws(TaisceError) { try writeBack(files.entries[i]) } catch { return false }
    }
    let e = files.entries.remove(at: i)
    if let s = e.slot { files.table?.slot(s).setFlags(MappedFile.replaced) }
    release(e)
    if let pager = files.pager, let file = e.paged { pager.remove(file) }
    return true
  }

  /// The grants that map `e` count it no more.
  func release(_ e: FileVMO) {
    for g in e.grants { g.mapped.removeAll { $0 == e.ino } }
    e.grants = []
  }

  // MARK: Reads

  /// Up to `buffer.count` bytes of `ino` from `offset` into `buffer`,
  /// through its VMO: how many, fewer at the end of the file.
  func readCached(_ ino: UInt64, offset: UInt64, into buffer: UnsafeMutableRawBufferPointer, _ inode: Inode? = nil)
    throws(TaisceError) -> Int
  {
    guard let e = try fileVMO(ino, inode) else { return try unsafe fs.read(ino, offset: offset, into: buffer) }
    if offset < e.size { try ready(e, offset, offset + Swift.min(UInt64(buffer.count), e.size - offset)) }
    return unsafe e.read(offset, into: buffer)
  }

  /// Up to `count` bytes of `ino` from `offset`, through its VMO.
  func readCached(_ ino: UInt64, offset: UInt64, count: Int, _ inode: Inode? = nil) throws(TaisceError) -> [UInt8] {
    guard let e = try fileVMO(ino, inode) else {
      if let inode { return try fs.read(ino, offset: offset, count: count, node: inode) }
      return try fs.read(ino, offset: offset, count: count)
    }
    let n = offset >= e.size ? 0 : Int(Swift.min(UInt64(count), e.size - offset))
    if n > 0 { try ready(e, offset, offset + UInt64(n)) }
    return unsafe [UInt8](unsafeUninitializedCapacity: n) { b, made in
      made = unsafe e.read(offset, into: UnsafeMutableRawBufferPointer(b))
    }
  }

  // MARK: Changes

  /// Writes `bytes` to `ino` at `offset`: behind, into its VMO, when it
  /// has one and the volume has room; else to the volume.
  func writeCached(_ ino: UInt64, offset: UInt64, _ bytes: [UInt8]) throws(TaisceError) {
    let most = FileSystem<VolumeDevice>.maxFileSize
    guard offset <= most, UInt64(bytes.count) <= most - offset else { throw .tooLarge }
    let end = offset + UInt64(bytes.count)
    // An empty write changes nothing, wherever it is.
    guard !bytes.isEmpty else {
      guard try fs.stat(ino).type != .directory else { throw .isDirectory }
      return
    }
    try makeRoom(ino, to: end)
    guard let e = try roomBehind(ino, offset, end) else {
      try fs.write(ino, offset: offset, bytes, now: FsService.now)
      return cacheWritten(ino, bytes, at: offset)
    }
    try ready(e, offset, end)
    try fs.wroteBehind(ino, through: end, now: FsService.now)
    changing(e) {
      unsafe bytes.withUnsafeBytes { b in
        unsafe (e.mapping.address + Int(offset)).copyMemory(from: b.baseAddress!, byteCount: b.count)
      }
      e.size = Swift.max(e.size, end)
    }
    markDirty(e, offset, end)
  }

  /// `ino`'s VMO with room to `end`, if a write may go behind: the volume
  /// must have a block for every page behind, so writing them back can't
  /// run out of space (a commit first, if it would, frees what it can).
  func roomBehind(_ ino: UInt64, _ offset: UInt64, _ end: UInt64) throws(TaisceError) -> FileVMO? {
    let p = UInt64(FileVMOs.page)
    let pages = Int((end + p - 1) / p - offset / p)
    if !roomFor(pages) {
      try? commit()
      guard roomFor(pages) else { return nil }
    }
    // Hosted, a VMO too small is written back and dropped, and made again.
    for _ in 0..<2 {
      guard let e = try fileVMO(ino) else { return nil }
      if grow(e, at: files.index(ino).0, to: end) { return e }
    }
    return nil
  }

  /// Before a change that leaves `ino` with `end` bytes: a VMO clients
  /// hold grows first, or the change is refused and its VMO kept.
  func makeRoom(_ ino: UInt64, to end: UInt64) throws(TaisceError) {
    let (i, found) = files.index(ino)
    guard found, files.pager != nil else { return }
    let e = files.entries[i]
    guard e.handedOut, end > UInt64(e.capacity) else { return }
    guard resize(e, to: FileVMOs.capacity(for: end)) else { throw .noSpace }
  }

  func roomFor(_ pages: Int) -> Bool {
    let space = fs.engine.store.volume.allocator.availableCount + fs.engine.reclaimable
    return UInt64(files.dirtyPages + pages) <= space
  }

  /// `e`'s pages from `offset` to `end` are dirty.
  func markDirty(_ e: FileVMO, _ offset: UInt64, _ end: UInt64) {
    let p = UInt64(FileVMOs.page)
    var new = (offset / p * p)..<((end + p - 1) / p * p)
    let before = FileVMOs.pages(e.dirty)
    var kept: [Range<UInt64>] = []
    for d in e.dirty {
      if d.upperBound < new.lowerBound || d.lowerBound > new.upperBound {
        kept.append(d)
      } else {
        new = Swift.min(d.lowerBound, new.lowerBound)..<Swift.max(d.upperBound, new.upperBound)
      }
    }
    kept.insert(new, at: kept.firstIndex { $0.lowerBound > new.lowerBound } ?? kept.count)
    e.dirty = kept
    files.dirtyPages += FileVMOs.pages(kept) - before
  }

  /// After a write to the volume: the file's VMO, if it has one, gets it.
  func cacheWritten(_ ino: UInt64, _ bytes: [UInt8], at offset: UInt64) {
    let (i, found) = files.index(ino)
    guard found else { return }
    let e = files.entries[i]
    let end = offset + UInt64(bytes.count)
    guard grow(e, at: i, to: end) else { return }
    do throws(TaisceError) { try ready(e, offset, end) } catch {
      // The volume has them; the cache doesn't, so it goes if it can.
      if !e.handedOut { dropFileVMO(at: files.index(ino).0) }
      return
    }
    changing(e) {
      unsafe bytes.withUnsafeBytes { b in
        unsafe (e.mapping.address + Int(offset)).copyMemory(from: b.baseAddress!, byteCount: b.count)
      }
      e.size = Swift.max(e.size, end)
    }
    markDirty(e, offset, end)  // the volume has them: their pages are made clean at the commit
  }

  /// Sets `ino`'s size: what it has behind is written back first, so
  /// that no group holds the new size without the bytes below it.
  func resizeFile(_ ino: UInt64, to size: UInt64, now: UInt64) throws(TaisceError) {
    guard size <= FileSystem<VolumeDevice>.maxFileSize else { throw .tooLarge }
    try makeRoom(ino, to: size)
    let (i, found) = files.index(ino)
    if found { try writeBack(files.entries[i]) }
    try fs.truncate(ino, size: size, now: now)
    cacheResized(ino, size)
  }

  // MARK: Writing back

  /// Gives the volume what `e` has behind: its dirty pages, with the size
  /// and times their writes made, in one batch. Their pages are clean once
  /// a commit or an fsync makes them durable (`cleaned`).
  func writeBack(_ e: FileVMO) throws(TaisceError) {
    guard e.written else { return }
    let p = UInt64(FileVMOs.page)
    let held = (e.size + p - 1) / p * p  // pages past the end are only cleaned
    var pages: [(offset: UInt64, bytes: [UInt8])] = []
    for r in e.dirty where r.lowerBound < held {
      let n = Int(Swift.min(r.upperBound, held) - r.lowerBound)
      pages.append((r.lowerBound, unsafe Array(UnsafeRawBufferPointer(start: e.mapping.address + Int(r.lowerBound), count: n))))
    }
    do throws(TaisceError) {
      try fs.writeBack(e.ino, pages)
    } catch .notFound {
      // Freed since it was written: its bytes have nowhere to go.
    }
    e.cleaning += e.dirty
    files.dirtyPages -= FileVMOs.pages(e.dirty)
    e.dirty = []
  }

  /// Everything behind given to the volume, before a commit or an fsync:
  /// the first failure, once each file has been tried (those that failed
  /// stay behind, for the next).
  func writeBackAll() -> TaisceError? {
    var failed: TaisceError? = nil
    for e in files.entries where e.written {
      do throws(TaisceError) { try writeBack(e) } catch { failed = failed ?? error }
    }
    return failed
  }

  /// After a commit or an fsync: what was written back is durable, so its
  /// pages are clean.
  func cleaned() {
    for e in files.entries where !e.cleaning.isEmpty { e.cleaning = [] }
  }

  /// Runs `change` to `e`'s bytes or size under its slot's seqlock, if
  /// a client maps it, and leaves its size there.
  func changing(_ e: FileVMO, _ change: () -> Void) {
    guard let s = e.slot, let table = files.table else { return change() }
    let slot = table.slot(s)
    slot.update {
      change()
      slot.setSize(e.size)
    }
  }

  /// After the file's size changed: the bytes past a shorter end read as
  /// zeros, and a longer one fits.
  func cacheResized(_ ino: UInt64, _ size: UInt64) {
    let (i, found) = files.index(ino)
    guard found else { return }
    let e = files.entries[i]
    if size < e.size {
      // Natively the pages past the new room go with a smaller VMO, unless
      // a client holds it (a smaller one would fault its mapping): it keeps
      // its size until no client maps it (`unmapped`). The old bytes left
      // inside it, to the old end, become zeros, so that a later write past
      // them shows a hole.
      if files.pager != nil, !e.handedOut, !resize(e, to: FileVMOs.capacity(for: size)) {
        dropFileVMO(at: i)
        return
      }
      let zeroTo = Swift.min(e.size, UInt64(e.capacity))
      changing(e) {
        if zeroTo > size { zero(e, from: size, to: zeroTo) }
        e.size = size
      }
      return
    } else if !grow(e, at: i, to: size) {
      return
    }
    changing(e) { e.size = size }
  }

  /// `e`'s bytes from `from` to `to` made zeros.
  func zero(_ e: FileVMO, from: UInt64, to: UInt64) {
    if e.paged != nil { return zeroPaged(e, from: from, to: to) }
    unsafe (e.mapping.address + Int(from)).initializeMemory(as: UInt8.self, repeating: 0, count: Int(to - from))
    markDirty(e, from, to)
  }

  /// After the volume was changed under `ino` (a receive): the VMO's bytes
  /// and size are the volume's again. One nobody holds is dropped, to be
  /// read afresh.
  func cacheReplaced(_ ino: UInt64) {
    let (i, found) = files.index(ino)
    guard found else { return }
    let e = files.entries[i]
    // What was written behind the change is gone with it.
    files.dirtyPages -= FileVMOs.pages(e.dirty)
    e.dirty = []
    guard let inode = try? fs.stat(ino) else { return cacheGone(ino) }
    guard e.handedOut, inode.size <= FileSystem<VolumeDevice>.maxFileSize else {
      dropFileVMO(at: i)
      return
    }
    guard grow(e, at: i, to: inode.size) else { return }
    let old = e.size
    guard (try? ready(e, 0, inode.size)) != nil else { return }
    var at: UInt64 = 0
    changing(e) {
      while at < inode.size {
        let n = Int(Swift.min(inode.size - at, 1 << 20))
        let got = (try? unsafe fs.read(ino, offset: at, into: UnsafeMutableRawBufferPointer(
          start: e.mapping.address + Int(at), count: n))) ?? 0
        if got == 0 { break }
        at += UInt64(got)
      }
      if old > inode.size { zero(e, from: inode.size, to: Swift.min(old, UInt64(e.capacity))) }
      e.size = inode.size
    }
  }

  /// After an unlink: its VMO goes, once no client maps it; its slot
  /// says gone at once.
  func cacheGone(_ ino: UInt64) {
    let (i, found) = files.index(ino)
    guard found else { return }
    let e = files.entries[i]
    guard e.handedOut else {
      dropFileVMO(at: i)
      return
    }
    if let s = e.slot { files.table?.slot(s).setFlags(MappedFile.gone) }
    e.gone = true
  }

  /// After a rename, which may move any mapped file's path: every slot a
  /// client has is gone, and a file mapped again gets a new one.
  func cacheRenamed() {
    guard let table = files.table else { return }
    for e in files.entries {
      guard let s = e.slot else { continue }
      table.slot(s).setFlags(MappedFile.gone)
      e.retired.append(s)
      e.slot = nil
    }
  }

  // MARK: Mapping

  /// `ino`'s data mapped for a client through `session`: its VMO,
  /// read-only, the slot table and its slot.
  func mapFile(_ ino: UInt64, for session: FsSession) throws(FsIPC.FsError) -> FsIPC.FileMap {
    let grant = session.grant
    guard let table = files.table else { throw .unsupported }
    let counted = grant.mapped.contains(ino)
    guard counted || grant.mapped.count < Grant.mapLimit else { throw .noSpace }
    let found: FileVMO?
    do throws(TaisceError) { found = try fileVMO(ino) } catch { throw Self.fsError(error) }
    guard let e = found, !e.gone else { throw .noSpace }
    if e.slot == nil {
      guard let s = table.allocate() else { throw .noSpace }
      e.slot = s
      table.slot(s).start(size: e.size)
    }
    let slot = UInt32(e.slot!)
    let map: FsIPC.FileMap
    do throws(Status) {
      map = FsIPC.FileMap(data: try NodeMemory.share(e.vmo, executable: false),
                          table: try NodeMemory.share(table.vmo, executable: false), slot: slot)
    } catch {
      throw .io
    }
    if e.paged != nil {
      // Held as an open file, so that removing it keeps its bytes for
      // the pager while a client maps it.
      if !e.handedOut { fs.opened(ino) }
      if !session.mapped { e.holders += 1 }
      session.mapped = true
    }
    e.handedOut = true
    if !counted {
      grant.mapped.append(ino)
      e.grants.append(grant)
    }
    render()
    return map
  }

  /// A channel `ino` was mapped through has closed. Once none is left its
  /// slots are free, an unlinked file's VMO goes and a cut one shrinks.
  func unmapped(_ ino: UInt64) {
    let (i, found) = files.index(ino)
    guard found else { return }
    let e = files.entries[i]
    e.holders -= 1
    guard e.holders == 0 else { return }
    if let table = files.table {
      for s in e.retired { table.release(s) }
      if let s = e.slot { table.release(s) }
    }
    e.retired = []
    e.slot = nil
    e.handedOut = false
    release(e)
    if e.gone {
      dropFileVMO(at: i)
    } else if e.capacity > FileVMOs.capacity(for: e.size), !resize(e, to: FileVMOs.capacity(for: e.size)) {
      dropFileVMO(at: i)
    }
    try? fs.closed(ino)
  }

  /// How many files clients map.
  public var mappedFiles: Int { files.entries.reduce(0) { $0 + ($1.handedOut ? 1 : 0) } }

  /// Room in `e` for `end` bytes: natively a larger VMO, hosted a new one
  /// later (the entry dropped now). False if the entry was dropped.
  func grow(_ e: FileVMO, at i: Int, to end: UInt64) -> Bool {
    guard end > UInt64(e.capacity) else { return true }
    guard let pager = files.pager, e.handedOut || end <= pager.largestFile else {
      dropFileVMO(at: i)
      return false
    }
    if resize(e, to: FileVMOs.capacity(for: end)) { return true }
    if !e.handedOut { dropFileVMO(at: i) }
    return false
  }

  /// `e`'s VMO made `capacity` bytes, and mapped again; false, its mapping
  /// as it was, if that can't be.
  func resize(_ e: FileVMO, to capacity: Int) -> Bool {
    guard capacity != e.capacity else { return true }
    guard let pager = files.pager, let file = e.paged else { return false }
    do throws(Status) {
      try pager.resize(file, capacity: capacity)
      // Pages cut off are neither dirty nor waiting to be clean.
      let cap = UInt64(capacity)
      let before = FileVMOs.pages(e.dirty)
      e.dirty = e.dirty.compactMap { $0.lowerBound < cap ? $0.lowerBound..<Swift.min($0.upperBound, cap) : nil }
      e.cleaning = e.cleaning.compactMap { $0.lowerBound < cap ? $0.lowerBound..<Swift.min($0.upperBound, cap) : nil }
      files.dirtyPages -= before - FileVMOs.pages(e.dirty)
      e.mapping = try NodeMemory.map(e.vmo, length: capacity)
      e.capacity = capacity
      return true
    } catch {
      return false
    }
  }
}

/// The volume's slot table (Mapped.swift): its clients map it read-only.
final class SlotTable {
  let vmo: Handle
  let mapping: Mapping
  var free: [Int] = []
  var next = 0

  init?() {
    do throws(Status) {
      vmo = try NodeMemory.create(size: MappedFile.slots * MappedFile.slotSize)
      mapping = try NodeMemory.map(vmo, length: MappedFile.slots * MappedFile.slotSize)
    } catch {
      return nil
    }
  }

  func allocate() -> Int? {
    if let s = free.popLast() { return s }
    guard next < MappedFile.slots else { return nil }
    next += 1
    return next - 1
  }

  func release(_ s: Int) { free.append(s) }

  func slot(_ s: Int) -> MappedSlot { unsafe MappedSlot(unsafe: mapping.address, slot: s) }
}
