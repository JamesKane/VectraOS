# VectraOS: architecture overview

VectraOS is a capability microkernel operating system for edge hardware:
user-space drivers, its own file system, graphics stack and desktop, and a
swarm of your own machines. It is a hobby system, not hardened. This rewrite
is in Vestra and owes the Swift original nothing but its lessons.

**Status: proposed.** Nothing here is approved until the owner has answered
[open-decisions.md](open-decisions.md). The design pages were written
independently and have not been rewritten to agree. Where they disagree,
[consistency.md](consistency.md) wins.

## The shape

    apps          terminal, files, editors: one loop each, built on the SDK
    desktop       compositor, input, toolkit, text, settings
    services      fs, net, gate, audio, log, time, launcher
    drivers       devmgr and one process per device instance
    system        calls, sessions, Node protocol, namespaces, rings, launch
    kernel        domains, threads, memory, capabilities, waits, leases
    boot          UEFI loader, A/B slots, one BootInfo record

- **The kernel sets up and steps aside.** Bulk data never passes through it.
- **Two planes.** Control is typed calls over one namespace protocol. Bulk
  is one shared-memory ring format with one timeline object.
- **Authority is what you were handed.** Capabilities, per-program
  namespaces, and grants recorded in a store that programs cannot write.
- **Drivers are ordinary processes** holding leases on their hardware.
- **Hackable while it runs.** Shared libraries and in-process hot reload, from
  the first version ([system §11](../design/system.md)).
- **Restart is normal.** One supervision rule, one client reconnect rule.

## Why the original got slow

| Cause | What the rewrite does |
|---|---|
| Userland was built on a kernel that was later replaced | Settle the kernel ABI, with every other area's requirements, before writing userland |
| Two or more mechanisms for one job survived | One definition each, checked in review; a new one names what it removes |
| Contracts were promised and not implemented (deadlines, one wait, budgets) | A promise lands with its check, or is not written |
| Security boundaries were added after the interfaces | Rights, grants and net scopes are in the first interfaces |
| Failure paths were afterthoughts (cancel, unplug, restart, panic) | Every interface states them; tests force them |
| Tests were slow or flaky, and budgets mostly did not gate | Counts and sizes block merges; timings are measured on the board and block releases |
| Module graph declared several times, two test harnesses, two userland tiers | One build description, one harness, one tier |

## Order of work

Each step needs the one before it.

0. **Decide** the list in [open-decisions.md](open-decisions.md), then fold
   the resolutions into the design pages.
1. **Vestra readiness.** List what the kernel needs from the language and
   compiler ([platform](../design/platform.md) §7, and for shared libraries
   and hot reload [vestra-requirements.md](vestra-requirements.md), all of
   whose items belong to this step) and check it against Vestra as it stands.
   Kernel and boot do not wait for the linking items; the system layer does.
2. **Contracts.** Kernel ABI, ring, Counter/timeline, BootInfo, records and
   error list, as one reviewed set.
3. **Kernel and boot** in QEMU, arm64 and amd64, with trace events and the
   test harness.
4. **System layer, loader and launcher**, then block and filesystem.
5. **Driver framework** and the first drivers; then the Orange Pi 6 Plus.
6. **Compositor, toolkit, terminal, shell**, on CPU rendering.
7. **Mali, network, audio**, then whatever the first cut left out.

## Documents

| Page | Covers |
|---|---|
| [open-decisions.md](open-decisions.md) | What the owner must decide |
| [consistency.md](consistency.md) | Where the design pages disagree; kernel requirements |
| [vestra-requirements.md](vestra-requirements.md) | What Vestra and vestrac must provide for shared libraries and hot reload |
| [../design/decisions.md](../design/decisions.md) | Principles; each original decision marked keep, change or drop |
| [../design/kernel.md](../design/kernel.md) | Kernel, calls, ring format |
| [../design/platform.md](../design/platform.md) | Boot, update, build, test, budgets |
| [../design/system.md](../design/system.md) | IPC, namespaces, launch |
| [../design/drivers.md](../design/drivers.md) | Driver model and hardware quirks |
| [../design/storage.md](../design/storage.md) | File system and encryption |
| [../design/services.md](../design/services.md) | Network, swarm, daemons |
| [../design/graphics.md](../design/graphics.md) | GPU core, shaders, APIs, codecs |
| [../design/desktop.md](../design/desktop.md) | Compositor, toolkit, shell, SDK |
| [../extraction/findings/](../extraction/findings/) | Contradictions and mistakes in the original, with evidence |
| [../extraction/verification.md](../extraction/verification.md) | A second reading of the most serious findings |

## Reading the evidence

The findings come from reading the original, not running it. Many were not
re-checked by the agent that reported them, and parts of each area were not
read; each findings page ends with what it did not cover. Treat an unverified
finding as a test to write, not a fact.
