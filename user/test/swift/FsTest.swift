// SPDX-License-Identifier: BSD-3-Clause

/// The files of fs(4)'s volume as its clients map them
/// (kernel-athanor/programs.cmake's fstest, with check-files.sh on the host).
@main
struct FsTest {
    static func main() { FsSuite.run() }
}
