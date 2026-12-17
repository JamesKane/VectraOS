// [BM] What a loader's handoff says about memory and bootfs (include/handoff.h, words 10 to 13): read, checked against this
// kernel's own layout, and reported. Written for this tree: the kernel's frames are still its fixed layout; the range table
// is what the memory manager takes over from it, and bootfs is what userboot will read.
import KernelC

private let rangeTypeFree: UInt64 = 1
private let rangeTypeKernel: UInt64 = 9
private let rangeTypeBootfs: UInt64 = 11

/// Reads the handoff's range table and bootfs, and says what it found: the free RAM, whether the table agrees with this kernel's
/// layout (its two GiB are the loader's `kernel` ranges and nothing free overlaps them), and bootfs's first word and the wrapping sum of all its 8-byte words
/// (read through the kernel's map of the third GiB). Boot core, once. Does nothing without a handoff.
func reportHandoffMemory() {
    guard hasLoader() else { return }
    let bootfs = loaderWord(10), bootfsSize = loaderWord(11), table = loaderWord(12), count = loaderWord(13)
    let layoutEnd = ramBase + 2 * 0x4000_0000
    var free: UInt64 = 0, freeRanges: UInt64 = 0, kernelCovered: UInt64 = 0, freeInLayout: UInt64 = 0
    var bootfsRanged: UInt64 = 0, ordered = true, previousEnd: UInt64 = 0
    var i: UInt64 = 0
    while i < count {
        let entry = table + i * 24
        let base = rd(entry), size = rd(entry + 8), type = rd(entry + 16) & 0xffff_ffff
        if base < previousEnd { ordered = false }
        previousEnd = base + size
        let overlap = min(base + size, layoutEnd) > max(base, ramBase) ? min(base + size, layoutEnd) - max(base, ramBase) : 0
        if type == rangeTypeFree { free += size; freeRanges += 1; freeInLayout += overlap }
        if type == rangeTypeKernel { kernelCovered += overlap }
        if type == rangeTypeBootfs, bootfs != 0, bootfs >= base, bootfs + bootfsSize <= base + size { bootfsRanged = 1 }
        i += 1
    }
    var sum: UInt64 = 0, at = bootfs   // before the console's lock: bootfs may be large
    while bootfs != 0, at + 8 <= bootfs + bootfsSize { sum = sum &+ rd(at); at += 8 }
    let agrees = ordered && freeInLayout == 0 && kernelCovered == layoutEnd - ramBase
    console {
        putsRaw("athanor: free RAM "); putDecRaw(free >> 20); putsRaw(" MiB in "); putDecRaw(freeRanges)
        putsRaw(" ranges ("); putDecRaw(count); putsRaw(" in the table), kernel layout "); putsRaw(agrees ? "ok" : "MISMATCH")
        putsRaw("\n")
        if bootfs != 0 && bootfsSize >= 8 {
            putsRaw("athanor: bootfs "); putDecRaw(bootfsSize); putsRaw(" bytes at "); putHexRaw(bootfs)
            putsRaw(bootfsRanged != 0 ? " (in the table)" : " (NOT in the table)")
            putsRaw(", head "); putHexRaw(rd(bootfs) & 0xffff_ffff); putsRaw(", sum of its words "); putHexRaw(sum)
            putsRaw("\n")
        } else {
            putsRaw("athanor: no bootfs\n")
        }
    }
}
