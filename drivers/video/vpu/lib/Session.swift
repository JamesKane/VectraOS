// SPDX-License-Identifier: BSD-3-Clause

// A session's firmware in its address space (linlon-vpu 02 section 2.3.3 and 03
// section 3.2): what memory it needs, and where each page of it is mapped, one
// instance of the firmware for every core from 0 to the highest usable one.

/// How much memory a session's firmware takes, in pages.
public struct VPUSessionSizes: Equatable, Sendable {
  public var instances: [Int]
  public var textPages: Int
  /// Private BSS pages of one instance (each instance has its own).
  public var privatePages: Int
  public var sharedPages: Int
  public var communicationPages: Int { VPUAddressMap.communicationPages.count }
  public var printPages: Int { VPUAddressMap.printBufferSize / 4096 }

  public init(image: VPUFirmwareImage, coreMask: UInt8) {
    // Instance 0 is always mapped, whether or not core 0 may run the session (02 section 2.3.3).
    var list = [0]
    if let high = VPUCores.highest(coreMask), high > 0 { for n in 1...high { list.append(n) } }
    instances = list
    textPages = image.textPages
    privatePages = image.privatePages
    sharedPages = image.sharedWindowPages
  }
}

/// The physical memory a session's firmware was put in: each part one contiguous run of pages.
public struct VPUSessionMemory: Equatable, Sendable {
  public var text: UInt64
  /// One run for each of `VPUSessionSizes.instances`, in order.
  public var privateBSS: [UInt64]
  public var shared: UInt64
  public var communication: UInt64
  public var print: UInt64
  /// A page of zeroes for the start of each instance, where the map is told to have one.
  public var zeroPage: UInt64

  public init(text: UInt64, privateBSS: [UInt64], shared: UInt64, communication: UInt64, print: UInt64, zeroPage: UInt64) {
    self.text = text
    self.privateBSS = privateBSS
    self.shared = shared
    self.communication = communication
    self.print = print
    self.zeroPage = zeroPage
  }
}

public enum VPUSessionMap {
  /// Maps the whole of a session's firmware into `table`. `firstPage` says the page at each instance's base is mapped
  /// as zeroes read-write (an assumption the board checks: nothing in the spec says it is).
  public static func map<M: VPUTableMemory>(
    into table: inout VPUPageTable<M>, image: VPUFirmwareImage, sizes: VPUSessionSizes, memory: VPUSessionMemory, firstPage: Bool
  ) throws(VPUMapError) {
    for (k, n) in sizes.instances.enumerated() {
      let base = VPUAddressMap.instanceBase(n, protocolMajor: image.protocolMajor)
      if firstPage {
        try table.map(virtual: base, physical: memory.zeroPage, attribute: .privateMemory, access: .readWrite)
      }
      // Text: the file's first `text_length` bytes at base + 0x1000, executable, the same pages in every instance.
      try table.map(
        virtual: base + VPUFirmwareImage.textOffset, physical: memory.text, pages: sizes.textPages, attribute: .privateMemory,
        access: .executable)
      // Shared BSS: the window, the same pages in every instance.
      if sizes.sharedPages > 0 {
        try table.map(
          virtual: base + image.masterStart, physical: memory.shared, pages: sizes.sharedPages, attribute: .privateMemory,
          access: .readWrite)
      }
      // Private BSS: a page for each set bit outside the window, this instance's own.
      var next = 0
      for i in 0..<image.bssBitmapSize where image.bssPage(i) == .privatePage {
        try table.map(
          virtual: base + image.bssStart + UInt32(i) * 4096, physical: memory.privateBSS[k] + UInt64(next) * 4096,
          attribute: .privateMemory, access: .readWrite)
        next += 1
      }
    }
    for (i, va) in VPUAddressMap.communicationPages.enumerated() {
      try table.map(virtual: va, physical: memory.communication + UInt64(i) * 4096, attribute: .sharedCoherent, access: .readWrite)
    }
    try table.map(
      virtual: VPUAddressMap.printBuffer, physical: memory.print, pages: sizes.printPages, attribute: .sharedReadWrite,
      access: .readWrite)
  }
}
