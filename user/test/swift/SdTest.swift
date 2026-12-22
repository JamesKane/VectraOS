// SPDX-License-Identifier: BSD-3-Clause

/// The disks' drivers as their clients use them, over /dev
/// (kernel-athanor/programs.cmake's sdtest, with check-block.sh on the host).
@main
struct SdTest {
    static func main() { SdSuite.run() }
}
