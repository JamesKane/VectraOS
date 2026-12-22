// SPDX-License-Identifier: BSD-3-Clause

import Sys

/// The network stack as its clients use it, over /net
/// (kernel-athanor/programs.cmake's nettest). `nettest suite` has its other
/// half on the host, kernel-athanor/tools/check-net.sh; `nettest lease` waits
/// for a board's lease, says what it is and reboots.
@main
struct NetTest {
    static func main() {
        let args = Startup.current.args
        if args.count > 1, args[1].utf8.elementsEqual("lease".utf8) { NetLease.run() } else { NetSuite.run() }
    }
}
