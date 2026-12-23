// SPDX-License-Identifier: BSD-3-Clause

// The pages of the file cache's files (FileVMOs.swift): each file's bytes
// are in a paged Memory of their own, whose size can change. A client that
// touches a page of its mapping that isn't there has the kernel ask for it
// on the pager's endpoint, by the badge that names the file, and a thread
// of the pager's own answers: it reads the volume through Taisce's
// lock-free reader (S1f) on a second channel to the partition, so a
// client's fault never waits for the volume's thread. The volume's thread
// brings in what it is about to touch itself (`bring`), since a program
// that touches a hole of a Memory it pages itself is ended.
//
// A first miss in a file brings the 64 KiB around it; each miss where the
// last range ended doubles the range, up to an extent's 512 KiB. A page
// supplied stays until its file's Memory shrinks or goes (the kernel takes
// none back), so the cache is held to a share of the machine's memory
// here (`budget`): past it the files used least long ago are let go.
//
// Hosted there is no pager: a file's memory is filled whole when it is made.

import IPC
import Node
import Sys
import Taisce

#if hasFeature(Embedded)
/// One file's pages, as the pager's lock guards them.
final class PagedFile {
  /// The badge its Memory's requests come by: never used again.
  let id: UInt64
  let ino: UInt64
  /// The Memory, which the file's entry keeps open while this is listed.
  let memory: RawHandle
  var pages: Int
  /// A bit for each page that is there, and how many there are.
  var bits: [UInt64]
  var present = 0
  /// How often its bytes were cut: what was read of the volume before a
  /// cut isn't supplied after it.
  var cuts = 0
  /// Where the last range brought in ended, and how long it was.
  var next = -1
  var window = 0

  init(id: UInt64, ino: UInt64, memory: RawHandle, pages: Int) {
    self.id = id
    self.ino = ino
    self.memory = memory
    self.pages = pages
    bits = [UInt64](repeating: 0, count: (pages + 63) / 64)
  }

  func has(_ p: Int) -> Bool { bits[p / 64] >> UInt64(p % 64) & 1 != 0 }

  /// How many of these pages weren't there.
  func add(_ range: Range<Int>) -> Int {
    var new = 0
    for p in range where !has(p) {
      bits[p / 64] |= 1 << UInt64(p % 64)
      new += 1
    }
    present += new
    return new
  }

  /// Its size now; how many pages went.
  func resized(_ to: Int) -> Int {
    var gone = 0
    if to < pages {
      for p in to..<pages where has(p) {
        bits[p / 64] &= ~(1 << UInt64(p % 64))
        gone += 1
      }
      cuts += 1
      next = -1
    }
    pages = to
    present -= gone
    let words = (to + 63) / 64
    while bits.count < words { bits.append(0) }
    if bits.count > words { bits.removeLast(bits.count - words) }
    return gone
  }

  /// The pages to bring for a miss at `from` that needs those to `to`: the
  /// range around it, or on from the last.
  func range(from: Int, to: Int) -> Range<Int> {
    let onward = from == next
    window = onward ? Swift.min(window * 2, PagerThread.largest) : PagerThread.first
    let start = onward ? from : from / PagerThread.first * PagerThread.first
    let end = Swift.min(Swift.max(start + window, to), pages)
    next = end
    return start..<end
  }
}

final class PagerThread: @unchecked Sendable {
  /// In pages: a first miss's range, the largest, and how far any file can grow.
  static let first = 16
  static let largest = 128
  static let most: UInt64 = 1 << 31

  let endpoint: Handle
  let lock = Lock()
  var files: [PagedFile] = []
  var lastId: UInt64 = 0
  /// The pages there are, in every file.
  var held = 0
  /// The pages the files may hold together, before those not in use go.
  let budget: Int
  var reader: FileReader<VolumeDevice>
  /// Where each thread reads a range before it is supplied.
  let aux: Handle
  let auxMapping: Mapping
  let volumeAux: Handle
  let volumeAuxMapping: Mapping

  init(reader: consuming FileReader<VolumeDevice>) throws(Status) {
    endpoint = try Endpoint.create()
    aux = try NodeMemory.create(size: Self.largest * NodeMemory.page)
    auxMapping = try NodeMemory.map(aux, length: Self.largest * NodeMemory.page)
    volumeAux = try NodeMemory.create(size: Self.largest * NodeMemory.page)
    volumeAuxMapping = try NodeMemory.map(volumeAux, length: Self.largest * NodeMemory.page)
    budget = Swift.max(Int(Load.frames.total / 8), 2048)
    self.reader = reader
    _ = try Thread.spawn { [self] in run() }.release()
  }

  /// A file larger than this many bytes isn't kept.
  var largestFile: UInt64 { UInt64(budget / 2 * NodeMemory.page) }

  /// `ino`'s entry, over a paged Memory of its own, listed.
  func make(_ ino: UInt64, size: UInt64) throws(Status) -> FileVMO {
    let capacity = FileVMOs.capacity(for: size)
    lock.lock()
    defer { lock.unlock() }
    lastId += 1
    let badge = try Endpoint.badge(endpoint, value: lastId)
    let pages = capacity / NodeMemory.page
    let memory = try Memory.paged(pages: UInt64(pages), max: Self.most, pager: badge)
    let mapping = try NodeMemory.map(memory, length: capacity)
    let file = PagedFile(id: lastId, ino: ino, memory: memory.raw, pages: pages)
    files.append(file)
    let entry = FileVMO(ino: ino, vmo: memory, mapping: mapping, capacity: capacity, size: size)
    entry.paged = file
    return entry
  }

  /// `file` is no longer listed: nothing more is supplied to it.
  func remove(_ file: PagedFile) {
    lock.lock()
    defer { lock.unlock() }
    files.removeAll { $0 === file }
    held -= file.present
  }

  /// `file`'s Memory made `capacity` bytes.
  func resize(_ file: PagedFile, capacity: Int) throws(Status) {
    lock.lock()
    defer { lock.unlock() }
    let pages = capacity / NodeMemory.page
    let h = Handle(raw: file.memory)
    var failure: Status? = nil
    do throws(Status) { try Memory.resize(h, pages: UInt64(pages)) } catch { failure = error }
    _ = h.release()
    if let failure { throw failure }
    held -= file.resized(pages)
  }

  /// What is read of the volume from now on is of a file that was cut.
  func cut(_ file: PagedFile) {
    lock.lock()
    defer { lock.unlock() }
    file.cuts += 1
  }

  /// Of `file`'s pages in `range`, the runs that are there.
  func runs(_ file: PagedFile, _ range: Range<Int>) -> [Range<Int>] {
    lock.lock()
    defer { lock.unlock() }
    var out: [Range<Int>] = []
    var from = -1
    for p in range {
      if p < file.pages, file.has(p) {
        if from < 0 { from = p }
      } else if from >= 0 {
        out.append(from..<p)
        from = -1
      }
    }
    if from >= 0 { out.append(from..<range.upperBound) }
    return out
  }

  /// Supplies `count` pages from page `at` with `source`'s first, unless
  /// the file has gone or been cut since `cuts`: whether it did.
  func supply(_ file: PagedFile, at: Int, count: Int, from source: borrowing Handle, cuts: Int) throws(Status) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard file.cuts == cuts, at + count <= file.pages, files.contains(where: { $0 === file }) else { return false }
    let h = Handle(raw: file.memory)
    var failure: Status? = nil
    do throws(Status) { try Memory.supply(h, first: UInt64(at), from: source, count: UInt64(count)) } catch { failure = error }
    _ = h.release()
    if let failure { throw failure }
    held += file.add(at..<(at + count))
    return true
  }

  /// Brings in the pages of `file` in `range` that aren't there, on the
  /// volume's thread: `read` reads the volume from a byte offset into a
  /// buffer, and says how much there was.
  func bring(_ file: PagedFile, _ range: Range<Int>,
             _ read: (UInt64, UnsafeMutableRawBufferPointer) throws(TaisceError) -> Int) throws(TaisceError) {
    var at = range.lowerBound
    while true {
      lock.lock()
      while at < range.upperBound, file.has(at) { at += 1 }
      guard at < range.upperBound else {
        lock.unlock()
        return
      }
      let ahead = file.range(from: at, to: range.upperBound)
      let cuts = file.cuts
      lock.unlock()
      var from = ahead.lowerBound
      while from < ahead.upperBound {
        let n = Swift.min(ahead.upperBound - from, Self.largest)
        let buffer = unsafe UnsafeMutableRawBufferPointer(start: volumeAuxMapping.address, count: n * NodeMemory.page)
        let got = unsafe try read(UInt64(from * NodeMemory.page), buffer)
        if got < buffer.count {
          unsafe (volumeAuxMapping.address + got).initializeMemory(as: UInt8.self, repeating: 0, count: buffer.count - got)
        }
        let supplied: Bool
        do throws(Status) { supplied = try supply(file, at: from, count: n, from: volumeAux, cuts: cuts) } catch {
          throw .io(Int32(truncatingIfNeeded: error.rawValue))
        }
        // Only the volume's thread, this one, cuts a file or lets it go.
        guard supplied else { throw .io(5) }
        from += n
      }
      at = Swift.max(at, ahead.upperBound)
    }
  }

  // MARK: Clients' faults

  func run() {
    var m = Message()
    while true {
      do throws(Status) {
        let got = try Endpoint.receive(endpoint, into: &m)
        guard got.fromKernel, got.tag == 2, m.count >= 2 else {
          // A badge's last handle has closed; or someone's call, which gets
          // no answer but its token's end.
          continue
        }
        let served = serve(got.badge, page: Int(clamping: m[1]))
        m = Message()
        if served {
          try Endpoint.reply(got.token, tag: 0, &m)
        } else {
          // Its bytes can't be read: whoever reads them ends, as a program
          // whose memory is lost, rather than wait or read others.
          m[0] = Self.lost
          m.count = 1
          try Endpoint.reply(got.token, tag: 3, &m)
        }
      } catch {
        if error == .revoked || error == .badHandle { return }
      }
    }
  }

  /// The code a client ends with whose mapped file can't be read.
  static let lost: UInt64 = 0x47

  /// Page `page` of file `id` brought in, with the range around it; false
  /// if it can't be.
  func serve(_ id: UInt64, page: Int) -> Bool {
    while true {
      lock.lock()
      guard let file = files.first(where: { $0.id == id }) else {
        lock.unlock()
        return false
      }
      // Cut or brought in since the fault: the thread looks again.
      guard page < file.pages, !file.has(page) else {
        lock.unlock()
        return true
      }
      let range = file.range(from: page, to: page + 1)
      let cuts = file.cuts, ino = file.ino
      lock.unlock()
      var at = range.lowerBound
      var whole = true
      while at < range.upperBound {
        let n = Swift.min(range.upperBound - at, Self.largest)
        let buffer = unsafe UnsafeMutableRawBufferPointer(start: auxMapping.address, count: n * NodeMemory.page)
        let from = UInt64(at * NodeMemory.page)
        let read: Result<Int, TaisceError> = reader.withSnapshot { (s: inout FileReader<VolumeDevice>) -> Result<Int, TaisceError> in
          do throws(TaisceError) { return .success(try unsafe s.read(ino, offset: from, into: buffer)) } catch {
            return .failure(error)
          }
        }
        guard case .success(let got) = read else { return false }
        if got < buffer.count {
          unsafe (auxMapping.address + got).initializeMemory(as: UInt8.self, repeating: 0, count: buffer.count - got)
        }
        do throws(Status) {
          guard try supply(file, at: at, count: n, from: aux, cuts: cuts) else {
            whole = false
            break
          }
        } catch {
          return false
        }
        at += n
      }
      if whole { return true }
    }
  }
}

extension FsService {
  /// A paged file of `size` bytes' entry; nil if it can't be made.
  func makePagedFile(_ ino: UInt64, size: UInt64, _ pager: PagerThread) -> FileVMO? {
    try? pager.make(ino, size: size)
  }

  /// The pages of `e` from `offset` to `end` brought in before fs touches
  /// them in its mapping: one that can't be read is an error here.
  func ready(_ e: FileVMO, _ offset: UInt64, _ end: UInt64) throws(TaisceError) {
    guard let pager = files.pager, let file = e.paged else { return }
    let p = UInt64(FileVMOs.page)
    let from = Int(offset / p), to = Int(Swift.min((end + p - 1) / p, UInt64(file.pages)))
    guard from < to else { return }
    let ino = e.ino
    try unsafe pager.bring(file, from..<to) { (at: UInt64, into: UnsafeMutableRawBufferPointer) throws(TaisceError) -> Int in
      try unsafe fs.read(ino, offset: at, into: into)
    }
    trim(pager, keeping: e)
  }

  /// Lets go of files not in use while the cache holds more than its share.
  func trim(_ pager: PagerThread, keeping e: FileVMO) {
    while pager.lock.withLock({ pager.held > pager.budget }) {
      let before = files.entries.count
      dropLeastUsed(keeping: e)
      if files.entries.count == before { return }
    }
  }

  /// `e`'s bytes from `from` to `to`, past the file's new end, made zeros
  /// where they are in: a page that isn't is read as the volume now has it.
  func zeroPaged(_ e: FileVMO, from: UInt64, to: UInt64) {
    guard let pager = files.pager, let file = e.paged else { return }
    pager.cut(file)
    let p = UInt64(FileVMOs.page)
    for run in pager.runs(file, Int(from / p)..<Int((to + p - 1) / p)) {
      let start = Swift.max(UInt64(run.lowerBound) * p, from), end = Swift.min(UInt64(run.upperBound) * p, to)
      unsafe (e.mapping.address + Int(start)).initializeMemory(as: UInt8.self, repeating: 0, count: Int(end - start))
    }
  }

  /// What the files' memory holds, in bytes.
  func residentBytes() -> Int {
    guard let pager = files.pager else { return 0 }
    return pager.lock.withLock { pager.held } * NodeMemory.page
  }
}
#else
/// The host's files have no pager.
final class PagedFile {}
final class PagerThread {
  var largestFile: UInt64 { 0 }
  init(reader: consuming FileReader<VolumeDevice>) throws(Status) { throw .notSupported }
  func remove(_ file: PagedFile) {}
  func resize(_ file: PagedFile, capacity: Int) throws(Status) { throw .notSupported }
}

extension FsService {
  func makePagedFile(_ ino: UInt64, size: UInt64, _ pager: PagerThread) -> FileVMO? { nil }
  func ready(_ e: FileVMO, _ offset: UInt64, _ end: UInt64) throws(TaisceError) {}
  func zeroPaged(_ e: FileVMO, from: UInt64, to: UInt64) {}
  func residentBytes() -> Int { files.entries.reduce(0) { $0 + ((try? VMO.committedBytes($1.vmo)) ?? 0) } }
}
#endif
