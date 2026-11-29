// SPDX-License-Identifier: BSD-3-Clause

// A new FAT32 volume on a whole device (a partition), as the FAT32 File
// System Specification lays one out: 32 reserved sectors with the backup
// boot sector, FSInfo and boot trailer at sector 6 (D132, D186). FAT32
// only, with at least 65525 clusters, so a partition under 33 MiB can't be
// one; FAT12, FAT16 and exFAT are not made.

extension Volume {
  /// Zero-fills `bytes` from `offset`, a MiB at a time.
  static func zeroFill(_ d: inout D, _ offset: UInt64, _ bytes: UInt64) throws(FatError) {
    let piece = 1 << 20
    var at = offset
    let end = offset + bytes
    let zeros = [UInt8](repeating: 0, count: piece)
    while at < end {
      let n = Int(min(UInt64(piece), end - at))
      try Volume.rawWrite(&d, at, n == piece ? zeros : Array(zeros[0..<n]))
      at += UInt64(n)
    }
  }

  /// The cluster size, in bytes, a volume of `bytes` gets: 4 KiB up to 8
  /// GiB and the specification's table above, less where that would leave
  /// FAT32 under its 65525 clusters.
  static func clusterSize(forBytes bytes: UInt64, sector: Int) -> Int {
    var size = bytes <= 8 << 30 ? 4096 : bytes <= 16 << 30 ? 8192 : bytes <= 32 << 30 ? 16384 : 32768
    size = max(size, sector)
    while size > sector, bytes / UInt64(size) < 65_600 { size /= 2 }
    return size
  }

  /// A FAT32 file system made on `device`, its volume label `label` (up to
  /// 11 characters, upper cased), its serial number `volumeID`.
  public static func format(_ device: inout D, label: [UInt8], volumeID: UInt32, now: FatTime, hiddenSectors: UInt32 = 0)
    throws(FatError)
  {
    let bps = device.sectorSize
    guard bps == 512 || bps == 1024 || bps == 2048 || bps == 4096 else { throw .io }
    let totalSectors = device.byteCount / UInt64(bps)
    guard totalSectors <= 0xFFFF_FFFF else { throw .tooBig }
    guard label.count <= 11 else { throw .badName }
    let spc = clusterSize(forBytes: device.byteCount, sector: bps) / bps
    let reserved = 32
    guard totalSectors > UInt64(reserved + 64) else { throw .tooSmall }
    var fat = 1
    var clusters = 0
    while true {
      let data = Int(totalSectors) - reserved - 2 * fat
      guard data > 0 else { throw .tooSmall }
      clusters = data / spc
      let need = ((clusters + 2) * 4 + bps - 1) / bps
      if need <= fat { break }
      fat = need
    }
    guard clusters >= 65_525 else { throw .tooSmall }
    guard clusters <= 0x0FFF_FFF5 else { throw .tooBig }
    let clusterBytes = spc * bps
    let dataStart = UInt64(reserved + 2 * fat) * UInt64(bps)

    // The reserved area, both FATs and the root directory zeroed first.
    try zeroFill(&device, 0, dataStart + UInt64(clusterBytes))
    var firstFat = [UInt8](repeating: 0, count: bps)
    put32(&firstFat, 0, 0x0FFF_FFF8)
    put32(&firstFat, 4, 0x0FFF_FFFF)
    put32(&firstFat, 8, 0x0FFF_FFFF)
    for copy in 0..<2 { try rawWrite(&device, UInt64(reserved + copy * fat) * UInt64(bps), firstFat) }
    var upper = label.map { Names.upper($0) }
    if !upper.isEmpty {
      while upper.count < 11 { upper.append(0x20) }
      var entry = [UInt8](repeating: 0, count: 32)
      for i in 0..<11 { entry[i] = upper[i] }
      entry[11] = 0x08
      let t = now
      put16(&entry, 22, t.time)
      put16(&entry, 24, t.date)
      try rawWrite(&device, dataStart, entry)
    }
    try device.flush()

    var boot = [UInt8](repeating: 0, count: bps)
    boot[0] = 0xEB
    boot[1] = 0x58
    boot[2] = 0x90
    for (i, b) in "VECTRAOS".utf8.enumerated() { boot[3 + i] = b }
    put16(&boot, 11, UInt16(bps))
    boot[13] = UInt8(spc)
    put16(&boot, 14, UInt16(reserved))
    boot[16] = 2
    boot[21] = 0xF8
    put16(&boot, 24, 63)
    put16(&boot, 26, 255)
    put32(&boot, 28, hiddenSectors)
    put32(&boot, 32, UInt32(totalSectors))
    put32(&boot, 36, UInt32(fat))
    put32(&boot, 44, 2)
    put16(&boot, 48, 1)
    put16(&boot, 50, 6)
    boot[64] = 0x80
    boot[66] = 0x29
    put32(&boot, 67, volumeID)
    var name = upper.isEmpty ? Array("NO NAME    ".utf8) : upper
    while name.count < 11 { name.append(0x20) }
    for i in 0..<11 { boot[71 + i] = name[i] }
    for (i, b) in "FAT32   ".utf8.enumerated() { boot[82 + i] = b }
    boot[510] = 0x55
    boot[511] = 0xAA
    boot[bps - 2] = 0x55
    boot[bps - 1] = 0xAA

    var info = [UInt8](repeating: 0, count: bps)
    put32(&info, 0, 0x4161_5252)
    put32(&info, 484, 0x6141_7272)
    put32(&info, 488, UInt32(clusters - 1))
    put32(&info, 492, 3)
    put32(&info, 508, 0xAA55_0000)
    var trailer = [UInt8](repeating: 0, count: bps)
    put32(&trailer, bps - 4, 0xAA55_0000)

    // The backup first, then the sectors that make it a volume.
    for (base, sectors) in [(6, [boot, info, trailer]), (0, [boot, info, trailer])] {
      for (i, s) in sectors.enumerated() { try rawWrite(&device, UInt64(base + i) * UInt64(bps), s) }
    }
    try device.flush()
  }
}
