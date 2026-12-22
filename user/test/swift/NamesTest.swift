// SPDX-License-Identifier: BSD-3-Clause

/// The services beside the network stack as their clients use them
/// (kernel-athanor/names.cmake's namestest); its host half is
/// kernel-athanor/tools/check-names.sh.
@main
struct NamesTest {
    static func main() { NamesSuite.run() }
}
