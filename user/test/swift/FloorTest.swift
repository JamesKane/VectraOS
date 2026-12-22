// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime

/// The suites of the floor and the libc on Athanor, one program
/// (kernel-athanor/programs.cmake's floortest), which the launcher starts
/// with one argument, `suites`: each prints that it passed, and the first
/// check that fails ends the program with 1.
@main
struct FloorTest {
    static func main() {
        FloorSuite.run()
        FloorReviewSuite.run()
        FutexSuite.run()
        StdioSuite.run()
        TimeSuite.run()
        LibcSuite.run()
        print("floortest: passed")
    }
}
