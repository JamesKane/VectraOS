// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime

/// The floating-point suite, a program of its own (kernel-athanor/
/// programs.cmake's fptest): its first check is of the state its first
/// thread was started with.
@main
struct FpTest {
    static func main() { FpSuite.run() }
}
