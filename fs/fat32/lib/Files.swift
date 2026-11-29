// SPDX-License-Identifier: BSD-3-Clause

// What a FAT32 volume does with files and directories (D132, D186). Each
// operation that writes is ordered as D186 says, the device's flush a
// barrier between its steps, and ends with its writes durable:
//
//   growing:  data, then the FAT that reaches it, then the entry's size;
//   making:   a directory's cluster, then the FAT, then the entries;
//   removing: the entries, then the FAT that held their clusters;
//   cutting:  the entry's size, then the FAT.
//
// A power cut between two steps leaves clusters no entry reaches (lost
// chains), or a chain longer than its file's size, which fsck repairs
// without touching a file that was there before. `sync` marks the volume
// clean again and brings FSInfo up to date.

extension Volume {
  // MARK: Looking

  public mutating func list(_ dir: Entry) throws(FatError) -> [Entry] {
    try loadDirectory(dir).entries
  }

  /// The entry named `name` in `dir`, by its long name or its short one,
  /// ASCII case ignored.
  public mutating func lookup(_ dir: Entry, _ name: [UInt8]) throws(FatError) -> Entry? {
    try loadDirectory(dir).find(name)
  }

  // MARK: Reading

  public mutating func read(_ file: inout Entry, offset: UInt64, count: Int) throws(FatError) -> [UInt8] {
    guard !file.isDirectory else { throw .isDirectory }
    guard offset < UInt64(file.size), count > 0 else { return [] }
    guard file.firstCluster >= 2 else { throw .corrupt }
    let n = Int(min(UInt64(count), UInt64(file.size) - offset))
    var out: [UInt8] = []
    out.reserveCapacity(n)
    let cb = UInt64(clusterBytes)
    var index = Int(offset / cb)
    var cur = try locate(file.firstCluster, index, &file.hint)
    var runStart = cur, runLen = 0, firstOff = Int(offset % cb)
    var left = n
    while left > 0 {
      runLen += 1
      let inRun = runLen * clusterBytes - firstOff
      if inRun >= left {
        out += try read(clusterOffset(runStart) + UInt64(firstOff), left)
        left = 0
        break
      }
      guard let following = try next(cur) else { throw .corrupt }
      index += 1
      if following == cur + 1 {
        cur = following
        continue
      }
      out += try read(clusterOffset(runStart) + UInt64(firstOff), inRun)
      left -= inRun
      runStart = following
      cur = following
      runLen = 0
      firstOff = 0
    }
    file.hint.index = index
    file.hint.cluster = cur
    return out
  }

  // MARK: Making

  /// Room for `needed` entries in `image`: where they go, and the clusters
  /// the directory grows by to hold them (allocated, not yet written).
  mutating func reserveSlots(_ image: DirImage, _ needed: Int) throws(FatError) -> (at: Int, ext: [UInt32]) {
    let at = image.freeRun(needed)
    var ext: [UInt32] = []
    if at + needed > image.count {
      let more = at + needed - image.count
      let clusters = (more * 32 + clusterBytes - 1) / clusterBytes
      guard image.count + clusters * clusterBytes / 32 <= 65_536 else { throw .noSpace }
      ext = try allocate(clusters)
    }
    return (at, ext)
  }

  /// The directory grown by `ext`: the new clusters zeroed, then linked.
  mutating func extend(_ image: inout DirImage, _ ext: [UInt32]) throws(FatError) {
    guard !ext.isEmpty else { return }
    let zero = [UInt8](repeating: 0, count: clusterBytes)
    for c in ext { try write(clusterOffset(c), zero) }
    try flush()
    try fatSet(image.clusters[image.clusters.count - 1], ext[0])
    try writeFat()
    try flush()
    image.clusters += ext
    image.bytes += [UInt8](repeating: 0, count: ext.count * clusterBytes)
  }

  /// The way `units` is stored in `image`'s directory: its short name and
  /// case bits, and whether it needs long entries.
  func store(_ units: [UInt16], in image: DirImage, except slot: Int) -> Names.Stored {
    func taken(_ short: [UInt8]) -> Bool {
      for e in image.entries where e.slot != slot && e.short == short { return true }
      return false
    }
    if let s = Names.exactShort(units), !taken(s.short) { return s }
    return Names.Stored(short: Names.alias(units, taken: { taken($0) }), flags: 0, long: true)
  }

  /// A new file or directory `name` in `dir`.
  public mutating func create(_ dir: Entry, _ name: [UInt8], directory: Bool, now: FatTime) throws(FatError) -> Entry {
    guard dir.isDirectory else { throw .notDirectory }
    guard let units = Names.longName(name) else { throw .badName }
    try beginWrite()
    var image = try loadDirectory(dir)
    if image.find(name) != nil { throw .exists }
    let stored = store(units, in: image, except: -1)
    let lfn = stored.long ? longEntries(units, short: stored.short) : []
    let needed = lfn.count / 32 + 1
    let (at, ext) = try reserveSlots(image, needed)
    var dirCluster: UInt32 = 0
    if directory {
      do {
        dirCluster = try allocate(1)[0]
      } catch {
        try release(ext)
        throw error
      }
    }
    try extend(&image, ext)
    var e = Entry(
      name: stored.long ? Names.utf8(units) : Names.shortName(stored.short, flags: stored.flags), short: stored.short,
      attributes: directory ? 0x10 : 0x20, caseFlags: stored.flags, firstCluster: dirCluster, size: 0, created: now,
      modified: now, accessed: now.date, dir: dir.firstCluster, slot: at + needed - 1, slots: needed)
    if directory {
      var content = [UInt8](repeating: 0, count: clusterBytes)
      var dot = e
      dot.short = [0x2E] + [UInt8](repeating: 0x20, count: 10)
      dot.caseFlags = 0
      var dotdot = dot
      dotdot.short = [0x2E, 0x2E] + [UInt8](repeating: 0x20, count: 9)
      dotdot.firstCluster = dir.isRoot ? 0 : dir.firstCluster
      let a = shortEntry(dot), b = shortEntry(dotdot)
      for i in 0..<32 {
        content[i] = a[i]
        content[32 + i] = b[i]
      }
      try write(clusterOffset(dirCluster), content)
      try flush()
      try writeFat()  // its cluster in use, before an entry names it
      try flush()
    }
    try writeSlots(image.clusters, at, lfn + shortEntry(e))
    try flush()
    e.hint = ChainHint()
    return e
  }

  // MARK: Writing

  /// `data` written at `offset`, the file grown to hold it (and with zeros
  /// to `offset` if that is past its end).
  public mutating func write(_ file: inout Entry, offset: UInt64, _ data: [UInt8], now: FatTime) throws(FatError) {
    guard !file.isDirectory else { throw .isDirectory }
    guard offset + UInt64(data.count) <= 0xFFFF_FFFF else { throw .tooBig }
    guard !file.isReadOnly else { throw .readOnly }
    guard !data.isEmpty else { return }
    try beginWrite()
    if offset > UInt64(file.size) { try resize(&file, to: offset, now: now) }
    var done = 0
    let chunk = Volume.stepClusters * clusterBytes
    while done < data.count {
      let n = min(data.count - done, chunk)
      try writeStep(&file, offset: offset + UInt64(done), done == 0 && n == data.count ? data : Array(data[done..<(done + n)]), now)
      done += n
    }
    try flush()
  }

  /// One ordered step: `bytes` at `offset` (not past the file's end), at
  /// most a step's clusters of them.
  mutating func writeStep(_ file: inout Entry, offset: UInt64, _ bytes: [UInt8], _ now: FatTime) throws(FatError) {
    let cb = UInt64(clusterBytes)
    let size = UInt64(file.size)
    let end = offset + UInt64(bytes.count)
    let newSize = max(size, end)
    let have = Int((size + cb - 1) / cb), need = Int((newSize + cb - 1) / cb)
    let extra = need - have
    let startIdx = Int(offset / cb)
    // The clusters already there that the bytes touch.
    var existing: [UInt32] = []
    let lastTouched = min(have - 1, Int((end - 1) / cb))
    if startIdx <= lastTouched {
      var c = try locate(file.firstCluster, startIdx, &file.hint)
      existing.append(c)
      var i = startIdx
      while i < lastTouched {
        guard let n = try next(c) else { throw .corrupt }
        c = n
        existing.append(c)
        i += 1
      }
    }
    var tail: UInt32 = 0
    if extra > 0, have > 0 {
      if lastTouched == have - 1, let last = existing.last {
        tail = last
      } else {
        tail = try locate(file.firstCluster, have - 1, &file.hint)
      }
    }
    let fresh = try extra > 0 ? allocate(extra) : []
    let all = existing + fresh
    // The data, a run of contiguous clusters at a time.
    var k = 0
    while k < all.count {
      var j = k + 1
      while j < all.count, all[j] == all[j - 1] + 1, (j < existing.count) == (k < existing.count) { j += 1 }
      let isNew = k >= existing.count
      let l0 = UInt64(startIdx + k) * cb, l1 = UInt64(startIdx + j) * cb
      let from = isNew ? l0 : max(l0, offset), to = isNew ? l1 : min(l1, end)
      var buffer = [UInt8](repeating: 0, count: Int(to - from))
      let lo = max(from, offset), hi = min(to, end)
      if lo < hi {
        for p in 0..<Int(hi - lo) { buffer[Int(lo - from) + p] = bytes[Int(lo - offset) + p] }
      }
      try write(clusterOffset(all[k]) + (from - l0), buffer)
      k = j
    }
    if extra > 0 {
      try flush()
      if have == 0 {
        file.firstCluster = fresh[0]
      } else {
        try fatSet(tail, fresh[0])
      }
      try writeFat()
      try flush()
    }
    file.size = UInt32(newSize)
    file.modified = now
    file.accessed = now.date
    try writeShort(file)
    if let last = all.last {
      file.hint.index = startIdx + all.count - 1
      file.hint.cluster = last
    }
  }

  /// The file's length made `newSize`: cut, or grown with zeros.
  public mutating func resize(_ file: inout Entry, to newSize: UInt64, now: FatTime) throws(FatError) {
    guard !file.isDirectory else { throw .isDirectory }
    guard newSize <= 0xFFFF_FFFF else { throw .tooBig }
    guard !file.isReadOnly else { throw .readOnly }
    try beginWrite()
    let size = UInt64(file.size)
    if newSize == size { return }
    if newSize > size {
      var at = size
      let chunk = UInt64(Volume.stepClusters * clusterBytes)
      while at < newSize {
        let n = Int(min(chunk, newSize - at))
        try writeStep(&file, offset: at, [UInt8](repeating: 0, count: n), now)
        at += UInt64(n)
      }
      try flush()
      return
    }
    let cb = UInt64(clusterBytes)
    let keep = Int((newSize + cb - 1) / cb)
    let all = file.firstCluster == 0 ? [] : try chain(file.firstCluster)
    guard all.count >= keep else { throw .corrupt }
    let freed = Array(all[keep...])
    file.size = UInt32(newSize)
    file.modified = now
    file.accessed = now.date
    if keep == 0 { file.firstCluster = 0 }
    file.hint = ChainHint()
    try writeShort(file)
    try flush()
    if !freed.isEmpty {
      if keep > 0 { try fatSet(all[keep - 1], 0x0FFF_FFFF) }
      try release(freed)
      try writeFat()
      try flush()
    }
  }

  // MARK: Removing, renaming

  /// `e` removed: a file, or a directory with nothing in it.
  public mutating func remove(_ e: Entry) throws(FatError) {
    guard e.slot >= 0 else { throw .notFound }
    try beginWrite()
    var held: [UInt32] = []
    if e.isDirectory {
      let image = try loadDirectory(e)
      guard image.entries.isEmpty else { throw .notEmpty }
      held = image.clusters
    } else if e.firstCluster != 0 {
      held = try chain(e.firstCluster)
    }
    let parent = try chain(e.dir)
    var bytes = try readSlots(parent, e.firstSlot, e.slots)
    for i in 0..<e.slots { bytes[i * 32] = 0xE5 }
    try writeSlots(parent, e.firstSlot, bytes)
    try flush()
    if !held.isEmpty {
      try release(held)
      try writeFat()
      try flush()
    }
  }

  /// `e` given the name `name` in the directory it is in.
  public mutating func rename(_ e: inout Entry, to name: [UInt8], now: FatTime) throws(FatError) {
    guard e.slot >= 0 else { throw .notFound }
    guard let units = Names.longName(name) else { throw .badName }
    try beginWrite()
    var parent = root
    parent.firstCluster = e.dir
    var image = try loadDirectory(parent)
    if let other = image.find(name), other.slot != e.slot { throw .exists }
    let stored = store(units, in: image, except: e.slot)
    let lfn = stored.long ? longEntries(units, short: stored.short) : []
    let needed = lfn.count / 32 + 1
    var moved = e
    moved.name = stored.long ? Names.utf8(units) : Names.shortName(stored.short, flags: stored.flags)
    moved.short = stored.short
    moved.caseFlags = stored.flags
    moved.modified = e.isDirectory ? e.modified : now
    if needed == e.slots {
      // The same room: the entries written over each other, in one write.
      moved.slot = e.slot
      try writeSlots(image.clusters, e.firstSlot, lfn + shortEntry(moved))
      try flush()
      e = moved
      return
    }
    // Elsewhere: the new entries first, then the old ones let go.
    let (at, ext) = try reserveSlots(image, needed)
    try extend(&image, ext)
    moved.slot = at + needed - 1
    moved.slots = needed
    try writeSlots(image.clusters, at, lfn + shortEntry(moved))
    try flush()
    var old = try readSlots(image.clusters, e.firstSlot, e.slots)
    for i in 0..<e.slots { old[i * 32] = 0xE5 }
    try writeSlots(image.clusters, e.firstSlot, old)
    try flush()
    e = moved
  }

  /// The modification time of `e` set.
  public mutating func setModified(_ e: inout Entry, _ time: FatTime) throws(FatError) {
    guard e.slot >= 0 else { throw .notFound }
    try beginWrite()
    e.modified = time
    try writeShort(e)
    try flush()
  }
}
