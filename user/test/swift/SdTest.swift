// SPDX-License-Identifier: BSD-3-Clause

/// The disks' drivers as their clients use them, over /dev
/// (kernel-athanor/programs.cmake's sdtest, with check-block.sh on the host);
/// or devmgr's end over them, where the command line names a step of that.
@main
struct SdTest {
    static func main() {
        if let step = EndSuite.step { EndSuite.run(step) } else { SdSuite.run() }
    }
}
