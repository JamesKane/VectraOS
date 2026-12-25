# VectraOS

> *The future we were promised took a wrong turn somewhere around 1992. We went back for it.*

There was a moment when computing could have gone another way. Plan 9 made every resource a file and every machine part of one namespace. BeOS gave files typed attributes and answered live queries over them. The Amiga ran a whole multitasking desktop out of a few hundred kilobytes. Microkernels promised systems small enough to understand. Then the industry chose the other road: bigger kernels, deeper stacks, and machines their owners can no longer read.

**VectraOS takes the road not taken.** It is a retro-future operating system for the hardware of now: ARM boards, desktop PCs, the GPUs and NPUs in them, and a swarm of your own machines on the desk. It has a capability microkernel, user-space drivers, its own file system, its own graphics stack and its own desktop, written in Embedded Swift with strict memory safety, and C23 only where Swift can't reach. Neon on chrome. Small enough to hold in your head, fast enough to keep a frame deadline.

> [!WARNING]
> **VectraOS is a hobby OS, built so you can see everything your machine is doing. It is not hardened, and it never will be.** Traces, counters, `/proc`, the log and the namespace are open to whoever owns the machine, by design. That also means someone with access to your machine or your swarm can take whatever is on it. Capabilities keep programs honest with each other; they won't stop a determined attacker. An encrypted volume protects a disk that leaves the machine, not a machine that is running. Don't keep secrets on a VectraOS machine, and don't expose one to a network you don't trust.

## Where it stands

*As of 2026-12-24.*

VectraOS boots to its desktop on **amd64 and arm64 in QEMU**, and on its first real machine, the **Orange Pi 6 Plus** (CIX Sky1, 12 cores, Mali-G720), where the desktop is drawn by the GPU and keeps its files on the board's NVMe disk.

The kernel is new. **Athanor**, a design of our own, has just replaced Croi, the Zircon-style kernel VectraOS grew up on. Nearly all of the system has moved across. The work now is in this order: make it work, make it fast, make it maintainable. The first is done, and the second is under way.

### Working on Athanor

| Area | What runs |
|---|---|
| **Kernel** | 38 calls, SMP, scheduling that tells fast cores from slow ones, W^X, hardware leased to user-space drivers, warm boot into a new kernel, a panic record that survives the reset |
| **Programs** | rc and its commands, shared libraries, typed IPC, a launcher that restarts what crashes and keeps a record of it, and `/proc`. C, C++ and full Swift programs through an optional toolchain |
| **Storage** | Taisce, our file system, with typed attributes, live queries, snapshots and encryption, on virtio and NVMe disks; FAT32; SD cards and USB sticks (in QEMU so far) |
| **Desktop** | The Radharc compositor on the GPU or the CPU, tiled and free-form workspaces, a terminal, a file manager (Tracker), Deskbar, Preferences, Inspector, notices and a guide |
| **Graphics** | A native driver for the Mali-G720, our own SPIR-V compiler for it, and our own Vulkan and OpenGL ES 2.0 layers. glmark2 and vkmark run on the board |
| **Devices** | PCI, NVMe, 5 Gb Ethernet, USB hubs, keyboards and mice, HD Audio, and the board's display engine and DisplayPort |
| **Network** | TCP/IP and DNS, and remote sessions from the development machine (`vx cpu`), with its files mounted over 9P |
| **Upkeep** | Installing to a disk, and updates that keep the previous system in a second slot (both in QEMU so far) |

### Not there yet

- **Some programs haven't moved to Athanor.** On the board that means the video engine, the NPU, the clock chip, and the I2C, SPI, GPIO and USB-C drivers. All of them worked on Croi. [docs/unported.md](docs/unported.md) has the full list.
- **Speed.** Small GPU frames already beat Croi's (70 µs against 74), but the big benchmarks don't: glmark2 scores 2988, where Croi reached 4879. The QEMU suites also run over their five-minute limit.
- **The swarm.** Its services start on Athanor, but what they did between machines on Croi, such as one node unlocking another's encrypted volume, hasn't been shown again yet.
- **No IOMMU driver**, so a driver's device can reach all of memory, and drivers have to be trusted.
- **rv64** ran on Croi, on the Orange Pi RV2 too. It waits for its Athanor port.

[docs/roadmap.md](docs/roadmap.md) has the plan, and [docs/hardware/](docs/hardware/) says what runs on which machine and what evidence there is for it.

## The ideas

**A kernel that sets up and steps aside.** Athanor creates address spaces, threads, capabilities and shared memory, then gets out of the way. Bulk data never passes through it. The part that sets policy is under 9,000 lines of Swift, and the number of calls can only go down.

**Nodes for control, rings for bulk.** Every service is a tree of files you can browse, script and reach over the network. When a path gets hot, it hands you a lock-free ring in shared memory. There is one ring format for input, audio, frames, packets and blocks, and one wire format for messages.

**Your machines are one machine.** The namespace travels over 9P, encrypted between your own nodes, so a board's `/dev` can be a directory on your PC.

**Files that know things.** Files carry typed attributes, and the file system answers live queries over them, as BeOS did. Where a window or an icon sits is an attribute, not a preference file.

**A desktop both ways.** A workspace is tiled or free-form, and you can switch at any time. Each arrangement is remembered.

**Your namespace is your map.** A program can name only what it was handed. Nothing leaves your machine, or your own swarm, unless you send it.

**Every promise is a budget.** Boot time, latency, call count and line count are numbers, meant to have checks running against them. A limit is never loosened in the change that would break it.

**Only our code on the device.** Everything that runs on the CPU is built from source in this project. Heavy compilers stay on the host. Vendor firmware for devices is the one exception, and each blob is listed with where it came from.

[docs/principles.md](docs/principles.md) has all twenty-nine rules.

## Try it

You need:

- **Swift 6.4.0** through swiftly. The version is pinned in `.swift-version`, and its bundled clang and lld do the rest of the compiling.
- **CMake, Ninja and bash.**
- **QEMU with edk2.** On a Mac, Homebrew's QEMU has both. On Linux, edk2 is expected in `/usr/share/edk2`.

The first build also fetches swift-syntax, the one package dependency, which stays on the host.

```sh
swift build --product vx
.build/debug/vx boot arm64      # the desktop, in a QEMU window (Ctrl-A x quits)
```

`vx boot` with no architecture boots amd64. The disk it makes is kept in `build/<arch>/run-desktop/`; delete that directory to start afresh.

## Work on it

`vx` is the one front door:

```sh
.build/debug/vx test --changed   # the tests your change puts at risk
.build/debug/vx test arm64       # everything for one architecture
.build/debug/vx ci               # everything, on both
.build/debug/vx man TITLE        # the manual: over 300 pages, checked against the code
.build/debug/vx loc              # sizes and their ceilings
.build/debug/vx hardware         # the hardware list
.build/debug/vx bench            # kernel timings, on the Orange Pi 6 Plus only
```

| Directory | What is in it |
|---|---|
| `boot/` | The UEFI loader |
| `kernel/` | Athanor, its tests, and the build files for the images |
| `system/` | What every program stands on: system calls, IPC, files, libc, the launcher |
| `drivers/`, `services/` | Drivers and services, each an ordinary process |
| `fs/`, `crypto/`, `codecs/`, `lib/` | Taisce's core and the shared libraries |
| `graphics/`, `ui/` | The GPU stack, and the desktop's toolkit and themes |
| `shell/`, `sdk/`, `ports/` | The shell and apps, the app SDK, and other people's programs |
| `man/`, `docs/` | The manual and the design |
| `tools/` | `vx` and the other host tools |

Before changing something, read [CLAUDE.md](CLAUDE.md) for the working rules, and [docs/decisions/](docs/decisions/) for why it is the way it is. A change to behaviour changes its manual page in the same commit.

Support for a machine that isn't on the hardware list needs a contribution from someone who has one, or donated test hardware. Contact the BDFL, James Kane, first.

## Read more

| Document | Contents |
|---|---|
| [docs/vision.md](docs/vision.md) | What we are building, and why |
| [docs/architecture.md](docs/architecture.md) | How the layers fit together |
| [docs/roadmap.md](docs/roadmap.md) | The milestones, and what comes next |
| [docs/performance.md](docs/performance.md) | The budgets, and how they are enforced |
| [docs/kernel/rules.md](docs/kernel/rules.md) | The rules for changing the kernel |
| [docs/athanor-rework-scope.md](docs/athanor-rework-scope.md) | How Athanor replaced Croi, step by step |
| [docs/boards/](docs/boards/) | A notebook for each board and PC |
| [docs/provenance.md](docs/provenance.md) | Which code came from which project |

## Where it comes from

VectraOS joins four earlier projects by the same author. Where two of them solved the same problem, one solution stayed and the other went.

- **Athanor:** the kernel and its design.
- **croi:** the UEFI loader, and the kernel that Athanor replaced.
- **todhchai:** the performance contracts, the file and IPC protocols, Taisce, Radharc and the SDK.
- **NeoVectra:** the "one mechanism per job" rule, the ring data plane and the swarm.

## License

VectraOS is BSD-3-Clause licensed: see [LICENSE](LICENSE). Imported data, firmware and ports keep their own licences.
