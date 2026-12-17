// [BM] Says what the handoff's memory words held (the core reads and checks them: core/Handoff.swift). Written for this
// tree: the kernel's frames are still its fixed layout; the range table is what the memory manager takes over from it,
// and bootfs is what userboot will read. Boot core, once. Does nothing without a handoff.
import KernelC

func reportHandoffMemory() {
    guard let h = HandoffSummary.read() else { return }   // reads before the console's lock: bootfs may be large
    console {
        putsRaw("athanor: free RAM "); putDecRaw(h.freeBytes >> 20); putsRaw(" MiB in "); putDecRaw(h.freeRanges)
        putsRaw(" ranges ("); putDecRaw(h.tableCount); putsRaw(" in the table), kernel layout "); putsRaw(h.layoutAgrees ? "ok" : "MISMATCH")
        putsRaw("\n")
        if h.hasBootfs {
            putsRaw("athanor: bootfs "); putDecRaw(h.bootfsSize); putsRaw(" bytes at "); putHexRaw(h.bootfs)
            putsRaw(h.bootfsRanged ? " (in the table)" : " (NOT in the table)")
            putsRaw(", head "); putHexRaw(h.bootfsHead); putsRaw(", sum of its words "); putHexRaw(h.bootfsSum)
            putsRaw("\n")
        } else {
            putsRaw("athanor: no bootfs\n")
        }
        putsRaw("athanor: ACPI RSDP at "); putHexRaw(h.rsdp); putsRaw("\n")
        if h.cmdline != 0 {
            putsRaw("athanor: cmdline "); putDecRaw(h.cmdlineLength); putsRaw(" bytes: \"")
            var i: UInt64 = 0
            while i < h.cmdlineLength { putc(HandoffSummary.byte(h.cmdline + i)); i += 1 }
            putsRaw("\"\n")
        } else {
            putsRaw("athanor: no cmdline\n")
        }
    }
}
