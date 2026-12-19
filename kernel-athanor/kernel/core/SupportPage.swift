// The support page (abi.h): one frame, filled at boot, mapped read-only into every domain at `address`. Time and the core count are read
// from it by user code, with no call.
enum SupportPage {
    static let address: UInt64 = 0x7f_ffff_e000
    nonisolated(unsafe) private(set) static var frame: UInt64 = 0
    private static var page: UInt64 { unsafe frame }

    /// Boot, once, after the frame table and before any test counts frames: allocates and fills the page.
    static func install() {
        guard page == 0, let f = FrameTable.alloc() else { return }
        unsafe frame = f
        refresh()
    }
    /// The words that change (cores online) or are known late; domain creation calls it.
    static func refresh() {
        guard page != 0 else { return }
        Crucible.writeWord(page, 1)                                   // ATH_ABI_VERSION
        Crucible.writeWord(page + 8, UInt64(Crucible.coreCount))
        Crucible.writeWord(page + 16, Crucible.counterHz)
        Crucible.writeWord(page + 24, Crucible.counterKind)
        if Handoff.isPresent, Handoff.word(42) != 0 {                 // the wall clock: UTC seconds, and the counter they were read at
            Crucible.writeWord(page + 32, Handoff.word(42))
            Crucible.writeWord(page + 40, Handoff.word(43))
        }
    }
    /// Maps the page read-only into a fresh address space.
    static func map(into root: UInt64) {
        guard page != 0 else { return }
        refresh()
        _ = Crucible.map(root, address, page, .read, tableFrame: { FrameTable.alloc() })
    }
}
