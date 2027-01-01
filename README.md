# VectraOS

A capability microkernel operating system in C23, under the BSD-2-Clause
licence. The design is in [docs/](docs/architecture/overview.md); the work is
ordered by [milestones](docs/milestones/README.md).

## Build

On macOS or Linux, with LLVM 23 (`clang`, `lld`, `clang-format`), QEMU and its
edk2 firmware. With Homebrew: `brew install llvm lld qemu`.

    ./vx test     # host tests
    ./vx boot     # build, then boot the kernel's tests in QEMU on arm64 and amd64
    ./vx boot --slots  # the slot, panic and protection scenarios
    ./vx boot --exit   # with the scenarios that wait out a timeout (also --slots)
    ./vx check    # formatting and style
    ./vx repro    # build twice and compare

Scenarios run side by side (`VX_JOBS`, by default half the processors), each
under `build/<variant>/run/`. `VX_SCENARIO=<part of a name>` runs only those
that match.

`./vx` names what it cannot find and which variable points it elsewhere.
