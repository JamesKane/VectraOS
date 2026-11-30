# VectraOS

> *The future we were promised took a wrong turn somewhere around 1992. We went back for it.*

There was a moment when computing could have gone another way. Plan 9 made every resource a file and every machine part of one namespace. BeOS gave files typed attributes and answered live queries over them. The Amiga ran a whole multitasking desktop out of a few hundred kilobytes. Microkernels promised systems small enough to understand and too modular to bring down. Then the industry chose the other road: bigger kernels, deeper stacks, layers wrapped round layers, and machines their owners can no longer read.

The edge is where it shows. A Raspberry Pi, an SC8280XP board and a desktop PC each carry silicon that would have filled a machine room, and each comes with its own vendor SDK, its own kernel and its own idea of what a file is. Frames, packets and tensors get copied across boundaries they never needed to cross. The people who pay for it are the indie game developers, makers and systems hackers who just want the hardware to do what it says on the box.

**VectraOS takes the road not taken.** It is a retro-future operating system: the clarity of those lost systems, rebuilt from the ground up for the hardware of now. Maker SBCs, desktop PCs, the GPUs and NPUs attached to them, and a swarm of your own machines on the desk. A capability microkernel written in Embedded Swift with strict memory safety, so the language catches what a proof would otherwise have to. Neon on chrome. Small enough to hold in your head, fast enough to keep a frame deadline.

> [!WARNING]
> **VectraOS is a hobby OS, built so you can see everything your machine is doing. It is not hardened, and it never will be.** Traces, counters, `/proc`, the debuglog and the namespace are open to whoever owns the machine, by design. That openness is a feature, not a bug: the user owns the machine, and the system hides nothing from them. It also means a clever party with access to your machine or your swarm can find and take whatever is on it. The capabilities, KASLR, W^X, PAC and BTI below keep programs honest with each other; they are not a promise to stand up to a determined attacker. An encrypted volume keeps a disk that leaves your swarm unreadable; it does nothing for a machine that is running. Don't put secrets, credentials or anything sensitive on a VectraOS machine, and don't expose one to a network you don't trust.

## Jack in

**A kernel that sets up and steps aside.** The kernel creates address spaces, threads, capabilities and shared memory, then gets out of the way. Bulk data never passes through it. Drivers are ordinary user processes that receive their DMA memory as capabilities.

**Nodes for control, rings for bulk.** Every service is a node you can browse, script and reach over the network. When a path gets hot, the node hands you a lock-free shared-memory ring. There is one ring format for input, audio, frames, packets, blocks and tensors, and one wire format for everything structured.

**Your machines are one machine.** The namespace is exported over 9P2000, sealed by Noise IK between your own nodes, which also speak 9P2000.vx, its extensions for renames and typed attributes. A board's `/dev` is a directory on your PC; a Q8B's NPU will appear under `/dev/accel` beside your own GPU. Linux mounts an export with stock `v9fs`, and 9front with its own `mount`.

**Write the model once.** Models are lowered on the host to one artifact and run on the CPU, GPU or NPU of whichever node they land on. A camera ring feeds the accelerator, the accelerator feeds the renderer, and the CPU never touches the frames.

**Files that know things.** Taisce, the file system, carries typed attributes and answers live queries, as BeOS did. Window positions and folder layouts are attributes, not preference files. It keeps dated snapshots, sends a snapshot's changes to another node's volume, and encrypts a volume with AES-XTS, unlocked by a passphrase or by another machine of your swarm.

**A desktop both ways.** Every workspace is either tiled or spatial, and you can flip it at any time. Both arrangements persist, so switching is a projection, not a loss.

**One wait, one deadline, one intent.** A thread waits on one port for everything: doorbells, IRQs, timers, child exits, window events. Time is an absolute deadline with a leeway. Threads declare what they are for (`frame`, `interactive`, `realtime`), never a priority.

**Every promise is a budget.** Boot time, IPC latency, syscall count and line count are numbers with checks running against them. A budget is never loosened in the change that would fail it.

**Your namespace is your map.** No ambient authority. A process can name only what it was handed. Nothing phones home: the system sends nothing off your machine, or your own swarm, unless you tell it to. That keeps programs in their lanes; it is not a wall against someone determined to get in.

**Only our code on the device.** First-party Swift and C23, with C only where Swift can't reach. Heavy compilers stay on the developer's host and produce our formats; vendor firmware blobs are the only exception, each listed with its provenance.

## Where it comes from

This repository joins three earlier projects, and when two of them solved the same problem, one solution wins and the other goes ([docs/provenance.md](docs/provenance.md)):

| Source | What it gives VectraOS |
|---|---|
| [croi](../croi) | the kernel, the UEFI loader and the arch code (already Embedded Swift + C23) |
| [todhchai](../todhchai) | performance contracts, the Node protocol and typed IPC, the Taisce file system, the Radharc compositor and the SDK |
| [NeoVectra](../NeoVectra) | the "one mechanism per job" rule, the ring and doorbell data plane, the swarm design and the Q8B hardware notes |

## Status: installed on the first board, which is being finished

**V0 to V5 are done in QEMU (2026-10-22), on amd64 and arm64.** The croi kernel boots on three architectures (V0). V1 cut it from 154 calls to 91, the audit's target ([docs/syscall-audit.md](docs/syscall-audit.md)), with `object_bind`, batched hot calls and the one ring. V2 lifted todhchai's userland onto it, V3 built the bring-up link, V4 put Taisce on disk, and V5 built the desktop. rv64 builds everything, and since 2026-10-25 its tier 1 and its whole QEMU suite run too.

**V6, the first board, is done (2026-10-29).** VectraOS boots on the Orange Pi 6 Plus (CIX Sky1) beside its FreeBSD, on all 12 cores; the native suite and the bring-up link pass there, Taisce lives on its NVMe, and the desktop is on its display.

**V7, the edge, is done (2026-10-30).** Machines meet as a swarm:

- 9gate exports a node's tree to Linux's `v9fs` and to 9front, and between nodes sealed by Noise IK;
- `cpu -h` gives rc on another node, with your terminal's files;
- each node has its own key, made on its first boot, and the swarm file says who is in;
- Taisce's snapshots, sent to another node's volume and received intact;
- encrypted volumes: the board's `/data` is unlocked at boot by another member, nothing typed.

**V6f, the Orange Pi 6 Plus feature complete, is under way.** The Sky1 is the focus board until every device on it is driven, its drivers written from functional specs. Done so far:

- the Mali-G720 runs command streams under its own firmware, with its MMU and a job scheduler (mali(3));
- the GPU's user side is our own: a SPIR-V compiler for Valhall, the core interface with its Mali backend, Loinnir and Radharc composing on it, and frames handed from GPU to display by ownership of one buffer, with no copies;
- a Vulkan layer over the core, which `vulkan-test` passes on Mali and under Venus;
- the full GPU feature set through that layer: multisampling, layers, multiview, sparse resources, and every transfer as a GPU kernel;
- OpenGL ES 2.0 and EGL, our own library over the core: glmark2 scores 4879 on the board against 3064 for Panfrost under AbyssBSD, and vkmark 9283 against panvk's 2899 under Ubuntu;
- audio: the audio class, a mixing audio service, and HD Audio, which plays through the board's ALC269;
- the I2C buses, the RX8900 real-time clock, GPIO, the reset controllers and CPU frequency through CPPC.

Next are the Vulkan conformance suite as a report, then the video codec, then the NPU.

**V6g, VectraOS installed on the board, met its exit (2026-11-29).** A USB stick installs it onto the NVMe beside FreeBSD, with its own boot entry, and it boots from there to its desktop:

- an installer that partitions only free space, with FAT32 and USB mass storage;
- updates over the bring-up link, and on an ESP with room for two copies, A/B slots: an update is booted on trial and rolled back if it fails (the board's first install made its ESP too small for two, so its updates are written in place);
- apps installed on the volume and started from Deskbar, two GPU apps at once at the display's rate;
- the developer loop: build on the Mac, push to the board's volume, run, and hot reload;
- TLS 1.3 for the native applications ahead, and crash records that outlive the crashed process.

**The Orange Pi RV2 (rv64) runs, and waits.** Its kernel boots on all 8 harts from our own devicetree, the bring-up link and the native suite pass there, `/data` is on its microSD, and power(8) keeps its thermal zones and steps its CPUs. It is paused while the Sky1 is finished.

What runs today:

- a capability microkernel after Zircon, on three architectures, with KASLR, W^X, PAC and BTI, SMP, scheduling contexts, VMOs and the pager, channels, ports and futexes, user-space driver objects (IRQs, MSIs, DMA) and IOMMU support (VT-d, AMD-Vi, SMMUv3, the RISC-V IOMMU);
- a UEFI loader that boots it through UEFI and ACPI alone, and makes the ACPI tables from a devicetree on boards that only have one;
- the one ring, in Swift and C, and DMA lifetimes, both checked by a model checker over every interleaving; supply leases, so a device's registers go away before the power under them does;
- a userland on it: the floor (the one user runtime), libc and `dlopen`, Sys, typed IPC, the Node protocol with bulk transfers on ring pairs, the launcher, and rc;
- tier 1: C, C++ and full Swift programs, built by the `*-vectraos` toolchain (on Linux or macOS), on amd64, arm64 and rv64;
- the bring-up link: `vx cpu`, an rc session on a node with your terminal's files at `/mnt/term`, warm boot and `vx remote boot`, and `trace`;
- Taisce at `/data` on a virtio, NVMe or SD disk, across reboots, with typed attributes, queries, live queries, mapped files, snapshots, send and receive, and AES-256-XTS encryption unlocked by a passphrase or a swarm member;
- the swarm: 9gate's exports (9P2000 to Linux and 9front, 9P2000.vx between nodes over Noise IK), `cpu -h`, factotum holding every key, and the swarm file and service;
- drivers as user processes under devmgr: ACPI and devicetrees, PCI, virtio (input, block, net, GPU), NVMe, SDHCI, Realtek and K1 Ethernet, xHCI and EHCI with hubs, HID keyboards and mice, and USB sticks, I2C, GPIO, SCMI, RTCs, thermal sensors and CPU frequency, through each IOMMU;
- the GPU, natively on Mali: mali(3) under its CSF firmware, our own SPIR-V compiler for Valhall, the core interface, a Vulkan layer and OpenGL ES 2.0 for ports; under QEMU, through Venus;
- audio: the audio class and service, virtio-snd and HD Audio;
- a text console on the UEFI framebuffer;
- installing from a USB stick, updates with a way back, and crash records kept on the volume;
- TLS 1.3, a first-party client;
- the desktop: the Radharc compositor with tiled and spatial workspaces, composing on the GPU, the SDK and Kit, rio and vt, Tracker, Deskbar, Settings, notices, the lock screen, the guide to the manual, and the Platinum Indigo and Neon Tab themes, with high contrast and knobs;
- hot reload: a program reloads its own code, with its state kept, from the dev machine through `vx reload`;
- `vx`, the one front door: build, test, boot, cpu, reload, bench, trace, loc, man, hardware and CI, with each arch's QEMU suite under 5 minutes;
- boot, size, desktop and GPU budgets reported on every run, judged against this machine's history.

The road ([docs/roadmap.md](docs/roadmap.md)): V0 to V7 are behind us, VectraOS is installed on the Orange Pi 6 Plus (V6g), and the board is being finished (V6f): the video codec, the NPU and the rest of its devices. Ahead are the rest of the Orange Pi RV2 (V6b), an AMD desktop (V6c), two devicetree boards (V6d, V6e), compute, starting with the Radxa Dragon Q8B (V8), and games (V9). What runs where, and how sure we are of it, is [docs/hardware/](docs/hardware/); support for hardware not on it needs a contribution from someone who has it, or donated test hardware (contact the BDFL, James Kane, first).

## Build it

```sh
swift build --product vx && .build/debug/vx ci   # everything vx ci checks
.build/debug/vx test arm64                       # one arch: build + QEMU tests
.build/debug/vx boot rv64                        # boot interactively (Ctrl-A x quits)
.build/debug/vx bench                            # boot budgets under KVM (advisory)
.build/debug/vx loc                              # size budgets
.build/debug/vx hardware                         # the hardware support list
```

You need Swift 6.4.0 through swiftly (pinned by `.swift-version`, with its bundled clang, lld and llvm-objcopy), CMake, Ninja, bash, and QEMU with edk2 from `/usr/share/edk2`. Nothing else.

## The blueprint

| Doc | Contents |
|---|---|
| [docs/vision.md](docs/vision.md) | What we are building, and what we take from the Scalable Edge Architecture paper |
| [docs/principles.md](docs/principles.md) | The twenty-nine rules every change follows |
| [docs/architecture.md](docs/architecture.md) | How the layers fit: kernel, the ring, the Node protocol, the swarm, Taisce, the desktop, compute |
| [docs/performance.md](docs/performance.md) | The budgets and how they are enforced |
| [docs/provenance.md](docs/provenance.md) | Which code comes from which repository, and why |
| [docs/decisions/](docs/decisions/) | The dated decision log |
| [docs/roadmap.md](docs/roadmap.md) | The milestones and their exit criteria |
| [docs/hardware/](docs/hardware/) | What runs where, at what support level (research to supported), and the evidence for each (D66) |
| [docs/boards/](docs/boards/) | One notebook per board and PC: its facts, sources and what to check on the machine |
| [docs/syscall-audit.md](docs/syscall-audit.md) | V1's audit: which calls stay, which go, and what replaces them |
| [docs/trace-format.md](docs/trace-format.md) | The trace format the budgets are read from |
| [docs/design/storyboard/](docs/design/storyboard/) | The desktop storyboard ([live canvas](https://claude.ai/artifact/BcQQLDod1qqmgwVzabeTPX)): the Platinum Indigo look, D24 |
| [docs/kernel/](docs/kernel/) | The kernel's rules, roadmap, design notes per subsystem, and its divergences from Zircon |

## License

VectraOS is BSD-3-Clause licensed: see [LICENSE](LICENSE).
