// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime

/// The libraries that compute, whose tests are the host's, checked once as
/// Embedded Swift compiled for the device: crypto (in software and in the
/// CPU's instructions), 9P's and Noise's bytes, and the pixel kernels. One
/// program (kernel-athanor/programs.cmake's libtest); the first check that
/// fails ends it with 1.
@main
struct LibTest {
    static func main() {
        CryptoSuite.run()
        GateSuite.run()
        PixelsSuite.run()
    }
}
