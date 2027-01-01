# Milestones to RC1

RC1 is the Orange Pi 6 Plus with every base component except GPU, NPU and VPU
([scope](../architecture/scope.md)). amd64 in QEMU is built from the start.

## Design before code

- **Every milestone has a high-level design (HLD)**, the page `M<nn>-*.md`
  here. It says what the milestone delivers, what it leaves out, the parts and
  their interfaces, and which parts need a low-level design. It points at
  [../design/](../design/) and does not repeat it.
- **A low-level design (LLD)** is listed only where being wrong would be
  expensive to undo **and** the [../design/](../design/) page does not already
  settle it enough to code from. One mechanism gets one LLD. What is left out
  stays in the HLD as a note. Every LLD an HLD lists is **finished before that
  milestone's code starts**. LLDs are in `lld/`, from
  [the template](lld/TEMPLATE.md).
- **Every LLD is reviewed** by Opus or Fable:

| Reviewer | For |
|---|---|
| Fable | **only** a design centred on shared-memory or lock-order concurrency; memory safety or isolation (the kernel ABI, M01-1, is the isolation boundary); crash consistency; or cryptography and trust |
| Opus | everything else, widely shared interfaces included |

- **At most three review rounds.**

| Round | The reviewer | Then |
|---|---|---|
| 1 | reviews the whole design | the author answers every finding |
| 2 | checks the answers and what they changed | the author fixes |
| 3 | checks only what is still open | no fourth round |

A finding is **blocking** (the code would be wrong or have to be redone) or
**advisory**. The LLD is accepted when no blocking finding is open, which may be
after round 1. What is still blocking after round 3 goes to the owner as a
question with a recommendation. Advisory findings never start another round.
The review record is the last section of the LLD.

- **Code that shows the design is wrong** changes the LLD in the same change.
  A new review is needed only if an interface or an invariant moves.

## Working rules

- Until RC1 stabilisation only a broken build blocks a merge (decision 14).
- Exit criteria say what to show. They are not merge gates.
- **Testing is tiered.** A step runs the host tests and the scenarios of the
  unit it puts at risk. A scenario that waits out a timeout runs only at the
  milestone's exit (`./vx boot --exit`, and with `--slots`), unless that unit is
  what it tests. The exit runs everything once.
- **No test passes or fails by how fast the machine runs.** Such a test is
  rewritten or removed, not given a longer time or run again.
- Hardware runs need a person (decision 24). Each HLD batches them into named
  sessions and says what the person does.
- No protocol versioning before the RC1 freeze (decision 30).
- **A milestone's exit updates the website** (vectra-os.org, its own
  repository, checked out beside this one): the boot log, the milestone matrix,
  the figures it quotes, and the codebase telemetry, which `./vx telemetry`
  writes. Publishing the site is the owner's say.

## The milestones

In order. Each needs the ones before it, except where "needs" says otherwise.

| M | Name | Delivers | Where |
|---|---|---|---|
| 0 | Toolchain | C23 builds for freestanding arm64 and amd64; build tool; repository layout | host |
| 1 | Boot and kernel core | fixed loader, boot stage, BootInfo; memory, domains, threads, scheduling, console, panic record, trace events, ring module, first-program loading | QEMU |
| 2 | Kernel IPC and objects | capabilities, sync and async calls, waits, Counter, rings between programs, pager operations, userboot | QEMU |
| 3 | System layer | shared libraries and loader, launcher and supervision, namespaces, Node protocol, bootfs service, log, minimal `/proc` | QEMU |
| 4 | Drivers and isolation | devmgr, leases, DMA and SMMUv3, interrupts, provider-claim mechanism, virtio network and block | QEMU |
| 5 | Remote loop | net, ndb, factotum, gate, push, warm boot, ESP service, update with trial and fallback | QEMU |
| 6 | Board session | ACPI, GIC ITS, PCIe, SMMUv3, RTL8126, warm boot; VectraOS the default boot entry | 6 Plus |
| 7 | Board storage and update | NVMe, the board updates and falls back on its own disk | 6 Plus |
| 8 | Live change | module push, service and driver restart | both |
| 9 | Volume | Taisce, encryption, keyd, the trusted store's users | both |
| 10 | Screen and input | USB and HID, display engine, compositor on the CPU | both |
| 11 | Desktop | toolkit, text, terminal, rc, deskbar, tracker, preferences | both |
| 12 | Rest of the base | audio, SD and USB storage, power and clock policy, remaining providers, thermal, RTC, time, the rest of `/proc`, stored crash records | both |
| 13 | RC1 stabilisation | feature freeze, versioning and decision 42's gates switched on, fixes | 6 Plus |

Questions for the owner are in
[open-decisions.md](../architecture/open-decisions.md), by number.
