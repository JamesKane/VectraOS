// SPDX-License-Identifier: BSD-3-Clause

/// devmgr's drivers as their clients see them
/// (kernel-athanor/programs.cmake's devicetest).
@main
struct DeviceTest {
    static func main() { DeviceSuite.run() }
}
