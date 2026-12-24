// SPDX-License-Identifier: BSD-3-Clause

// A device's DMA coherence and its source, and an own-MMU master's BTI kind
// (D168, driver(6), devmgr(8)).

import DevMgr
import Testing

@Test func coherenceAndOwnMMUParseFromTheRecord() throws {
  let i = try index("""
    driver mali
    match acpi CIXH5000
    own-mmu
    coherence noncoherent ACE-Lite, non-cacheable (a board run) # observed
    driver plain
    match acpi PNP0B00
    """)
  #expect(i.drivers[0].ownMMU && i.drivers[0].coherence == false)
  #expect(i.drivers[0].coherenceSource == "ACE-Lite, non-cacheable (a board run)")
  #expect(!i.drivers[1].ownMMU && i.drivers[1].coherence == nil)
  #expect(throws: IndexError.self) { try index("driver a\nmatch acpi X\ncoherence noncoherent") }
  #expect(throws: IndexError.self) { try index("driver a\nmatch acpi X\ncoherence maybe somewhere") }
  #expect(throws: IndexError.self) { try index("driver a\nmatch acpi X\nown-mmu now") }
}

@Test func aRecordsCoherenceWinsOverCCAAndNoneIsTakenAsCoherent() throws {
  let i = try index("driver g\nmatch acpi CIXH5000\ncoherence noncoherent vendor driver read\ndriver h\nmatch acpi PNP0B00\n")
  let record = DMACoherence.choose(record: i.drivers[0], firmware: true)
  #expect(record == DMACoherence(coherent: false, source: "record: vendor driver read"))
  #expect(record.description == "noncoherent (record: vendor driver read)")
  #expect(DMACoherence.choose(record: i.drivers[1], firmware: false).description == "noncoherent (_CCA)")
  #expect(DMACoherence.choose(record: i.drivers[1], firmware: true).description == "coherent (_CCA)")
  #expect(DMACoherence.choose(record: i.drivers[1], firmware: nil).description == "coherent (none (taken as coherent))")
  #expect(DMACoherence.choose(record: nil, firmware: nil).source == "none (taken as coherent)")
  #expect(DMACoherence.choose(record: nil, firmware: false, firmwareSource: "devicetree").source == "devicetree")
}

@Test func anOwnMMUMasterGetsThePassthroughKindWhateverTheIORTNames() {
  #expect(DMAPath.choose(ownMMU: true, named: true, stub: true) == .ownMMU)
  #expect(DMAPath.choose(ownMMU: true, named: false, stub: true) == .ownMMU)
  #expect(DMAPath.choose(ownMMU: true, named: true, stub: false) == .none)
  #expect(DMAPath.choose(ownMMU: false, named: true, stub: true) == .translated)
  #expect(DMAPath.choose(ownMMU: false, named: false, stub: true) == .passthrough)
  #expect(DMAPath.choose(ownMMU: false, named: false, stub: false) == .none)
  #expect(DMAPath.ownMMU.note == "passthrough: own MMU, no IOMMU confines it")
  #expect(DMAPath.passthrough.note == "passthrough: no IOMMU covers it")
}

@Test func aRecordNamesTheFirmwareItsHostMayRead() throws {
  let i = try index("""
    driver a
    match acpi X
    firmware arm/mali/arch12.8/mali_csffw.bin
    firmware cix/vpu/h264dec.fwb
    driver b
    match acpi Y
    """)
  #expect(i.drivers[0].firmware == ["arm/mali/arch12.8/mali_csffw.bin", "cix/vpu/h264dec.fwb"])
  #expect(i.drivers[1].firmware.isEmpty)
  for bad in ["firmware", "firmware /abs", "firmware a/../b", "firmware a//b", "firmware a b", "firmware ./a"] {
    #expect(throws: IndexError.self) { try index("driver a\nmatch acpi X\n" + bad) }
  }
  #expect(throws: IndexError.self) { try index("driver a\nmatch acpi X\nfirmware a\nfirmware a") }
}

/// `write-partition` takes a partition's unique GUID, as often as there are partitions; nothing else is one.
@Test func aRecordNamesThePartitionsThatMayBeWritten() throws {
  let a = "0be1a5c1-e4ef-11f1-9e3d-c0742bf94234", b = "4b7e1c5a-3d0e-9a4f-8c21-560bd739e412"
  let i = try DriverIndex(text: "driver nvme\nmatch pci-class 01.08.02\nwrite-partition \(a)\nwrite-partition \(b)\ndriver other\nmatch pci-class 01.08.03\nshow-partition \(a)\n", file: "t")
  #expect(i.drivers[0].writePartitions == [a, b] && i.drivers[1].writePartitions.isEmpty)
  #expect(i.drivers[0].showPartitions.isEmpty && i.drivers[1].showPartitions == [a])
  for bad in ["", "taisce", "0be1a5c1", a + "0", a + " " + b, "00000000-0000-0000-0000-000000000000", "0be1a5c1-e4ef-11f1-9e3d-c0742bf9423g"] {
    #expect(throws: IndexError.self) { try DriverIndex(text: "driver nvme\nmatch pci-class 01.08.02\nwrite-partition \(bad)\n", file: "t") }
    #expect(throws: IndexError.self) { try DriverIndex(text: "driver nvme\nmatch pci-class 01.08.02\nshow-partition \(bad)\n", file: "t") }
  }
}
