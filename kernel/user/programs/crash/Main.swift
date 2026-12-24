// [BM] crash: a program that reads memory nobody mapped. Its parent is its fault endpoint and ends its domain.

import Sys
@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    log("athanor: crash: about to fault\n")
    ath_touch(0x28_0000_0000)
    _ = sys(Call.threadExit, 99)
    while true {}
}
